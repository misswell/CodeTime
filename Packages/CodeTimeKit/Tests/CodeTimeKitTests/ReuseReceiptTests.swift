import XCTest
import Foundation
import os
@testable import BackupEngine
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
    private struct NoRevisionCloud: CloudObjectSink, RemoteReuseRevisionProviding {
        func reuseRevision(_ id: String, isPack: Bool) -> String? { nil }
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
    }

    func testEvictedObjectIsNotVerifiedTwiceWithinTTL() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("index.sqlite").path)
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let queue = UploadQueue(
            base: NoRevisionCloud(),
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

    func testDifferentObjectsAreVerifiedIndependently() async throws {
        let database = try SQLiteStore(path: workspace.appendingPathComponent("index2.sqlite").path)
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let queue = UploadQueue(
            base: NoRevisionCloud(),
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
}
