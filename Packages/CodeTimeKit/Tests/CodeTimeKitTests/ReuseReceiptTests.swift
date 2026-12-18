import XCTest
import Foundation
import os
@testable import BackupEngine
@testable import CloudMirrorStore
@testable import Persistence
@testable import SharedModels

/// Re-verifying the same object on every backup re-downloaded the whole
/// repository, and Time Machine then pinned those local copies. Receipts must
/// survive the release of the local copy: an object ID denotes exactly one set
/// of bytes, so "verified once" outlives eviction.
final class ReuseReceiptTests: XCTestCase {
    private var workspace: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("reuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        try super.tearDownWithError()
    }

    /// A sink whose provider revision is nil: this is the evicted/dataless state
    /// that used to defeat the cache.
    private struct RevisionCloud: CloudObjectSink, CloudObjectSource, RemoteReuseRevisionProviding {
        var revision = OSAllocatedUnfairLock<String?>(initialState: nil)
        var namespace = "mirror-a"
        var materializedPayload: Data?
        func reuseRevision(_ id: String, isPack: Bool) -> String? { revision.withLock { $0 } }
        func readWithReuseRevision(
            _ id: String, isPack: Bool
        ) async throws -> (payload: Data, revision: String?)? {
            guard let materializedPayload else { return nil }
            revision.withLock { $0 = "evicted" }
            return (materializedPayload, "materialized")
        }
        func reuseContentReceiptKey(_ id: String, isPack: Bool) -> String? {
            "\(namespace):\(isPack):\(id)"
        }
        func hasObject(_ objectID: String) async throws -> Bool { true }
        func putObject(_ payload: Data, objectID: String) async throws -> Bool { true }
        func putNode(_ node: DirectoryNode) async throws -> Bool { true }
        func putPack(_ payload: Data, packID: String) async throws -> Bool { true }
        func hasPack(_ packID: String) async throws -> Bool { true }
        func objectState(_ objectID: String) async throws -> CloudObjectState { .uploaded(storedSize: 1) }
        func ensureObjectReady(_ objectID: String, payload: Data, storedSize: Int) async throws -> StoredObjectLocation {
            StoredObjectLocation(storedSize: storedSize)
        }
        func packState(_ packID: String) async throws -> CloudObjectState { .uploaded(storedSize: 1) }
        func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String { "h" }
        func putCommit(_ commit: SnapshotCommit) async throws {}
        func readObject(_ objectID: String) async throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
        func readPack(_ packID: String) async throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
        func readObjectIfPresent(_ objectID: String) async throws -> Data? { nil }
        func readPackIfPresent(_ packID: String) async throws -> Data? { nil }
        func readNode(_ nodeID: String) async throws -> DirectoryNode { throw CocoaError(.fileReadNoSuchFile) }
        func readManifestPayload(projectID: UUID, snapshotID: String) async throws -> Data {
            throw CocoaError(.fileReadNoSuchFile)
        }
        func readCommit(projectID: UUID, snapshotID: String) async throws -> SnapshotCommit? { nil }
        func commits(projectID: UUID) async throws -> [SnapshotCommit] { [] }
    }

    func testEvictedObjectIsNotVerifiedTwiceWithinTTL() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("index.sqlite").path)
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let queue = UploadQueue(
            base: RevisionCloud(),
            index: database,
            configuration: UploadQueueConfiguration(
                spoolRoot: workspace.appendingPathComponent("spool/pending", isDirectory: true),
                retryBaseDelay: 0,
                reuseVerificationTTL: 60
            ),
            reuseValidator: { _, _ in counter.withLock { $0 += 1 } }
        )

        try await queue.validateReusableObject("a" + String(repeating: "0", count: 63))
        try await queue.validateReusableObject("a" + String(repeating: "0", count: 63))
        try await queue.validateReusableObject("a" + String(repeating: "0", count: 63))

        XCTAssertEqual(
            counter.withLock { $0 }, 1,
            "同一对象在 TTL 内只应校验一次；否则每轮备份都会重下整个仓库"
        )
    }

    func testUnchangedOrOlderReceiptSkipsSQLiteUpdate() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("writes.sqlite").path)
        let original = Date(timeIntervalSince1970: 1_800_000_000)
        try await database.recordReuseVerification("revision", at: original)
        for delta: TimeInterval in [0, -1, 1] {
            try await database.recordReuseVerification("revision", at: original.addingTimeInterval(delta))
            let rows = try await database.query("SELECT changes()", [])
            guard case .int(let count) = rows[0][0] else { return XCTFail("Expected SQLite change count") }
            XCTAssertEqual(count, delta > 0 ? 1 : 0)
            let recorded = try await database.lastReuseVerification("revision")
            XCTAssertEqual(recorded, original.addingTimeInterval(max(0, delta)))
        }
    }

    func testDifferentObjectsAreVerifiedIndependently() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("index2.sqlite").path)
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let queue = UploadQueue(
            base: RevisionCloud(),
            index: database,
            configuration: UploadQueueConfiguration(
                spoolRoot: workspace.appendingPathComponent("spool2/pending", isDirectory: true),
                retryBaseDelay: 0,
                reuseVerificationTTL: 60
            ),
            reuseValidator: { _, _ in counter.withLock { $0 += 1 } }
        )

        try await queue.validateReusableObject("b" + String(repeating: "0", count: 63))
        try await queue.validateReusableObject("c" + String(repeating: "0", count: 63))

        XCTAssertEqual(counter.withLock { $0 }, 2, "不同对象必须各自校验一次")
    }

    func testReceiptSurvivesEvictionButFailedRevisionCannotReuseIt() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("revision.sqlite").path)
        let cloud = RevisionCloud()
        let reject = OSAllocatedUnfairLock(initialState: false)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let queue = UploadQueue(
            base: cloud, index: database,
            configuration: UploadQueueConfiguration(spoolRoot: workspace, reuseVerificationTTL: 60),
            reuseValidator: { _, _ in
                reads.withLock { $0 += 1 }
                if reject.withLock({ $0 }) { throw CocoaError(.fileReadCorruptFile) }
            }
        )
        cloud.revision.withLock { $0 = "revision-one" }
        try await queue.validateReusableObject("old-object")
        cloud.revision.withLock { $0 = nil }
        try await queue.validateReusableObject("old-object")
        XCTAssertEqual(reads.withLock { $0 }, 1)

        cloud.revision.withLock { $0 = "revision-two" }
        reject.withLock { $0 = true }
        for revision in ["revision-two", nil] {
            cloud.revision.withLock { $0 = revision }
            do {
                try await queue.validateReusableObject("old-object")
                XCTFail("新版本校验失败后必须使历史凭证失效")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadCorruptFile)
            }
        }
        XCTAssertEqual(reads.withLock { $0 }, 3)
    }

    func testConfirmedEvictionPreservesOnlyMatchingReceiptAndOriginalAge() async throws {
        typealias Revision = ICloudEvictionManager.Revision
        let database = try SQLiteStore(path: workspace.appendingPathComponent("eviction.sqlite").path)
        let url = workspace.appendingPathComponent("immutable")
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let before = Revision(identity: "a", generation: "1", size: 42, modified: time)
        let after = Revision(identity: "a", generation: "2", size: 42, modified: time)
        let originalDate = time.addingTimeInterval(-600)
        try await database.recordReuseVerification(before.key(url, keyHash: "k"), at: originalDate)
        for changed in [
            Revision(identity: "b", generation: "3", size: 42, modified: time),
            Revision(identity: "a", generation: "4", size: 43, modified: time),
            Revision(identity: "a", generation: "5", size: 42, modified: time.addingTimeInterval(1))
        ] {
            try await before.carryVerification(to: changed, url: url, keyHash: "k", index: database)
            let receipt = try await database.lastReuseVerification(changed.key(url, keyHash: "k"))
            XCTAssertNil(receipt)
        }
        try await before.carryVerification(to: after, url: url, keyHash: "other", index: database)
        let unrelated = try await database.lastReuseVerification(after.key(url, keyHash: "other"))
        XCTAssertNil(unrelated)
        try await before.carryVerification(to: after, url: url, keyHash: "k", index: database)
        let carried = try await database.lastReuseVerification(after.key(url, keyHash: "k"))
        XCTAssertEqual(carried, originalDate)
    }

    func testCoordinatedVerificationRecordsReadRevisionBeforeEviction() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("coordinated.sqlite").path)
        let key = Data(repeating: 3, count: 32)
        let encoded = try ObjectEncoder(masterKey: key).encode(chunk: Data("remote chunk".utf8))
        let cloud = RevisionCloud(materializedPayload: encoded.payload)
        cloud.revision.withLock { $0 = "placeholder" }
        let queue = UploadQueue.verifyingV3(
            store: cloud, index: database,
            configuration: UploadQueueConfiguration(spoolRoot: workspace, reuseVerificationTTL: 60),
            masterKey: key
        )

        try await queue.validateReusableObject(encoded.objectID)

        let readReceipt = try await database.lastReuseVerification("materialized")
        let placeholderReceipt = try await database.lastReuseVerification("placeholder")
        let evictedReceipt = try await database.lastReuseVerification("evicted")
        XCTAssertNotNil(readReceipt)
        XCTAssertNil(placeholderReceipt)
        XCTAssertNil(evictedReceipt)
    }
}
