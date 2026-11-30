import XCTest
import Foundation
@testable import CodeTimeCore
@testable import CloudMirrorStore
@testable import BackupEngine
@testable import SharedModels
@testable import CodeTimeSecurity

/// CT-164: new-Mac recovery. A second service instance with the same recovery
/// key discovers the v3 projects, restores one version, and can browse the
/// history afterwards — without downloading a Kopia repository.
final class ServiceV3RecoveryTests: XCTestCase {
    private var workspace: URL!
    private var mirror: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("service-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        try super.tearDownWithError()
    }

    private func makeService(_ name: String, keychain: KeychainStore) throws -> CodeTimeService {
        let paths = AppPaths(root: workspace.appendingPathComponent(name, isDirectory: true))
        let service = try CodeTimeService(paths: paths, keychain: keychain)
        return service
    }

    private func configureV3(_ service: CodeTimeService) async throws -> (Project, URL) {
        _ = try await service.bootstrap()
        var settings = try await service.currentSettings()
        settings.engineMode = .cloudFirst
        settings.iCloudEnabled = false
        settings.localMirrorPath = mirror.path
        _ = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("source-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try Data("new-mac-file".utf8).write(to: projectRoot.appendingPathComponent("hello.txt"))
        return (try await service.addProject(url: projectRoot, name: "source"), projectRoot)
    }

    func testCT291_RecoveryRejectsDestinationInsideAppData() async throws {
        let keychain = KeychainStore(service: "com.codetime.test.ct291.\(UUID().uuidString)")
        defer { keychain.deleteAllSecrets() }
        let macA = try makeService("mac-a-291", keychain: keychain)
        let (project, _) = try await configureV3(macA)
        _ = try await macA.createSnapshot(projectID: project.id, trigger: .manual)
        let recoveryKey = try keychain.recoveryKeyText()

        let macB = try makeService("mac-b-291", keychain: keychain)
        _ = try await macB.bootstrap()
        var settingsB = try await macB.currentSettings()
        settingsB.localMirrorPath = mirror.path
        settingsB.iCloudEnabled = false
        _ = try await macB.saveSettings(settingsB)
        let candidates = try await macB.v3RecoveryCandidates(
            storageRoot: mirror,
            recoveryKeyText: recoveryKey
        )
        let candidate = try XCTUnwrap(candidates.first { $0.projectID == project.id })
        let appData = workspace.appendingPathComponent("mac-b-291", isDirectory: true)
        do {
            _ = try await macB.recoverV3Project(
                storageRoot: mirror,
                recoveryKeyText: recoveryKey,
                candidate: candidate,
                destination: appData.appendingPathComponent("export")
            )
            XCTFail("灾难恢复目标与 CodeTime 数据目录重叠时必须拒绝")
        } catch let error as CodeTimeError {
            switch error {
            case .pathOutsideProject, .pathOverlap:
                break
            default:
                XCTFail("实际 \(error)")
            }
        }
    }

    func testCT164_NewMacDiscoversAndRestoresV3Project() async throws {
        let keychain = KeychainStore(service: "com.codetime.test.ct164.\(UUID().uuidString)")
        defer { keychain.deleteAllSecrets() }

        let macA = try makeService("mac-a", keychain: keychain)
        let (project, _) = try await configureV3(macA)
        let outcome = try await macA.createSnapshot(projectID: project.id, trigger: .manual)
        let recoveryKey = try keychain.recoveryKeyText()

        // Mac B starts with a different Keychain and no configured mirror.
        let freshKeychain = KeychainStore(service: "com.codetime.test.ct164.new-mac.\(UUID().uuidString)")
        defer { freshKeychain.deleteAllSecrets() }
        let macB = try makeService("mac-b", keychain: freshKeychain)
        _ = try await macB.bootstrap()
        XCTAssertNotEqual(try freshKeychain.masterKey(), try keychain.masterKey())
        let candidates = try await macB.v3RecoveryCandidates(
            storageRoot: mirror,
            recoveryKeyText: recoveryKey
        )
        let candidate = try XCTUnwrap(candidates.first { $0.projectID == project.id })
        XCTAssertTrue(candidate.restorable, candidate.detail)
        XCTAssertEqual(candidate.snapshotCount, 1)

        let destination = workspace.appendingPathComponent("restored-on-b", isDirectory: true)
        let recoveredID = try await macB.recoverV3Project(
            storageRoot: mirror,
            recoveryKeyText: recoveryKey,
            candidate: candidate,
            destination: destination
        )
        XCTAssertEqual(recoveredID, project.id)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("hello.txt")),
            Data("new-mac-file".utf8)
        )

        let finalSettings = try await macB.currentSettings()
        XCTAssertEqual(finalSettings.engineMode, .cloudFirst)
        XCTAssertEqual(finalSettings.localMirrorPath, mirror.path)
        XCTAssertEqual(try freshKeychain.masterKey(), try keychain.masterKey())
        let history = try await macB.refreshSnapshots(projectID: recoveredID)
        XCTAssertTrue(history.contains { $0.id == outcome.snapshot.id })
        let listing = try await macB.listDirectory(snapshotID: outcome.snapshot.id, path: "")
        XCTAssertTrue(listing.contains { $0.path == "hello.txt" })
    }

    func testCT317_RecoveryReportsInterruptedDownloadsMissingNodesAndCorruptPacks() async throws {
        let keychain = KeychainStore(service: "com.codetime.test.recovery-verification.\(UUID().uuidString)")
        defer { keychain.deleteAllSecrets() }
        let service = try makeService("mac", keychain: keychain)
        let (project, source) = try await configureV3(service)
        let nested = source.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("nested code".utf8).write(to: nested.appendingPathComponent("file.swift"))
        let outcome = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let root = mirror.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let key = try keychain.masterKey()
        let store = try await service.currentV3Store()
        let manifest = try await CloudRestoreEngine(masterKey: key, source: store)
            .loadManifest(projectID: project.id, snapshotID: outcome.snapshot.id)
        let node = try await store.readNode(manifest.rootNodeID)
        let childID = try XCTUnwrap(node.directories.first?.nodeID)
        let packID = try XCTUnwrap(node.files.first?.chunks.first?.packID)
        let pack = store.layout.packURL(packID)
        let data = try Data(contentsOf: pack)

        // The placeholder cannot be read through LocalFileAccess. The injected
        // provider materializes it when the scanner asks for the pack.
        try Data().write(to: pack)
        let placeholder = RecoveryFileAccess(mode: .placeholder(pack, data))
        let output = try await CloudRecoveryV3.scan(root: root, masterKey: key, access: placeholder, verifyData: true)
        let verified = try XCTUnwrap(output.first)
        XCTAssertEqual(verified.verification, .dataVerified, verified.detail)

        let interrupted = try await CloudRecoveryV3.scan(
            root: root, masterKey: key, access: RecoveryFileAccess(mode: .interrupted(pack)), verifyData: true
        )
        XCTAssertEqual(interrupted.first?.verification, .metadataValid)
        XCTAssertTrue(interrupted.first?.detail.contains("download interrupted") == true)
        XCTAssertFalse(interrupted.first?.restorable ?? true)

        try Data().write(to: pack)
        let discovered = try await CloudRecoveryV3.scan(
            root: root, masterKey: key, access: RecoveryFileAccess(mode: .interrupted(pack))
        )
        XCTAssertEqual(discovered.first?.verification, .referencesAvailable)
        XCTAssertTrue(discovered.first?.restorable == true)

        let corrupt = try await CloudRecoveryV3.scan(root: root, masterKey: key, verifyData: true)
        XCTAssertEqual(corrupt.first?.verification, .metadataValid)
        XCTAssertFalse(corrupt.first?.restorable ?? true)

        try data.write(to: pack)
        try FileManager.default.removeItem(at: store.layout.nodeURL(childID))
        let missing = try await CloudRecoveryV3.scan(root: root, masterKey: key)
        XCTAssertEqual(missing.first?.verification, .metadataValid)
        XCTAssertTrue(missing.first?.detail.contains(childID) == true)
    }

    func testCT318_RecoveryReportsProviderEnumerationFailure() async throws {
        let root = mirror.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        do {
            _ = try await CloudRecoveryV3.scan(root: root, masterKey: Data(), access: RecoveryFileAccess(mode: .denied))
            XCTFail("Provider enumeration failure was swallowed")
        } catch {
            XCTAssertEqual(error as? CloudStoreError, .coordinationFailed("access denied"))
        }
    }

}


private struct RecoveryFileAccess: CloudFileAccess {
    enum Mode {
        case placeholder(URL, Data)
        case interrupted(URL)
        case denied
    }

    var mode: Mode
    private let local = LocalFileAccess()

    func read(_ url: URL) async throws -> Data {
        try await download(url, timeout: 1)
        return try await local.read(url)
    }

    func download(_ url: URL, timeout: TimeInterval) async throws {
        switch mode {
        case let .placeholder(path, data) where path.path == url.path:
            try data.write(to: path)
        case let .interrupted(path) where path.path == url.path:
            throw CloudStoreError.coordinationFailed("download interrupted")
        default:
            break
        }
    }

    func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
        if case .denied = mode { throw CloudStoreError.coordinationFailed("access denied") }
        return try await local.list(url, keys: keys)
    }

    func writeAtomically(_ data: Data, to url: URL) async throws { try await local.writeAtomically(data, to: url) }
    func move(_ source: URL, to destination: URL) async throws { try await local.move(source, to: destination) }
    func copy(_ source: URL, to destination: URL) async throws { try await local.copy(source, to: destination) }
    func remove(_ url: URL) async throws { try await local.remove(url) }
    func ensureDirectory(_ url: URL) async throws { try await local.ensureDirectory(url) }
    func hash(_ url: URL) async throws -> String { try await local.hash(url) }
}
