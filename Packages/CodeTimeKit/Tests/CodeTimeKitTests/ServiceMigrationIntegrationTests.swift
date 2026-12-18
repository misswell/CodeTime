import XCTest
import Foundation
@testable import CodeTimeCore
@testable import BackupEngine
@testable import SharedModels
@testable import CodeTimeSecurity
@testable import Persistence

/// CT-162: the service-level v2→v3 migration. A legacy Kopia snapshot exists,
/// gets published/verified, a v3 baseline is created and verified, the local
/// repository is only released with explicit consent, and old history stays
/// visible and restorable afterwards.
final class ServiceMigrationIntegrationTests: XCTestCase {
    private var workspace: URL!
    private var paths: AppPaths!
    private var keychain: KeychainStore!
    private var service: CodeTimeService!

    private func migrateTwoLegacySnapshots() async throws -> (Project, Snapshot, Snapshot) {
        _ = try await service.bootstrap()
        let mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        var settings = try await service.currentSettings()
        settings.localMirrorPath = mirror.path
        settings.iCloudEnabled = false
        settings = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("legacy-history", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        let note = projectRoot.appendingPathComponent("note.txt")
        try Data("first".utf8).write(to: note)
        let project = try await service.addProject(url: projectRoot, name: "legacy-history")
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot
        try Data("second".utf8).write(to: note)
        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot
        let migrated = await service.runBackupMigration()
        XCTAssertEqual(migrated.phase, .complete, migrated.detail)
        return (project, first, second)
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("service-migrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        paths = AppPaths(root: workspace.appendingPathComponent("data", isDirectory: true))
        keychain = KeychainStore(service: "com.codetime.test.ct162.\(UUID().uuidString)")
        service = try CodeTimeService(paths: paths, keychain: keychain)
    }

    override func tearDownWithError() throws {
        if let keychain { keychain.deleteAllSecrets() }
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        service = nil
        try super.tearDownWithError()
    }

    func testCT162_MigrationReleasesLegacyAndKeepsHistory() async throws {
        _ = try await service.bootstrap()
        let mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        var settings = try await service.currentSettings()
        settings.localMirrorPath = mirror.path
        settings.iCloudEnabled = false
        settings = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("legacy-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try Data("legacy file".utf8).write(to: projectRoot.appendingPathComponent("old.txt"))
        let project = try await service.addProject(url: projectRoot, name: "legacy")
        let legacy = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertEqual(legacy.snapshot.cloudState, .synced)

        // The UI only offers "开始迁移" when this status says there is something
        // to migrate, and it used to be read only on the cloud-first engine —
        // the one engine that never needs migrating. A legacy install therefore
        // had no migration entry point at all. Pin the precondition the UI needs.
        let before = await service.backupMigrationStatus()
        XCTAssertNotEqual(before.phase, .complete, "旧仓库存在时必须报告待迁移")
        XCTAssertGreaterThan(before.legacyLocalBytes, 0)
        let engineBefore = try await service.currentSettings().engineMode
        XCTAssertEqual(engineBefore, .kopia, "迁移前应仍停在旧引擎")

        // One call now finishes the migration, including releasing the legacy
        // local repository: backups belong in the cloud and this Mac keeps only
        // the index, so asking a second time would leave the disk full.
        let done = await service.runBackupMigration()
        XCTAssertEqual(done.phase, .complete, done.detail)
        XCTAssertFalse(done.requiresUserAction)
        let cleaned = try FileManager.default.contentsOfDirectory(atPath: paths.repositories.path)
        XCTAssertTrue(cleaned.isEmpty, "迁移完成应释放旧本地仓库")
        let finalSettings = try await service.currentSettings()
        XCTAssertEqual(finalSettings.engineMode, .cloudFirst, "迁移后新备份应使用 v3")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: mirror.appendingPathComponent("v3/format.json").path
        ))

        // Both the old version and the new baseline remain visible.
        let history = try await service.refreshSnapshots(projectID: project.id)
        XCTAssertTrue(history.contains { $0.id == legacy.snapshot.id }, "旧历史不得消失")
        XCTAssertGreaterThanOrEqual(history.count, 2)

        let historyAfterCleanup = try await service.refreshSnapshots(projectID: project.id)
        XCTAssertTrue(historyAfterCleanup.contains { $0.id == legacy.snapshot.id })
        XCTAssertTrue(historyAfterCleanup.contains { $0.id != legacy.snapshot.id })

        // §14.4: the old version is still restorable after the local repository
        // was released. The service downloads the v2 generation to a temporary
        // repository, restores, and leaves the user's tree verified.
        let restored = workspace.appendingPathComponent("legacy-restored", isDirectory: true)
        let job = try await service.restore(RestoreRequest(
            projectID: project.id,
            snapshotID: legacy.snapshot.id,
            relativePath: nil,
            mode: .wholeProject,
            destination: restored
        ))
        XCTAssertEqual(job.status, .completed)
        XCTAssertEqual(
            try Data(contentsOf: restored.appendingPathComponent("old.txt")),
            Data("legacy file".utf8)
        )
        await service.releaseLegacyRecoveryRepository()
    }

    func testArchivedCleanupRequiresMatchingProofAndCurrentCloudObjects() async throws {
        let report = try await service.bootstrap()
        let repositoryID = report.repository.id
        let archive = LegacyKopiaCoordinator.cleanupArchive(in: paths.legacyKopia, repositoryID: repositoryID)
        let source = paths.repositories.appendingPathComponent(repositoryID.uuidString, isDirectory: true)
        let fm = FileManager.default
        let mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try fm.createDirectory(at: mirror, withIntermediateDirectories: true)
        var settings = try await service.currentSettings()
        settings.localMirrorPath = mirror.path
        settings.iCloudEnabled = false
        _ = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("project", isDirectory: true)
        try fm.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try Data("old contents".utf8).write(to: projectRoot.appendingPathComponent("old.txt"))
        let project = try await service.addProject(url: projectRoot, name: "project")
        _ = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let migrated = await service.runBackupMigration(releaseLegacyLocalSpace: false)
        XCTAssertEqual(migrated.phase, .legacyLocalCleanupPending, migrated.detail)

        let generations = try await service.cloudGenerations()
        let generation = try XCTUnwrap(generations.first)
        let proof = try LegacyCleanupProof(generation: generation, directory: source)
        settings = try await service.currentSettings()
        settings.legacyLocalCleanupApproved = true
        _ = try await service.saveSettings(settings)
        try fm.moveItem(at: source, to: archive)

        let statusWithoutProof = await service.runBackupMigration()
        XCTAssertEqual(statusWithoutProof.phase, .legacyLocalCleanupPending, statusWithoutProof.detail)
        XCTAssertTrue(statusWithoutProof.detail.contains("清理凭据"))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))

        let database = try SQLiteStore(path: paths.database.path)
        try await database.setCodable(proof, forKey: LegacyCleanupProof.key(repositoryID: repositoryID))
        try await database.appendMigrationEvent(MigrationJournalEntryV3(phase: MigrationPhase.blocked.rawValue))
        let objectFiles = try XCTUnwrap(fm.enumerator(at: mirror, includingPropertiesForKeys: [.isRegularFileKey]))
        let object = try XCTUnwrap(objectFiles.compactMap { $0 as? URL }.first {
            $0.pathComponents.contains("objects")
                && $0.lastPathComponent.count == 64
                && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        })
        let heldObject = workspace.appendingPathComponent("held-object")
        try fm.moveItem(at: object, to: heldObject)
        let statusWithoutObject = await service.runBackupMigration()
        XCTAssertEqual(statusWithoutObject.phase, .legacyLocalCleanupPending, statusWithoutObject.detail)
        XCTAssertTrue(statusWithoutObject.detail.contains("云端副本校验未通过"))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
        try fm.moveItem(at: heldObject, to: object)

        let heldArchive = workspace.appendingPathComponent("held-archive", isDirectory: true)
        try fm.moveItem(at: archive, to: heldArchive)
        try fm.createDirectory(at: archive, withIntermediateDirectories: false)
        let statusWithReplacedArchive = await service.runBackupMigration()
        XCTAssertEqual(statusWithReplacedArchive.phase, .legacyLocalCleanupPending)
        XCTAssertTrue(statusWithReplacedArchive.detail.contains("清理凭据"))
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
        try fm.removeItem(at: archive)
        try fm.moveItem(at: heldArchive, to: archive)

        let status = await service.runBackupMigration()
        XCTAssertEqual(status.phase, .complete, status.detail)
        XCTAssertFalse(fm.fileExists(atPath: archive.path))
        let finalSettings = try await service.currentSettings()
        XCTAssertEqual(finalSettings.engineMode, .cloudFirst)
    }

    func testLegacyReadSwitchesRepositoryWhenCachedGenerationLacksRequestedSnapshot() async throws {
        let (project, first, second) = try await migrateTwoLegacySnapshots()
        let firstGeneration = try XCTUnwrap(first.cloudGenerationID)
        let secondGeneration = try XCTUnwrap(second.cloudGenerationID)
        XCTAssertNotEqual(firstGeneration, secondGeneration)

        let firstEntries = try await service.listDirectory(snapshotID: first.id, path: "")
        XCTAssertTrue(firstEntries.contains { $0.name == "note.txt" })

        // The first snapshot's temporary repository was published before the
        // second snapshot. Reusing it would produce "snapshot not found".
        let secondEntries = try await service.listDirectory(snapshotID: second.id, path: "")
        XCTAssertTrue(secondEntries.contains { $0.name == "note.txt" })
        let secondData = try await service.readFile(
            snapshotID: second.id,
            path: "note.txt",
            maxBytes: 1024
        )
        XCTAssertEqual(secondData, Data("second".utf8))

        await service.releaseLegacyRecoveryRepository()
        let diff = try await service.diff(projectID: project.id, from: first.id, to: second.id)
        XCTAssertGreaterThanOrEqual(diff.totalChanges, 1)
        await service.releaseLegacyRecoveryRepository()
    }

    func testLegacyReadIgnoresPreferredGenerationThatDoesNotContainSnapshot() async throws {
        let (_, first, second) = try await migrateTwoLegacySnapshots()
        let firstGeneration = try XCTUnwrap(first.cloudGenerationID)
        _ = try await service.database.updateSnapshotCloud(
            id: second.id,
            cloudState: .synced,
            cloudGenerationID: firstGeneration
        )
        await service.releaseLegacyRecoveryRepository()

        let entries = try await service.listDirectory(snapshotID: second.id, path: "")
        XCTAssertTrue(entries.contains { $0.name == "note.txt" })
        await service.releaseLegacyRecoveryRepository()
    }

    func testLegacyReadReconcilesStaleCloudFailureWhenGenerationContainsSnapshot() async throws {
        let (_, first, second) = try await migrateTwoLegacySnapshots()
        let firstGeneration = try XCTUnwrap(first.cloudGenerationID)
        let secondGeneration = try XCTUnwrap(second.cloudGenerationID)
        XCTAssertNotEqual(firstGeneration, secondGeneration)
        _ = try await service.database.updateSnapshotCloud(
            id: second.id,
            cloudState: .failed,
            cloudGenerationID: firstGeneration
        )
        await service.releaseLegacyRecoveryRepository()

        let entries = try await service.listDirectory(snapshotID: second.id, path: "")
        XCTAssertTrue(entries.contains { $0.name == "note.txt" })
        guard let reconciled = try await service.snapshot(id: second.id) else {
            return XCTFail("快照记录应存在")
        }
        XCTAssertEqual(reconciled.cloudState, .synced)
        XCTAssertEqual(reconciled.cloudGenerationID, secondGeneration)
        await service.releaseLegacyRecoveryRepository()
    }

    func testMissingLegacySnapshotReturnsActionableErrorWithoutRawIdentifier() async throws {
        let (project, _, _) = try await migrateTwoLegacySnapshots()
        let missingID = String(repeating: "a", count: 32)
        try await service.database.upsertSnapshot(Snapshot(
            id: missingID,
            projectID: project.id,
            createdAt: Date(),
            cloudState: .localOnly
        ))
        await service.releaseLegacyRecoveryRepository()

        do {
            _ = try await service.listDirectory(snapshotID: missingID, path: "")
            XCTFail("缺失的旧版快照不应返回目录")
        } catch let error as CodeTimeError {
            guard case .restoreSourceUnavailable(let detail) = error else {
                return XCTFail("应返回明确的恢复源不可用错误，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("v2 备份"))
            XCTAssertFalse(detail.contains(missingID))
        }
        await service.releaseLegacyRecoveryRepository()
    }
}
