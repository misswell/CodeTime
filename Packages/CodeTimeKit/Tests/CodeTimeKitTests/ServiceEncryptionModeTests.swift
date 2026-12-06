import XCTest
import Foundation
@testable import CodeTimeCore
@testable import CloudMirrorStore
@testable import BackupEngine
@testable import SharedModels
@testable import CodeTimeSecurity

/// End-to-end encryption-mode switching on a real service and repository.
///
/// The guarantee under test: switching never rewrites published data, every
/// earlier version stays readable, and a new Mac can still recover the whole
/// history from the single credential for the current mode.
final class ServiceEncryptionModeTests: XCTestCase {
    private var workspace: URL!
    private var mirror: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("encryption-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        try super.tearDownWithError()
    }

    private func makeKeychain(_ name: String) -> KeychainStore {
        KeychainStore(service: "com.codetime.test.\(name).\(UUID().uuidString)")
    }

    private func configure(_ service: CodeTimeService) async throws -> (Project, URL) {
        _ = try await service.bootstrap()
        var settings = try await service.currentSettings()
        settings.engineMode = .cloudFirst
        settings.iCloudEnabled = false
        settings.localMirrorPath = mirror.path
        _ = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try Data("version-one".utf8).write(to: projectRoot.appendingPathComponent("one.txt"))
        return (try await service.addProject(url: projectRoot, name: "project"), projectRoot)
    }

    func testSwitchingModesKeepsEarlierVersionsReadable() async throws {
        let keychain = makeKeychain("switch")
        defer { keychain.deleteAllSecrets() }
        let service = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("app", isDirectory: true)),
            keychain: keychain
        )
        let (project, projectRoot) = try await configure(service)

        // Version 1: app-generated key (the default).
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let defaultMode = try await service.currentSettings().keyMode
        XCTAssertEqual(defaultMode, .generated)

        // Switch to a user passphrase, then write version 2.
        _ = try await service.setEncryptionMode(.passphrase, passphrase: "correct horse battery")
        let passphraseMode = try await service.currentSettings().keyMode
        XCTAssertEqual(passphraseMode, .passphrase)
        try Data("version-two".utf8).write(to: projectRoot.appendingPathComponent("two.txt"))
        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual)

        // Both versions must still be readable after the switch.
        let listing = try await service.listDirectory(snapshotID: first.snapshot.id, path: "")
        XCTAssertTrue(listing.contains { $0.name == "one.txt" }, "切换前的版本必须仍可读取")
        let secondListing = try await service.listDirectory(snapshotID: second.snapshot.id, path: "")
        XCTAssertTrue(secondListing.contains { $0.name == "two.txt" })

        // And restoring the pre-switch version must return its original bytes.
        let restoreRoot = workspace.appendingPathComponent("restored", isDirectory: true)
        _ = try await service.restore(RestoreRequest(
            projectID: project.id,
            snapshotID: first.snapshot.id,
            relativePath: nil,
            mode: .wholeProject,
            destination: restoreRoot
        ))
        XCTAssertEqual(
            try Data(contentsOf: restoreRoot.appendingPathComponent("one.txt")),
            Data("version-one".utf8)
        )
    }

    func testUnencryptedSwitchPublishesPlaintextAndKeepsHistory() async throws {
        let keychain = makeKeychain("plain")
        defer { keychain.deleteAllSecrets() }
        let service = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("app", isDirectory: true)),
            keychain: keychain
        )
        let (project, projectRoot) = try await configure(service)
        let encrypted = try await service.createSnapshot(projectID: project.id, trigger: .manual)

        _ = try await service.setEncryptionMode(.none)
        let noneMode = try await service.currentSettings().keyMode
        XCTAssertEqual(noneMode, .none)

        try Data("plaintext-version".utf8).write(to: projectRoot.appendingPathComponent("plain.txt"))
        let plain = try await service.createSnapshot(projectID: project.id, trigger: .manual)

        // The new version's objects are stored as readable envelopes.
        let store = try await service.currentV3Store()
        let manifestPayload = try await store.readManifestPayload(
            projectID: project.id, snapshotID: plain.snapshot.id
        )
        XCTAssertNotNil(
            try? JSONDecoder().decode(SnapshotManifest.self, from: manifestPayload),
            "不加密版本的清单应是明文 JSON"
        )

        // The encrypted version from before the switch still opens.
        let earlierManifest = try await store.readManifestPayload(
            projectID: project.id, snapshotID: encrypted.snapshot.id
        )
        XCTAssertNil(
            try? JSONDecoder().decode(SnapshotManifest.self, from: earlierManifest),
            "切换前的清单仍应加密"
        )
        let history = try await service.refreshSnapshots(projectID: project.id)
        XCTAssertEqual(Set(history.map(\.id)), [encrypted.snapshot.id, plain.snapshot.id])
        _ = try await service.listDirectory(snapshotID: encrypted.snapshot.id, path: "")
    }

    func testPassphraseModeRecoversOnANewMacFromThePassphraseAlone() async throws {
        let keychain = makeKeychain("recover")
        defer { keychain.deleteAllSecrets() }
        let macA = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("mac-a", isDirectory: true)),
            keychain: keychain
        )
        let (project, projectRoot) = try await configure(macA)
        _ = try await macA.setEncryptionMode(.passphrase, passphrase: "restore me anywhere")
        try Data("passphrase-version".utf8).write(to: projectRoot.appendingPathComponent("secret.txt"))
        let snapshot = try await macA.createSnapshot(projectID: project.id, trigger: .manual)

        // Mac B: a different Keychain, no local repository, only the passphrase.
        let freshKeychain = makeKeychain("recover-new-mac")
        defer { freshKeychain.deleteAllSecrets() }
        let macB = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("mac-b", isDirectory: true)),
            keychain: freshKeychain
        )
        _ = try await macB.bootstrap()
        var settingsB = try await macB.currentSettings()
        settingsB.localMirrorPath = mirror.path
        settingsB.iCloudEnabled = false
        _ = try await macB.saveSettings(settingsB)

        // A wrong passphrase is refused before anything is read.
        do {
            _ = try await macB.v3RecoveryCandidates(
                storageRoot: mirror, credential: .passphrase("not the passphrase")
            )
            XCTFail("错误口令必须被拒绝")
        } catch {
            // Expected.
        }

        let candidates = try await macB.v3RecoveryCandidates(
            storageRoot: mirror, credential: .passphrase("restore me anywhere")
        )
        let candidate = try XCTUnwrap(candidates.first { $0.projectID == project.id })
        XCTAssertTrue(candidate.restorable, candidate.detail)

        let destination = workspace.appendingPathComponent("restored-on-b", isDirectory: true)
        let recoveredID = try await macB.recoverV3Project(
            storageRoot: mirror,
            credential: .passphrase("restore me anywhere"),
            candidate: candidate,
            destination: destination
        )
        XCTAssertEqual(recoveredID, project.id)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("secret.txt")),
            Data("passphrase-version".utf8)
        )
        let recoveredMode = try await macB.currentSettings().keyMode
        XCTAssertEqual(recoveredMode, .passphrase)
        let history = try await macB.refreshSnapshots(projectID: recoveredID)
        XCTAssertTrue(history.contains { $0.id == snapshot.snapshot.id })
    }

    func testUnencryptedRepositoryRecoversWithNoCredentialAtAll() async throws {
        let keychain = makeKeychain("none")
        defer { keychain.deleteAllSecrets() }
        let macA = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("mac-a", isDirectory: true)),
            keychain: keychain
        )
        let (project, projectRoot) = try await configure(macA)
        _ = try await macA.setEncryptionMode(.none)
        try Data("open-version".utf8).write(to: projectRoot.appendingPathComponent("open.txt"))
        _ = try await macA.createSnapshot(projectID: project.id, trigger: .manual)

        let freshKeychain = makeKeychain("none-new-mac")
        defer { freshKeychain.deleteAllSecrets() }
        let macB = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("mac-b", isDirectory: true)),
            keychain: freshKeychain
        )
        _ = try await macB.bootstrap()
        var settingsB = try await macB.currentSettings()
        settingsB.localMirrorPath = mirror.path
        settingsB.iCloudEnabled = false
        _ = try await macB.saveSettings(settingsB)

        let candidates = try await macB.v3RecoveryCandidates(
            storageRoot: mirror, credential: .none
        )
        let candidate = try XCTUnwrap(candidates.first { $0.projectID == project.id })
        XCTAssertTrue(candidate.restorable, candidate.detail)

        let destination = workspace.appendingPathComponent("restored-open", isDirectory: true)
        _ = try await macB.recoverV3Project(
            storageRoot: mirror,
            credential: .none,
            candidate: candidate,
            destination: destination
        )
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("open.txt")),
            Data("open-version".utf8)
        )
    }

    func testRecoveryKeyCannotOpenAPassphraseRepository() async throws {
        let keychain = makeKeychain("mismatch")
        defer { keychain.deleteAllSecrets() }
        let service = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("app", isDirectory: true)),
            keychain: keychain
        )
        let (project, _) = try await configure(service)
        _ = try await service.setEncryptionMode(.passphrase, passphrase: "only passphrase works")
        _ = try await service.createSnapshot(projectID: project.id, trigger: .manual)

        let other = makeKeychain("mismatch-b")
        defer { other.deleteAllSecrets() }
        let macB = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("mac-b", isDirectory: true)),
            keychain: other
        )
        _ = try await macB.bootstrap()
        var settingsB = try await macB.currentSettings()
        settingsB.localMirrorPath = mirror.path
        settingsB.iCloudEnabled = false
        _ = try await macB.saveSettings(settingsB)

        do {
            _ = try await macB.v3RecoveryCandidates(
                storageRoot: mirror,
                credential: .recoveryKey(RecoveryKey.format(try other.masterKey()))
            )
            XCTFail("口令仓库不能用恢复密钥打开")
        } catch let error as CodeTimeError {
            guard case .unauthorized = error else {
                return XCTFail("实际 \(error)")
            }
        }
    }

    func testEmptyPassphraseIsRefused() async throws {
        let keychain = makeKeychain("empty")
        defer { keychain.deleteAllSecrets() }
        let service = try CodeTimeService(
            paths: AppPaths(root: workspace.appendingPathComponent("app", isDirectory: true)),
            keychain: keychain
        )
        _ = try await configure(service)
        do {
            _ = try await service.setEncryptionMode(.passphrase, passphrase: "   ")
            XCTFail("空口令必须被拒绝")
        } catch let error as RepositoryKeyError {
            guard case .emptyPassphrase = error else {
                return XCTFail("实际 \(error)")
            }
        }
    }
}
