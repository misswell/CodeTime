import XCTest
import Foundation
import os
@testable import BackupEngine
@testable import SharedModels
@testable import CloudMirrorStore
@testable import Persistence

/// CT-253…CT-254: a local SQLite chunk row is not proof that the cloud still
/// has the object. Incremental reuse must probe remote lifecycle state, re-read
/// missing data, and stop when the state is unknown.
final class RemoteReuseSafetyTests: XCTestCase {
    private var workspace: URL!
    private let masterKey = Data("remote-reuse-key".utf8)
    private let projectID = UUID()

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-reuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        try super.tearDownWithError()
    }

    private func makeProject() throws -> URL {
        let root = workspace.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("reuse-content".utf8).write(to: root.appendingPathComponent("a.txt"))
        return root
    }

    private func engine(
        sink: CloudObjectSink,
        index: InMemoryIndex
    ) -> CloudFirstBackupEngine {
        CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "device-A",
            index: index,
            sink: sink,
            options: BackupRunOptions(
                chunker: ChunkerConfig(minSize: 1024, avgSize: 4096, maxSize: 16 * 1024),
                packObjectsUpTo: nil
            )
        )
    }

    final class InaccessibleSink: CloudObjectSink, @unchecked Sendable {
        let base: InMemoryCloud
        let inaccessibleID: String
        private let isInaccessible: @Sendable () -> Bool

        init(
            base: InMemoryCloud,
            inaccessibleID: String,
            isInaccessible: @escaping @Sendable () -> Bool = { true }
        ) {
            self.base = base
            self.inaccessibleID = inaccessibleID
            self.isInaccessible = isInaccessible
        }

        func hasObject(_ objectID: String) async throws -> Bool {
            try await base.hasObject(objectID)
        }

        @discardableResult
        func putObject(_ payload: Data, objectID: String) async throws -> Bool {
            try await base.putObject(payload, objectID: objectID)
        }

        @discardableResult
        func putNode(_ node: DirectoryNode) async throws -> Bool {
            try await base.putNode(node)
        }

        @discardableResult
        func putPack(_ payload: Data, packID: String) async throws -> Bool {
            try await base.putPack(payload, packID: packID)
        }

        func hasPack(_ packID: String) async throws -> Bool {
            try await base.hasPack(packID)
        }

        func objectState(_ objectID: String) async throws -> CloudObjectState {
            if objectID == inaccessibleID && isInaccessible() {
                return .inaccessible("metadata unavailable")
            }
            return try await base.objectState(objectID)
        }

        func ensureObjectReady(
            _ objectID: String,
            payload: Data,
            storedSize: Int
        ) async throws -> StoredObjectLocation {
            try await base.ensureObjectReady(
                objectID,
                payload: payload,
                storedSize: storedSize
            )
        }

        func packState(_ packID: String) async throws -> CloudObjectState {
            try await base.packState(packID)
        }

        func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String {
            try await base.putManifest(payload, projectID: projectID, snapshotID: snapshotID)
        }

        func putCommit(_ commit: SnapshotCommit) async throws {
            try await base.putCommit(commit)
        }
    }

    func testCT253_MissingCloudObjectIsReuploadedInsteadOfReusedFromIndex() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let first = try await engine(sink: cloud, index: index).run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "first"
        )
        XCTAssertTrue(first.committed)
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        try await cloud.deleteObject(objectID)
        let stillPresent = try await cloud.hasObject(objectID)
        XCTAssertFalse(stillPresent)

        // The source is untouched, so size+mtime would normally reuse the file
        // node. Remote verification must force a re-read and re-upload.
        let second = try await engine(sink: cloud, index: index).run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "second"
        )
        XCTAssertTrue(second.committed)
        XCTAssertGreaterThan(second.objectsUploaded, 0)
        let reuploaded = try await cloud.hasObject(objectID)
        XCTAssertTrue(reuploaded, "缺失对象必须重新上传")

        let destination = workspace.appendingPathComponent("restored", isDirectory: true)
        let reader = CloudRestoreEngine(masterKey: masterKey, source: cloud, options: RestoreOptions(sourceRoots: [project]))
        _ = try await reader.restore(
            projectID: projectID,
            snapshotID: "second",
            target: .project,
            destination: destination
        )
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("a.txt")),
            Data("reuse-content".utf8)
        )
    }

    func testCT265_UploadedLocalButDeletedRemoteObjectIsReuploaded() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let spool = workspace.appendingPathComponent("spool/pending", isDirectory: true)
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, retryBaseDelay: 0)
        )
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "device-A",
            index: index,
            sink: queue,
            options: BackupRunOptions(
                chunker: ChunkerConfig(minSize: 1024, avgSize: 4096, maxSize: 16 * 1024),
                packObjectsUpTo: nil
            )
        )
        _ = try await engine.run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "first"
        )
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        try await cloud.deleteObject(objectID)
        // Simulate the dangerous production state: journal says uploaded, but
        // the local spool was already cleaned and the cloud object is gone.
        try await index.enqueueUploads([
            PendingUploadV3(
                taskID: "object:\(objectID)",
                objectID: objectID,
                localPath: spool.appendingPathComponent("object-\(objectID)").path,
                remotePath: UploadQueue.objectKind,
                fileSize: 1,
                state: .uploadedPendingCleanup,
                retryCount: 0
            )
        ])
        let second = try await engine.run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "second"
        )
        XCTAssertTrue(second.committed)
        let reuploaded = try await cloud.hasObject(objectID)
        XCTAssertTrue(reuploaded, "终态 journal 不得掩盖已删除的云端对象")
    }

    func testCT267_RemoteMetadataInaccessibleThroughUploadQueue() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        _ = try await engine(sink: cloud, index: index).run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "first"
        )
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        let broken = InaccessibleSink(base: cloud, inaccessibleID: objectID)
        let spool = workspace.appendingPathComponent("spool-ct267/pending", isDirectory: true)
        let queue = UploadQueue(
            base: broken,
            index: index,
            configuration: .init(spoolRoot: spool, retryBaseDelay: 0)
        )
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "device-A",
            index: index,
            sink: queue,
            options: BackupRunOptions(
                chunker: ChunkerConfig(minSize: 1024, avgSize: 4096, maxSize: 16 * 1024),
                packObjectsUpTo: nil
            )
        )
        do {
            _ = try await engine.run(
                projectID: projectID,
                root: project,
                matcher: ExclusionMatcher(rules: []),
                snapshotID: "second"
            )
            XCTFail("远端元数据不可访问时必须中止")
        } catch {
            // expected
        }
        XCTAssertNil(cloud.commits["second"])
    }

    class ForwardingSink: CloudObjectSink, @unchecked Sendable {
        let base: InMemoryCloud
        init(base: InMemoryCloud) { self.base = base }
        func hasObject(_ objectID: String) async throws -> Bool { try await base.hasObject(objectID) }
        @discardableResult func putObject(_ payload: Data, objectID: String) async throws -> Bool {
            try await base.putObject(payload, objectID: objectID)
        }
        @discardableResult func putNode(_ node: DirectoryNode) async throws -> Bool {
            try await base.putNode(node)
        }
        @discardableResult func putPack(_ payload: Data, packID: String) async throws -> Bool {
            try await base.putPack(payload, packID: packID)
        }
        func hasPack(_ packID: String) async throws -> Bool { try await base.hasPack(packID) }
        func objectState(_ objectID: String) async throws -> CloudObjectState {
            try await base.objectState(objectID)
        }
        func ensureObjectReady(
            _ objectID: String,
            payload: Data,
            storedSize: Int
        ) async throws -> StoredObjectLocation {
            try await base.ensureObjectReady(objectID, payload: payload, storedSize: storedSize)
        }
        func packState(_ packID: String) async throws -> CloudObjectState {
            try await base.packState(packID)
        }
        func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String {
            try await base.putManifest(payload, projectID: projectID, snapshotID: snapshotID)
        }
        func putCommit(_ commit: SnapshotCommit) async throws {
            try await base.putCommit(commit)
        }
    }

    final class MissingDurabilitySink: ForwardingSink {
        override func objectState(_ objectID: String) async throws -> CloudObjectState { .failed("lost") }
        override func packState(_ packID: String) async throws -> CloudObjectState { .failed("lost") }
    }

    final class ManifestFailSink: ForwardingSink {
        enum Failure: Error { case manifest }
        override func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String {
            throw Failure.manifest
        }
    }

    func testCT271_CorruptOrLostRemoteObjectBlocksCommit() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let sink = MissingDurabilitySink(base: cloud)
        do {
            _ = try await engine(sink: sink, index: index).run(
                projectID: projectID,
                root: project,
                matcher: ExclusionMatcher(rules: []),
                snapshotID: "lost"
            )
            XCTFail("最终一致性检查必须阻止 Commit")
        } catch {
            // expected
        }
        XCTAssertNil(cloud.commits["lost"])
    }

    func testCT272_ManifestUploadFailureBlocksCommit() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let sink = ManifestFailSink(base: cloud)
        do {
            _ = try await engine(sink: sink, index: index).run(
                projectID: projectID,
                root: project,
                matcher: ExclusionMatcher(rules: []),
                snapshotID: "manifest-fail"
            )
            XCTFail("Manifest 上传失败必须阻止 Commit")
        } catch {
            // expected
        }
        XCTAssertNil(cloud.commits["manifest-fail"])
    }

    func testCT273_CommitReferencesOnlyDurableObjects() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let report = try await engine(sink: cloud, index: index).run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "durable"
        )
        XCTAssertTrue(report.committed)
        let files = try await index.fileNodes(projectID: projectID)
        for chunk in files.flatMap(\.chunks) {
            if let packID = chunk.packID {
                let present = try await cloud.hasPack(packID)
                XCTAssertTrue(present)
            } else {
                let present = try await cloud.hasObject(chunk.objectID)
                XCTAssertTrue(present)
            }
        }
    }

    func testCT319_ReuseReceiptSurvivesReopenAndRejectsSameSizeReplacement() async throws {
        let project = try makeProject()
        try Data(repeating: 0x41, count: 64 * 1024).write(to: project.appendingPathComponent("repeat"))
        let cloud = CloudObjectStoreV3(
            root: workspace.appendingPathComponent("cloud"), deviceID: "A", masterKey: masterKey
        )
        try await cloud.prepare(deviceName: "A")
        let dbPath = workspace.appendingPathComponent("reuse.sqlite").path
        let config = UploadQueueConfiguration(spoolRoot: workspace.appendingPathComponent("spool"))
        let firstDB = try SQLiteStore(path: dbPath)
        let first = UploadQueue.verifyingV3(store: cloud, index: firstDB, configuration: config, masterKey: masterKey)
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey, deviceID: "A", index: firstDB, sink: first,
            options: BackupRunOptions(packObjectsUpTo: nil)
        )
        let matcher = ExclusionMatcher(rules: [])
        _ = try await engine.run(projectID: projectID, root: project, matcher: matcher)
        let indexed = try await firstDB.fileNodes(projectID: projectID)
        let id = try XCTUnwrap(indexed.flatMap(\.chunks).first?.objectID)
        let before = await first.reuseVerificationCounts()
        XCTAssertGreaterThan(before.reads, 0)

        let reopened = try SQLiteStore(path: dbPath)
        let next = UploadQueue.verifyingV3(store: cloud, index: reopened, configuration: config, masterKey: masterKey)
        try await next.validateReusableObject(id)
        let receipt = await next.reuseVerificationCounts()
        XCTAssertEqual(receipt.reads, 0)
        XCTAssertEqual(receipt.hits, 1)

        let location = cloud.layout.objectURL(id)
        let original = try Data(contentsOf: location)
        let oldMTime = try location.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        try Data(repeating: 0, count: original.count).write(to: location)
        if let oldMTime {
            try FileManager.default.setAttributes([.modificationDate: oldMTime], ofItemAtPath: location.path)
        }
        do {
            try await next.validateReusableObject(id)
            XCTFail("A stale receipt accepted a corrupted same-size object")
        } catch {}
        let after = await next.reuseVerificationCounts()
        XCTAssertEqual(after.reads, 1)
    }

    func testCT268_SameSizeDifferentContentRemoteObjectFailsReuseValidation() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let spool = workspace.appendingPathComponent("spool-ct268/pending", isDirectory: true)
        let encoder = ObjectEncoder(masterKey: masterKey)
        let queue = UploadQueue(
            base: cloud,
            index: index,
            configuration: .init(spoolRoot: spool, retryBaseDelay: 0),
            reuseValidator: { objectID, isPack in
                guard !isPack else { return }
                let payload = try await cloud.readObject(objectID)
                guard (try? encoder.decode(payload, objectID: objectID)) != nil else {
                    throw CloudObjectLifecycleError.corruptExistingObject(
                        objectID: objectID,
                        detail: "same-size corrupt bytes"
                    )
                }
            }
        )
        let engine = CloudFirstBackupEngine(
            masterKey: masterKey,
            deviceID: "device-A",
            index: index,
            sink: queue,
            options: BackupRunOptions(
                chunker: ChunkerConfig(minSize: 1024, avgSize: 4096, maxSize: 16 * 1024),
                packObjectsUpTo: nil
            )
        )
        _ = try await engine.run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "first"
        )
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        let original = try await cloud.readObject(objectID)
        cloud.corruptObjects[objectID] = Data(repeating: 0, count: original.count)
        do {
            try await queue.validateReusableObject(objectID)
            XCTFail("validator should have rejected corrupt bytes")
        } catch {}
        do {
            _ = try await engine.run(
                projectID: projectID,
                root: project,
                matcher: ExclusionMatcher(rules: []),
                snapshotID: "second"
            )
            XCTFail("同大小但内容损坏的远端对象不能通过复用验证")
        } catch {
            // expected: fail closed
        }
        XCTAssertNil(cloud.commits["second"])
    }

    func testCT254_InaccessibleRemoteStateAbortsBeforeCommit() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        _ = try await engine(sink: cloud, index: index).run(
            projectID: projectID,
            root: project,
            matcher: ExclusionMatcher(rules: []),
            snapshotID: "first"
        )
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        let sink = InaccessibleSink(base: cloud, inaccessibleID: objectID)
        do {
            _ = try await engine(sink: sink, index: index).run(
                projectID: projectID,
                root: project,
                matcher: ExclusionMatcher(rules: []),
                snapshotID: "second"
            )
            XCTFail("远端状态不可读时必须中止，而不是当作缺失或存在")
        } catch {
            // expected: fail closed
        }
        XCTAssertNil(cloud.commits["second"])
    }

    func testTemporarilyInaccessibleObjectIsRecheckedBeforePublishing() async throws {
        let project = try makeProject()
        let cloud = InMemoryCloud()
        let index = InMemoryIndex()
        let matcher = ExclusionMatcher(rules: [])
        _ = try await engine(sink: cloud, index: index).run(
            projectID: projectID, root: project, matcher: matcher, snapshotID: "first"
        )
        let known = try await index.fileNodes(projectID: projectID)
        let objectID = try XCTUnwrap(known.first?.chunks.first?.objectID)
        let unavailable = OSAllocatedUnfairLock(initialState: true)
        let sink = InaccessibleSink(base: cloud, inaccessibleID: objectID) {
            unavailable.withLock { flag in
                defer { flag = false }
                return flag
            }
        }

        let report = try await engine(sink: sink, index: index).run(
            projectID: projectID, root: project, matcher: matcher, snapshotID: "second"
        )

        XCTAssertTrue(report.committed)
        XCTAssertNotNil(cloud.commits["second"])
        XCTAssertEqual(report.objectsUploaded, 0)
    }
}
