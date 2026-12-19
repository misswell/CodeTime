import XCTest
import Foundation
@testable import CodeTimeCore
@testable import SharedModels
@testable import CodeTimeSecurity
@testable import BackupEngine
@testable import Persistence

/// CT-161: the service actually drives the cloud-first engine.
///
/// A local mirror stands in for iCloud so the whole path — settings, project
/// policy, engine selection, snapshot commit, browse/read/restore and local-space
/// reporting — runs without a signed iCloud container.
final class ServiceV3IntegrationTests: XCTestCase {
    private var workspace: URL!
    private var paths: AppPaths!
    private var keychain: KeychainStore!
    private var service: CodeTimeService!

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("service-v3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        paths = AppPaths(root: workspace.appendingPathComponent("data", isDirectory: true))
        keychain = KeychainStore(service: "com.codetime.test.ct161.\(UUID().uuidString)")
        service = try CodeTimeService(paths: paths, keychain: keychain)
    }

    override func tearDownWithError() throws {
        if let keychain { keychain.deleteAllSecrets() }
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        service = nil
        try super.tearDownWithError()
    }

    private func configureV3() async throws -> (Project, URL) {
        _ = try await service.bootstrap()
        let mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
        var settings = try await service.currentSettings()
        settings.engineMode = .cloudFirst
        settings.iCloudEnabled = false
        settings.localMirrorPath = mirror.path
        settings.cachePreset = .minimal
        settings.spoolSoftLimitBytes = 64 * 1024 * 1024
        settings = try await service.saveSettings(settings)

        let projectRoot = workspace.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(
            at: projectRoot.appendingPathComponent("src"),
            withIntermediateDirectories: true
        )
        try Data("hello v3".utf8).write(to: projectRoot.appendingPathComponent("README.md"))
        try Data(String(repeating: "z", count: 60_000).utf8)
            .write(to: projectRoot.appendingPathComponent("src/data.txt"))
        let project = try await service.addProject(url: projectRoot, name: "v3")
        _ = settings
        return (project, mirror)
    }

    func testSchedulerRunsOneMaintenanceTaskAndDrainsOnStop() async throws {
        let scheduler = BackupScheduler(service: service, lockPath: paths.schedulerLock.path)
        let began = expectation(description: "maintenance started")
        let ended = expectation(description: "maintenance stopped")
        let accepted = await scheduler.startMaintenanceIfIdle {
            began.fulfill()
            defer { ended.fulfill() }
            try? await Task.sleep(for: .seconds(20))
        }
        XCTAssertTrue(accepted)
        await fulfillment(of: [began], timeout: 3)
        let duplicate = await scheduler.startMaintenanceIfIdle { XCTFail("重复启动") }
        XCTAssertFalse(duplicate)
        await scheduler.stopAcceptingNewWork()
        await fulfillment(of: [ended], timeout: 3)
        let afterStop = await scheduler.startMaintenanceIfIdle { XCTFail("停止后不得运行") }
        XCTAssertFalse(afterStop)
    }

    func testVerificationWaitsForPendingPublicationAndStillDetectsMissingCommit() async throws {
        let (project, _) = try await configureV3()
        let outcome = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let store = try await service.currentV3Store()
        let commits = try await store.commits(projectID: project.id)
        let commit = try XCTUnwrap(commits.first)
        let id = outcome.snapshot.id
        let marker = store.layout.commitURL(projectID: project.id, snapshotID: id)
        let staged = workspace.appendingPathComponent("staged.commit")
        try FileManager.default.moveItem(at: marker, to: staged)
        try await service.database.enqueueCloudPublish(CloudPublishIntentV3(
            snapshotID: id, projectID: project.id, deviceID: commit.deviceID,
            createdAt: commit.committedAt, stagingDirectoryPath: workspace.path,
            sealedManifest: Data(), manifestPayloadHash: commit.manifestPayloadHash,
            commit: commit, rootNodeID: "root", nodeCount: commit.nodeCount,
            fileCount: commit.fileCount, totalBytes: commit.totalBytes, keyVersion: 1
        ))

        do {
            _ = try await service.verifySnapshot(projectID: project.id, snapshotID: id)
            XCTFail("A staged snapshot must not be marked verified")
        } catch is SnapshotPublicationPending {}
        await service.runMaintenanceIfDue(.verify)
        let state = try await service.database.maintenanceState(.verify)
        let skipped = try XCTUnwrap(state)
        XCTAssertEqual(skipped.failureCount, 0)
        XCTAssertNil(skipped.lastSuccessAt)
        XCTAssertNotNil(skipped.lastSkippedReason)
        let attempted = try XCTUnwrap(skipped.lastAttemptAt)
        XCTAssertEqual(skipped.nextRunAt, attempted.addingTimeInterval(300))

        await service.runMaintenanceIfDue(.cleanup)
        let cleanupState = try await service.database.maintenanceState(.cleanup)
        let cleanup = try XCTUnwrap(cleanupState)
        XCTAssertEqual(cleanup.failureCount, 0)
        XCTAssertNil(cleanup.lastSuccessAt)
        XCTAssertTrue(cleanup.lastSkippedReason?.contains("发布") == true)
        let cleanupAttempt = try XCTUnwrap(cleanup.lastAttemptAt)
        XCTAssertEqual(cleanup.nextRunAt, cleanupAttempt.addingTimeInterval(300))
        let manual = try await service.runV3GarbageCollection(applyDeletions: true)
        XCTAssertTrue(manual?.skippedReason?.contains("发布") == true)
        XCTAssertEqual(V3GCError.unsafe("缺少根节点").localizedDescription, "缺少根节点")

        try await service.database.removeCloudPublish(id)
        do {
            _ = try await service.verifyCloud()
            XCTFail("Missing commit without a pending intent must fail")
        } catch let error as CloudRestoreError {
            XCTAssertEqual(error, .commitMissing(id))
        }
        try FileManager.default.moveItem(at: staged, to: marker)
        await service.runMaintenanceIfDue(.verify, now: attempted.addingTimeInterval(301))
        let completed = try await service.database.maintenanceState(.verify)
        XCTAssertNotNil(completed?.lastSuccessAt)
        XCTAssertNil(completed?.lastSkippedReason)
    }

    func testLocalReclaimMaintenanceHonorsConfiguredCycleOutsideICloud() async throws {
        _ = try await configureV3()
        var settings = try await service.currentSettings()
        settings.scheduler.localReclaimIntervalHours = 2
        settings = try await service.saveSettings(settings)
        XCTAssertEqual(settings.scheduler.localReclaimIntervalHours, 2)

        let started = Date()
        await service.runMaintenanceIfDue(.localReclaim, now: started)
        let storedState = try await service.database.maintenanceState(.localReclaim)
        let state = try XCTUnwrap(storedState)
        XCTAssertNil(state.lastSuccessAt)
        XCTAssertEqual(state.failureCount, 0)
        XCTAssertTrue(state.lastSkippedReason?.contains("iCloud") == true)
        let attempted = try XCTUnwrap(state.lastAttemptAt)
        XCTAssertEqual(try XCTUnwrap(state.nextRunAt).timeIntervalSince(attempted), 7_200, accuracy: 2)
    }

    func testConfirmedCommitRepairsFailedSQLiteImportAtStartup() async throws {
        let (project, _) = try await configureV3()
        let link = URL(fileURLWithPath: project.rootPath).appendingPathComponent("readme-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "README.md")
        try await service.database.exec("""
            CREATE TEMP TRIGGER fail_file_index BEFORE INSERT ON v3_file_index
            BEGIN SELECT RAISE(ABORT, 'injected index write failure'); END;
            """)

        let outcome = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertEqual(outcome.snapshot.cloudState, .synced)
        let store = try await service.currentV3Store()
        let published = try await store.commits(projectID: project.id)
        XCTAssertEqual(published.map(\.snapshotID), [outcome.snapshot.id])
        let unfinished = try await service.database.pendingCommitIndexRecords(after: "")
        XCTAssertEqual(unfinished.map(\.snapshotID), [outcome.snapshot.id])
        let failedImport = try await service.database.fileIndex(projectID: project.id)
        XCTAssertTrue(failedImport.isEmpty)
        try await service.database.exec("DROP TRIGGER fail_file_index;")

        let leaseManager = OperationLeaseManager(path: paths.runtimeLease.path)
        let heldLease = try leaseManager.acquire(.exclusive, timeout: 30)
        let released = expectation(description: "competing reconciliation lease released")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            heldLease.release()
            released.fulfill()
        }
        let restarted = try CodeTimeService(paths: paths, keychain: keychain)
        _ = try await restarted.bootstrap()
        await fulfillment(of: [released], timeout: 1)
        let rebuilt = try await restarted.database.fileIndex(projectID: project.id)
        XCTAssertEqual(rebuilt.map(\.path), ["README.md", "readme-link", "src/data.txt"])
        XCTAssertEqual(rebuilt.first { $0.kind == .symlink }?.linkTarget, "README.md")
        let recovered = try await restarted.database.snapshotRecord(outcome.snapshot.id)
        XCTAssertEqual(recovered?.isCommitted, true)
        await restarted.reconcileV3CommittedIndexes()
        let committed = try await store.commits(projectID: project.id)
        XCTAssertEqual(committed, published)
    }

    func testNextBackupRetriesCommittedIndexAfterTransientFailure() async throws {
        let (project, _) = try await configureV3()
        try await service.database.exec("""
            CREATE TEMP TRIGGER fail_file_index BEFORE INSERT ON v3_file_index
            BEGIN SELECT RAISE(ABORT, 'temporary index import failure'); END;
            """)
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        await service.reconcileV3CommittedIndexes()
        let pending = try await service.database.pendingCommitIndexRecords(after: "")
        XCTAssertEqual(pending.map(\.snapshotID), [first.snapshot.id])
        try await service.database.exec("DROP TRIGGER fail_file_index")

        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let record = try await service.database.snapshotRecord(second.snapshot.id)
        XCTAssertEqual(record?.parentSnapshotID, first.snapshot.id)
        let remaining = try await service.database.pendingCommitIndexRecords(after: "")
        XCTAssertTrue(remaining.isEmpty)
        let store = try await service.currentV3Store()
        let commits = try await store.commits(projectID: project.id)
        XCTAssertEqual(Set(commits.map(\.snapshotID)), [first.snapshot.id, second.snapshot.id])
        XCTAssertEqual(commits.count, 2)
    }

    func testNewBackupWaitsForIndexRecoveryBeforeChoosingParent() async throws {
        let (project, _) = try await configureV3()
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let store = try await service.currentV3Store()
        try await service.database.updateSnapshotRecord(
            first.snapshot.id,
            commitState: .pending
        )
        try await service.database.exec("""
            CREATE TEMP TRIGGER fail_file_index BEFORE INSERT ON v3_file_index
            BEGIN SELECT RAISE(ABORT, 'temporary index import failure'); END;
            """)
        await service.reconcileV3CommittedIndexes()
        let pending = try await service.database.pendingCommitIndexRecords(after: "")
        XCTAssertEqual(pending.map(\.snapshotID), [first.snapshot.id])
        let confirmedCommit = try await store.confirmedCommitForIndex(
            projectID: project.id,
            snapshotID: first.snapshot.id
        )
        XCTAssertNotNil(confirmedCommit)

        try await service.database.exec("DROP TRIGGER fail_file_index")
        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let record = try await service.database.snapshotRecord(second.snapshot.id)
        XCTAssertEqual(record?.parentSnapshotID, first.snapshot.id)
        let remaining = try await service.database.pendingCommitIndexRecords(after: "")
        XCTAssertTrue(remaining.isEmpty)
    }

    func testLatePublishOfOlderSnapshotDoesNotRewindProjectRuntime() async throws {
        let (project, _) = try await configureV3()
        let olderAt = Date(timeIntervalSince1970: 1_800_000_000)
        let newerAt = olderAt.addingTimeInterval(600)
        let olderID = UUID().uuidString
        let newerID = UUID().uuidString

        try await service.database.upsertSnapshot(Snapshot(
            id: olderID,
            projectID: project.id,
            createdAt: olderAt,
            cloudState: .pending
        ))
        try await service.database.upsertSnapshot(Snapshot(
            id: newerID,
            projectID: project.id,
            createdAt: newerAt,
            cloudState: .pending
        ))
        _ = try await service.database.recordLatestSnapshotIfNewer(
            projectID: project.id,
            snapshotID: newerID,
            createdAt: newerAt
        )

        let olderCommit = SnapshotCommit(
            snapshotID: olderID,
            projectID: project.id,
            deviceID: "test-device",
            parentSnapshotID: nil,
            committedAt: olderAt,
            manifestPayloadHash: "older-manifest",
            nodeCount: 0,
            fileCount: 0,
            totalBytes: 0
        )
        let intent = CloudPublishIntentV3(
            snapshotID: olderID,
            projectID: project.id,
            deviceID: "test-device",
            createdAt: olderAt,
            stagingDirectoryPath: workspace.appendingPathComponent("unused").path,
            sealedManifest: Data(),
            manifestPayloadHash: "older-manifest",
            commit: olderCommit,
            rootNodeID: "older-root",
            nodeCount: 0,
            fileCount: 0,
            totalBytes: 0,
            keyVersion: 1
        )

        await service.markV3CloudPublished(intent)

        let storedProject = try await service.database.project(id: project.id)
        let current = try XCTUnwrap(storedProject)
        XCTAssertEqual(
            current.lastBackupAt?.timeIntervalSince1970 ?? 0,
            newerAt.timeIntervalSince1970,
            accuracy: 0.001
        )
        XCTAssertEqual(current.lastSnapshotID, newerID)
        let olderSnapshot = try await service.database.snapshot(id: olderID)
        let newerSnapshot = try await service.database.snapshot(id: newerID)
        XCTAssertEqual(olderSnapshot?.cloudState, .synced)
        XCTAssertEqual(newerSnapshot?.cloudState, .pending)
    }

    func testRefreshSnapshotsPreservesPendingLocalVersionAndItsSchedule() async throws {
        let (project, _) = try await configureV3()
        let baseline = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        let pendingAt = Date().addingTimeInterval(300)
        let pendingID = UUID().uuidString

        try await service.database.upsertSnapshot(Snapshot(
            id: pendingID,
            projectID: project.id,
            createdAt: pendingAt,
            summary: "本地快照等待发布",
            fileCount: 1,
            totalSize: 1,
            cloudState: .pending
        ))
        try await service.database.upsertSnapshotRecord(SnapshotRecordV3(
            snapshotID: pendingID,
            projectID: project.id,
            parentSnapshotID: baseline.snapshot.id,
            createdAt: pendingAt,
            rootNodeID: "pending-root",
            fileCount: 1,
            totalBytes: 1
        ))
        _ = try await service.database.recordLatestSnapshotIfNewer(
            projectID: project.id,
            snapshotID: pendingID,
            createdAt: pendingAt
        )

        let listed = try await service.refreshSnapshots(projectID: project.id)
        XCTAssertEqual(listed.first?.id, pendingID)
        XCTAssertTrue(listed.contains { $0.id == baseline.snapshot.id })

        let storedProject = try await service.database.project(id: project.id)
        let current = try XCTUnwrap(storedProject)
        XCTAssertEqual(current.lastSnapshotID, pendingID)
        XCTAssertEqual(
            current.lastBackupAt?.timeIntervalSince1970 ?? 0,
            pendingAt.timeIntervalSince1970,
            accuracy: 0.001
        )
    }

    func testTimelineSearchIsOfflineVersionScopedAndReportsMissingPages() async throws {
        let (project, mirror) = try await configureV3()
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot.id
        let partial = try await service.searchTimelineIndex(snapshotID: first, query: "data")
        XCTAssertTrue(partial.truncated)
        XCTAssertTrue(partial.entries.isEmpty)
        XCTAssertNotNil(partial.truncationReason)
        _ = try await service.timelineDirectory(snapshotID: first, path: "src")
        let source = URL(fileURLWithPath: project.rootPath)
        try Data("new".utf8).write(to: source.appendingPathComponent("src/new.txt"))
        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot.id
        _ = try await service.timelineDirectory(snapshotID: second, path: "src")
        try FileManager.default.moveItem(at: mirror, to: workspace.appendingPathComponent("offline"))
        let offline = try CodeTimeService(paths: paths, keychain: keychain)
        let old = try await offline.searchTimelineIndex(snapshotID: first, query: ".TXT")
        let new = try await offline.searchTimelineIndex(snapshotID: second, query: "src/")
        XCTAssertFalse(old.truncated)
        XCTAssertEqual(old.entries.map(\.path), ["src/data.txt"])
        XCTAssertEqual(new.entries.map(\.path), ["src/data.txt", "src/new.txt"])
        let limited = try await offline.searchTimelineIndex(snapshotID: second, query: ".txt", limits: SearchLimits(maxResults: 1))
        XCTAssertEqual(limited.entries.count, 1)
        XCTAssertTrue(limited.truncated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirror.path))
    }

    func testTimelineUsesCommittedRootsAndReusesOfflineListingsWithoutAuthorizingRestore() async throws {
        let (project, mirror) = try await configureV3()
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot.id
        let firstRecord = try await service.database.snapshotRecord(first)
        let root = try XCTUnwrap(firstRecord).rootNodeID
        let seeded = try await service.database.cachedDirectory(projectID: project.id, nodeID: root)
        XCTAssertEqual(seeded?.entries.map(\.name), ["src", "README.md"])
        let other = try await service.database.cachedDirectory(projectID: UUID(), nodeID: root)
        XCTAssertNil(other)
        let nested = try await service.timelineDirectory(snapshotID: first, path: "src")
        XCTAssertEqual(nested.map(\.path), ["src/data.txt"])
        let source = URL(fileURLWithPath: project.rootPath)
        try Data("new".utf8).write(to: source.appendingPathComponent("src/new.txt"))
        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot.id
        let newer = try await service.timelineDirectory(snapshotID: second, path: "src")
        XCTAssertEqual(newer.map(\.name), ["data.txt", "new.txt"])
        try FileManager.default.moveItem(at: mirror, to: workspace.appendingPathComponent("offline"))
        let offline = try CodeTimeService(paths: paths, keychain: keychain)
        let oldListing = try await offline.timelineDirectory(snapshotID: first, path: "src")
        let newListing = try await offline.timelineDirectory(snapshotID: second, path: "src")
        XCTAssertEqual(oldListing, nested)
        XCTAssertEqual(newListing, newer)
        let target = workspace.appendingPathComponent("unavailable")
        do {
            _ = try await service.restore(RestoreRequest(
                projectID: project.id, snapshotID: first, relativePath: "src", mode: .copy, destination: target
            ))
            XCTFail("A cached directory cannot authorize a restore without a commit")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testTimelinePreviewUsesCachedDirectoryWithoutReloadingManifestOrCommit() async throws {
        let (project, _) = try await configureV3()
        let snapshotID = try await service.createSnapshot(
            projectID: project.id,
            trigger: .manual
        ).snapshot.id
        _ = try await service.timelineDirectory(snapshotID: snapshotID, path: "")
        _ = try await service.timelineDirectory(snapshotID: snapshotID, path: "src")

        let store = try await service.currentV3Store()
        let manifest = store.layout.manifestURL(projectID: project.id, snapshotID: snapshotID)
        let commit = store.layout.commitURL(projectID: project.id, snapshotID: snapshotID)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.removeItem(at: commit)

        do {
            _ = try await service.readFile(
                snapshotID: snapshotID,
                path: "src/data.txt",
                maxBytes: 1_000_000
            )
            XCTFail("删除 manifest 和 commit 后，完整恢复路径必须失败")
        } catch {
            // Expected: this proves the preview test exercises the cached fast path.
        }

        let data = try await service.readTimelineFile(
            snapshotID: snapshotID,
            path: "src/data.txt",
            maxBytes: 1_000_000
        )
        XCTAssertEqual(data, Data(String(repeating: "z", count: 60_000).utf8))
    }

    func testTimelineIndexTrimsOldPagesAndRejectsCorruption() async throws {
        let database = service.database
        let project = UUID()
        // Fill the metadata budget in one SQLite transaction without touching iCloud.
        try await database.exec("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 16)
            INSERT INTO timeline_directories(project_id,node_id,checksum,bytes,payload)
            SELECT 'test', CAST(i AS TEXT), 'bad', 1048576, zeroblob(1048576) FROM n;
            """)
        let page = TimelineDirectory(DirectoryNode(path: "", files: [], directories: [], nodeID: "test-root"))
        try await database.cacheDirectory(page, projectID: project)
        let total = try await database.scalarInt("SELECT sum(bytes) FROM timeline_directories")
        XCTAssertLessThanOrEqual(total, 16 * 1024 * 1024)
        let current = try await database.cachedDirectory(projectID: project, nodeID: page.nodeID)
        XCTAssertNotNil(current)
        try await database.exec("UPDATE timeline_directories SET checksum = 'bad' WHERE node_id='test-root'")
        let corrupt = try await database.cachedDirectory(projectID: project, nodeID: page.nodeID)
        XCTAssertNil(corrupt)
    }

    func testTimelineFolderRestoreExportsOnlySelectedSubtree() async throws {
        let (project, _) = try await configureV3()
        let id = try await service.createSnapshot(projectID: project.id, trigger: .manual).snapshot.id
        let target = workspace.appendingPathComponent("folder-export", isDirectory: true)
        let job = try await service.restore(RestoreRequest(
            projectID: project.id, snapshotID: id, relativePath: "src", mode: .copy, destination: target
        ))
        XCTAssertEqual(job.status, .completed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["src"])
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("src/data.txt")),
                       Data(String(repeating: "z", count: 60_000).utf8))
    }

    func testCT161_ServiceBacksUpBrowsesRestoresAndReportsSpace() async throws {        let (project, mirror) = try await configureV3()

        let outcome = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertNil(outcome.cloudError)
        XCTAssertEqual(outcome.snapshot.cloudState, .synced)
        XCTAssertTrue(outcome.snapshot.fileCount >= 2)

        // v3 namespace, not a v2 generation directory.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: mirror.appendingPathComponent("v3/format.json").path
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: mirror.appendingPathComponent("devices").path
        ), "v3 不应写入 v2 设备目录")

        let listing = try await service.listDirectory(snapshotID: outcome.snapshot.id, path: "")
        XCTAssertTrue(listing.contains { $0.path == "README.md" && !$0.isDirectory })
        XCTAssertTrue(listing.contains { $0.path == "src" && $0.isDirectory })

        let data = try await service.readFile(
            snapshotID: outcome.snapshot.id,
            path: "README.md",
            maxBytes: 1024
        )
        XCTAssertEqual(data, Data("hello v3".utf8))

        // The snapshot list is refreshed from cloud commits, not invented locally.
        let refreshed = try await service.refreshSnapshots(projectID: project.id)
        XCTAssertTrue(refreshed.contains { $0.id == outcome.snapshot.id })

        let destination = workspace.appendingPathComponent("restored", isDirectory: true)
        let job = try await service.restore(RestoreRequest(
            projectID: project.id,
            snapshotID: outcome.snapshot.id,
            relativePath: nil,
            mode: .wholeProject,
            destination: destination
        ))
        XCTAssertEqual(job.status, .completed)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("README.md")),
            Data("hello v3".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("src/data.txt")),
            Data(String(repeating: "z", count: 60_000).utf8)
        )

        let storageStatus = await service.v3StorageStatus()
        let storage = try XCTUnwrap(storageStatus)
        XCTAssertEqual(storage.pendingTasks, 0, "上传确认后不应残留待上传任务")
        XCTAssertEqual(storage.cacheBudgetBytes, 128 * 1024 * 1024)
        XCTAssertGreaterThan(storage.indexedChunkBytes, 0)
        let fetchedSummary = try await service.cloudSummary()
        let cloudSummary = try XCTUnwrap(fetchedSummary)
        XCTAssertGreaterThan(cloudSummary.objectCount, 0)
        XCTAssertEqual(cloudSummary.byteSize, storage.indexedChunkBytes)
        XCTAssertEqual(cloudSummary.generationCount, 1)
        XCTAssertNotNil(cloudSummary.lastPublishedAt)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: mirror.appendingPathComponent("devices").path
        ), "v3 首页摘要不得创建或遍历旧 v2 设备目录")

        let verification = try await service.verifySnapshot(
            projectID: project.id,
            snapshotID: outcome.snapshot.id
        )
        XCTAssertEqual(verification.outcome, .passed, verification.details)
    }

    /// A fresh install with a working cloud target starts on v3, while an install
    /// that already has snapshots keeps the legacy engine until migration.
    func testCT266_ServiceAdapterQueueStoreDetectsDeletedCloudPack() async throws {
        let (project, mirror) = try await configureV3()
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertNil(first.cloudError)

        let devices = mirror.appendingPathComponent("v3/devices", isDirectory: true)
        let enumerator = FileManager.default.enumerator(
            at: devices,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [],
            errorHandler: { _, _ in true }
        )
        var victim: URL?
        while let url = enumerator?.nextObject() as? URL {
            if url.path.contains("/packs/"),
               (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                victim = url
                break
            }
        }
        let packURL = try XCTUnwrap(victim, "云端应至少有一个 Pack")
        try FileManager.default.removeItem(at: packURL)

        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertNil(second.cloudError)
        let verified = try await service.verifySnapshot(
            projectID: project.id,
            snapshotID: second.snapshot.id
        )
        XCTAssertEqual(verified.outcome, .passed, verified.details)
    }

    func testCT269_ServiceAdapterQueueStoreDetectsDeletedCloudObject() async throws {
        let (project, mirror) = try await configureV3()
        // Force at least one standalone object: small files are packed below the
        // default pack threshold.
        let big = URL(fileURLWithPath: project.rootPath, isDirectory: true)
            .appendingPathComponent("big.bin")
        try Data((0..<(1024 * 1024)).map { _ in UInt8.random(in: 0...255) }).write(to: big)
        let first = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertNil(first.cloudError)

        let devices = mirror.appendingPathComponent("v3/devices", isDirectory: true)
        let enumerator = FileManager.default.enumerator(
            at: devices,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [],
            errorHandler: { _, _ in true }
        )
        var victim: URL?
        while let url = enumerator?.nextObject() as? URL {
            if url.path.contains("/objects/"),
               (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                victim = url
                break
            }
        }
        let objectURL = try XCTUnwrap(victim, "云端应至少有一个 standalone object")
        try FileManager.default.removeItem(at: objectURL)

        let second = try await service.createSnapshot(projectID: project.id, trigger: .manual)
        XCTAssertNil(second.cloudError)
        let verified = try await service.verifySnapshot(
            projectID: project.id,
            snapshotID: second.snapshot.id
        )
        XCTAssertEqual(verified.outcome, .passed, verified.details)
    }

    func testCT165_OnboardingStartsFreshInstallOnV3() async throws {
        _ = try await service.bootstrap()
        let mirror = workspace.appendingPathComponent("mirror", isDirectory: true)
        var settings = try await service.currentSettings()
        settings.engineMode = .kopia
        settings.hasCompletedOnboarding = false
        settings.iCloudEnabled = false
        settings.localMirrorPath = mirror.path
        _ = try await service.saveSettings(settings)

        try await service.completeOnboarding()
        let after = try await service.currentSettings()
        XCTAssertEqual(after.engineMode, .cloudFirst, "全新安装没有旧历史时应直接使用 v3")
        XCTAssertTrue(after.hasCompletedOnboarding)
    }

    /// CT-166: cancellation must travel Service → Adapter → Engine. The backup is
    /// stopped only after the engine has actually started uploading, so this test
    /// cannot pass by cancelling before the work task ran.
    func testCT168_ServiceCancellationStopsEngineBeforeCommit() async throws {
        let (project, mirror) = try await configureV3()
        let big = URL(fileURLWithPath: project.rootPath, isDirectory: true)
            .appendingPathComponent("src/big.bin")
        try writeRandomFile(big, bytes: 48 * 1024 * 1024)

        let task = Task {
            try await service.createSnapshot(projectID: project.id, trigger: .manual)
        }

        // Wait until the engine has written at least one object. That proves the
        // cancellation reaches a run that is already publishing data.
        var observedObject = false
        for _ in 0..<5_000 {
            if containsRegularFile(
                under: mirror.appendingPathComponent("v3", isDirectory: true),
                suffix: nil
            ) {
                observedObject = true
                break
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(observedObject, "备份未开始写入云端对象，取消测试无效")
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("取消后的备份不得成功返回")
        } catch {
            XCTAssertTrue(
                Self.isCancellationError(error),
                "取消必须以取消错误结束，而不是失败重试：\(error)"
            )
        }

        let snapshots = try await service.snapshots(projectID: project.id)
        XCTAssertTrue(snapshots.isEmpty, "取消的备份不得发布可见快照")
        let interrupted = try await service.database.jobs(
            projectID: project.id,
            states: [.interrupted],
            limit: 10
        )
        XCTAssertFalse(interrupted.isEmpty, "取消的备份任务必须标记为 interrupted")
        let after = try await service.currentSettings()
        XCTAssertEqual(after.engineMode, .cloudFirst)
    }

    private func writeRandomFile(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        defer { try? input.close() }
        var remaining = bytes
        while remaining > 0 {
            let block = input.readData(ofLength: min(1024 * 1024, remaining))
            guard !block.isEmpty else { break }
            try output.write(contentsOf: block)
            remaining -= block.count
        }
    }

    private func containsRegularFile(under root: URL, suffix: String?) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        for case let url as URL in enumerator {
            guard url.path.contains("/objects/") || url.path.contains("/packs/") else {
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                continue
            }
            if let suffix, !url.lastPathComponent.hasSuffix(suffix) { continue }
            return true
        }
        return false
    }

    private static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let code = error as? CodeTimeError, case .cancelled = code { return true }
        if let engine = error as? CloudFirstEngineError, case .cancelled = engine { return true }
        return false
    }
}
