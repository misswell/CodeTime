import XCTest
import Foundation
@testable import BackupEngine
@testable import SharedModels
@testable import Persistence

/// CT-159: the durable upload queue. Un-uploaded encrypted data must survive a
/// failure, never be evicted to free space, and must resume without re-encoding.
final class UploadQueueTests: XCTestCase {

    enum GateError: Error, Equatable { case offline }

    /// Wraps the in-memory cloud with an on/off switch so an "offline" iCloud can
    /// be simulated without touching the network.
    final class GatedCloud: CloudObjectSink, @unchecked Sendable {
        let base: InMemoryCloud
        var offline = false
        var attempts = 0
        private let lock = NSLock()

        init(base: InMemoryCloud) { self.base = base }

        func hasObject(_ objectID: String) async throws -> Bool {
            try await base.hasObject(objectID)
        }

        func hasPack(_ packID: String) async throws -> Bool {
            try await base.hasPack(packID)
        }

        @discardableResult
        func putObject(_ payload: Data, objectID: String) async throws -> Bool {
            lock.lock(); attempts += 1; let down = offline; lock.unlock()
            if down { throw GateError.offline }
            return try await base.putObject(payload, objectID: objectID)
        }

        @discardableResult
        func putPack(_ payload: Data, packID: String) async throws -> Bool {
            lock.lock(); attempts += 1; let down = offline; lock.unlock()
            if down { throw GateError.offline }
            return try await base.putPack(payload, packID: packID)
        }

        @discardableResult
        func putNode(_ node: DirectoryNode) async throws -> Bool {
            if offline { throw GateError.offline }
            return try await base.putNode(node)
        }

        func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String {
            if offline { throw GateError.offline }
            return try await base.putManifest(payload, projectID: projectID, snapshotID: snapshotID)
        }

        func putCommit(_ commit: SnapshotCommit) async throws {
            if offline { throw GateError.offline }
            try await base.putCommit(commit)
        }
    }

    private func spoolDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("spool-\(UUID().uuidString)", isDirectory: true)
    }

    private func spoolFiles(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isRegularFileKey]
        )) ?? []
    }

    private let objectID = String(repeating: "a", count: 64)

    func testCT159_FailedUploadKeepsSpooledBytesAndResumeCompletes() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let cloud = GatedCloud(base: InMemoryCloud())
        let index = InMemoryIndex()
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 1 << 20, uploadConcurrency: 2, retryBaseDelay: 0)
        )

        let payload = Data(repeating: 0xAB, count: 4096)
        cloud.offline = true
        do {
            _ = try await queue.putObject(payload, objectID: objectID)
            XCTFail("离线时上传必须失败")
        } catch {
            // expected
        }

        // The encrypted payload is still on disk and the journal still owes it.
        XCTAssertEqual(spoolFiles(spool).count, 1, "失败的上传必须保留加密数据")
        XCTAssertEqual(spoolFiles(spool).first.flatMap { try? Data(contentsOf: $0) }, payload)
        let pending = try await index.pendingUploads(state: nil, limit: 10)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.state, .failed)
        XCTAssertEqual(pending.first?.retryCount, 1)
        let pendingBytes = try await index.pendingUploadBytes()
        XCTAssertEqual(pendingBytes, Int64(payload.count))

        // Network returns: the queue uploads from the spool, no re-encode needed.
        cloud.offline = false
        let report = await queue.resumePending()
        XCTAssertEqual(report.uploaded, 1)
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(report.bytesUploaded, Int64(payload.count))
        XCTAssertTrue(spoolFiles(spool).isEmpty, "确认上传后必须释放待上传副本")
        let remaining = try await index.pendingUploads(state: nil, limit: 10)
        XCTAssertEqual(remaining.count, 0)
        XCTAssertEqual(cloud.base.objects[objectID], payload)
    }

    func testCT159_SoftLimitPausesInsteadOfDeletingStagedData() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let cloud = GatedCloud(base: InMemoryCloud())
        let index = InMemoryIndex()
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 5000, retryBaseDelay: 0)
        )

        let first = Data(repeating: 1, count: 4000)
        cloud.offline = true
        _ = try? await queue.putObject(first, objectID: objectID)

        let secondID = String(repeating: "b", count: 64)
        do {
            _ = try await queue.putObject(Data(repeating: 2, count: 2000), objectID: secondID)
            XCTFail("超过待上传软上限时必须暂停，而不是继续写入")
        } catch let error as UploadQueueError {
            guard case .spoolFull(let pendingBytes, let limit) = error else {
                return XCTFail("期望 spoolFull，实际 \(error)")
            }
            XCTAssertEqual(pendingBytes, 4000)
            XCTAssertEqual(limit, 5000)
        }

        XCTAssertEqual(spoolFiles(spool).count, 1, "已暂存的数据不得因上限被删除")
        let kept = try await index.pendingUploads(state: nil, limit: 10)
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(spoolFiles(spool).first.flatMap { try? Data(contentsOf: $0) }, first)
    }

    /// A project bigger than the spool ceiling must still upload: the queue
    /// drains what is staged before refusing to grow, so the snapshot becomes a
    /// series of bounded batches instead of failing on the first chunk past the
    /// limit.
    ///
    /// The backlog has to be REAL for this to mean anything. `putObject` uploads
    /// synchronously, so a healthy cloud never lets the spool reach the ceiling;
    /// the state that strands a large project is "spool already full from an
    /// earlier failure, cloud now reachable". That is what this sets up: fill the
    /// spool while offline, then restore the network and add one more object.
    func testSpoolCeilingDrainsBacklogInsteadOfFailingTheSnapshot() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let cloud = GatedCloud(base: InMemoryCloud())
        let index = InMemoryIndex()
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 5000, retryBaseDelay: 0)
        )

        // Offline: the first object stays in the spool and fills most of it.
        cloud.offline = true
        _ = try? await queue.putObject(Data(repeating: 1, count: 4000), objectID: objectID)
        XCTAssertEqual(spoolFiles(spool).count, 1, "离线时数据必须留在待上传目录")

        // Network returns. The next object does not fit under the ceiling, so the
        // queue has to upload the backlog first instead of refusing.
        cloud.offline = false
        let secondID = String(repeating: "b", count: 64)
        _ = try await queue.putObject(Data(repeating: 2, count: 3000), objectID: secondID)

        XCTAssertEqual(cloud.base.objects.count, 2, "必须先清积压再写入，两个对象都要上传")
        XCTAssertTrue(spoolFiles(spool).isEmpty, "每批确认上传后必须释放待上传副本")
        let pending = try await index.pendingUploads(state: nil, limit: 10)
        XCTAssertTrue(pending.isEmpty)
    }

    /// A volume with no room left must say so. Reporting `spoolFull` here would
    /// tell the user to wait for iCloud, when the real fix is freeing disk space.
    func testNoDiskSpaceReportsDiskExhaustionNotSpoolFull() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        let queue = UploadQueue(
            base: InMemoryCloud(),
            index: InMemoryIndex(),
            configuration: .init(
                spoolRoot: spool,
                softLimitBytes: 2 * 1024 * 1024 * 1024,
                respectFreeDiskSpace: true,
                freeSpaceReserveBytes: Int64.max,
                retryBaseDelay: 0
            )
        )
        do {
            _ = try await queue.putObject(Data(repeating: 1, count: 100), objectID: objectID)
            XCTFail("磁盘没有可用空间时必须报错")
        } catch let error as UploadQueueError {
            guard case .diskSpaceExhausted = error else {
                return XCTFail("期望 diskSpaceExhausted，实际 \(error)")
            }
        }
    }

    /// The drain-before-refusing path must not loop forever when uploads cannot
    /// make progress. Offline, the second attempt has to surface `spoolFull`
    /// rather than spin.
    func testSpoolCeilingStillFailsWhenNothingCanBeUploaded() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        let cloud = GatedCloud(base: InMemoryCloud())
        cloud.offline = true
        let index = InMemoryIndex()
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 5000, retryBaseDelay: 0)
        )

        _ = try? await queue.putObject(Data(repeating: 1, count: 4000), objectID: objectID)
        do {
            _ = try await queue.putObject(
                Data(repeating: 2, count: 2000), objectID: String(repeating: "b", count: 64)
            )
            XCTFail("离线时无法腾出空间，必须报 spoolFull 而不是无限重试")
        } catch let error as UploadQueueError {
            guard case .spoolFull = error else {
                return XCTFail("期望 spoolFull，实际 \(error)")
            }
        }
        XCTAssertEqual(spoolFiles(spool).count, 1, "失败时不得删除已暂存的数据")
    }

    /// Free disk space is the stricter ceiling when it is lower than the
    /// configured limit, so a nearly full Mac never lets the spool take the
    /// whole configured budget and wedge the system.
    func testFreeDiskSpaceReserveBecomesTheStricterCeiling() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        let queue = UploadQueue(
            base: InMemoryCloud(),
            index: InMemoryIndex(),
            configuration: .init(
                spoolRoot: spool,
                softLimitBytes: 8 * 1024 * 1024 * 1024,
                respectFreeDiskSpace: true,
                freeSpaceReserveBytes: Int64.max,
                retryBaseDelay: 0
            )
        )
        let limit = await queue.effectiveLimitForTesting
        XCTAssertEqual(limit, 0, "预留空间超过可用空间时，有效上限必须为 0 而不是退回配置值")
    }

    func testCT159_ResumeCleansOrphanWhoseUploadActuallySucceeded() async throws {
        let spool = spoolDirectory()
        defer { try? FileManager.default.removeItem(at: spool) }
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
        let payload = Data("already-uploaded".utf8)
        let file = spool.appendingPathComponent("object-\(objectID)")
        try payload.write(to: file)
        // Simulate a task left behind by a crash an hour ago; a fresh .uploading
        // file may belong to another process that is still uploading.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3700)],
            ofItemAtPath: file.path
        )

        let cloud = GatedCloud(base: InMemoryCloud())
        try await cloud.base.putObject(payload, objectID: objectID)
        let index = InMemoryIndex()
        try await index.enqueueUploads([
            PendingUploadV3(
                taskID: "object:\(objectID)",
                objectID: objectID,
                localPath: file.path,
                remotePath: UploadQueue.objectKind,
                fileSize: Int64(payload.count),
                state: .uploading
            )
        ])

        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 1 << 20, retryBaseDelay: 0)
        )
        let report = await queue.resumePending()
        XCTAssertEqual(report.alreadyPresent, 1)
        XCTAssertEqual(report.failed, 0)
        XCTAssertTrue(spoolFiles(spool).isEmpty)
        let remaining = try await index.pendingUploads(state: nil, limit: 10)
        XCTAssertEqual(remaining.count, 0)
    }

    func testCT177_RetryBackoffIsDurableAcrossQueueInstances() async throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-backoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let spool = work.appendingPathComponent("spool", isDirectory: true)
        let database = try SQLiteStore(path: work.appendingPathComponent("meta.sqlite").path)
        let cloud = GatedCloud(base: InMemoryCloud())
        cloud.offline = true

        let firstQueue = UploadQueue(
            base: cloud,
            index: database,
            configuration: .init(
                spoolRoot: spool,
                softLimitBytes: 1 << 20,
                retryBaseDelay: 0.15,
                retryMaxDelay: 0.15,
                retryJitterFraction: 0
            )
        )
        let payload = Data(repeating: 0x5A, count: 2048)
        _ = try? await firstQueue.putObject(payload, objectID: objectID)

        let stored = try await database.pendingUploads(state: .failed, limit: 10)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.retryCount, 1)
        let nextAttempt = try XCTUnwrap(stored.first?.nextAttemptAt)
        XCTAssertGreaterThan(nextAttempt, Date(), "失败任务必须持久化退避时间")

        // A second process/launch must not ignore the backoff.
        cloud.offline = false
        let secondQueue = UploadQueue(
            base: cloud,
            index: database,
            configuration: .init(
                spoolRoot: spool,
                softLimitBytes: 1 << 20,
                retryBaseDelay: 0.15,
                retryMaxDelay: 0.15,
                retryJitterFraction: 0
            )
        )
        let deferred = await secondQueue.resumePending()
        XCTAssertEqual(deferred.deferred, 1)
        XCTAssertEqual(deferred.uploaded, 0)
        XCTAssertEqual(cloud.attempts, 1, "退避期间不得再次尝试上传")

        try await Task.sleep(nanoseconds: 250_000_000)
        let resumed = await secondQueue.resumePending()
        XCTAssertEqual(resumed.uploaded, 1)
        XCTAssertEqual(cloud.attempts, 2)
        let remaining = try await database.pendingUploads(state: nil, limit: 10)
        XCTAssertTrue(remaining.isEmpty)
        await database.close()
    }

    func testCT159_EngineOfflineKeepsSpoolAndCommitsAfterResume() async throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-engine-\(UUID().uuidString)", isDirectory: true)
        let root = work.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        for index in 1...6 {
            try Data("offline-file-\(index)".utf8).write(to: root.appendingPathComponent("f\(index).txt"))
        }

        let spool = work.appendingPathComponent("spool", isDirectory: true)
        let cloud = GatedCloud(base: InMemoryCloud())
        let index = InMemoryIndex()
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, softLimitBytes: 1 << 20, retryBaseDelay: 0)
        )
        let projectID = UUID()
        let masterKey = Data("queue-test-key".utf8)
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "device-A",
            index: index,
            sink: queue,
            options: BackupRunOptions(
                chunker: ChunkerConfig(minSize: 1024, avgSize: 4096, maxSize: 16 * 1024)
            )
        )
        let matcher = ExclusionMatcher(rules: ExclusionPresets.defaultRules())

        cloud.offline = true
        do {
            _ = try await engine.run(projectID: projectID, root: root, matcher: matcher)
            XCTFail("离线时不得发布快照")
        } catch {
            // expected: the pack upload failed
        }
        XCTAssertFalse(spoolFiles(spool).isEmpty, "离线时必须保留加密待上传数据")
        let snapshots = try await index.snapshotRecords(projectID: projectID, limit: 10)
        XCTAssertTrue(snapshots.isEmpty, "未上传完成不得写入可用的快照记录")

        cloud.offline = false
        let resumed = await queue.resumePending()
        XCTAssertEqual(resumed.failed, 0)
        XCTAssertGreaterThan(resumed.uploaded, 0)
        XCTAssertTrue(spoolFiles(spool).isEmpty)

        let report = try await engine.run(projectID: projectID, root: root, matcher: matcher)
        XCTAssertTrue(report.committed)

        let restore = CloudRestoreEngine(masterKey: masterKey, source: cloud.base, options: RestoreOptions(sourceRoots: [root]))
        let destination = work.appendingPathComponent("restored", isDirectory: true)
        _ = try await restore.restore(
            projectID: projectID,
            snapshotID: report.snapshotID,
            target: .project,
            destination: destination
        )
        for index in 1...6 {
            XCTAssertEqual(
                try Data(contentsOf: destination.appendingPathComponent("f\(index).txt")),
                Data("offline-file-\(index)".utf8)
            )
        }
    }
}
