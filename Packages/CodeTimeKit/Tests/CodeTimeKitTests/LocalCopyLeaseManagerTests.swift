import XCTest
import Foundation
@testable import CloudMirrorStore

/// CT-216…CT-219: readers/writers pin local iCloud copies until the last user is
/// done; an eviction claim never wins while a read or write is active.
final class LocalCopyLeaseManagerTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/codetime-lease-test")

    func testCT216_ReadersAndPinsPreventEviction() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireRead(url)
        let whileReading = await manager.beginEviction(url)
        XCTAssertFalse(whileReading)
        await manager.releaseRead(url)
        let afterRead = await manager.beginEviction(url)
        XCTAssertTrue(afterRead)
        await manager.endEviction(url)

        await manager.pin(url)
        let whilePinned = await manager.beginEviction(url)
        XCTAssertFalse(whilePinned)
        await manager.unpin(url)
        let afterUnpin = await manager.beginEviction(url)
        XCTAssertTrue(afterUnpin)
        await manager.endEviction(url)
    }

    func testCT217_ConcurrentReadersKeepCopyUntilLastRelease() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireRead(url)
        await manager.acquireRead(url)
        await manager.releaseRead(url)
        let oneReader = await manager.beginEviction(url)
        XCTAssertFalse(oneReader)
        await manager.releaseRead(url)
        let lastReader = await manager.beginEviction(url)
        XCTAssertTrue(lastReader)
        await manager.endEviction(url)
    }

    func testCT218_WriterExcludesReadersAndEviction() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireWrite(url)
        let eviction = await manager.beginEviction(url)
        XCTAssertFalse(eviction)
        let readerDone = expectation(description: "reader waits for writer")
        let task = Task {
            await manager.acquireRead(url)
            await manager.releaseRead(url)
            readerDone.fulfill()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await manager.releaseWrite(url)
        await fulfillment(of: [readerDone], timeout: 2)
        await task.value
    }

    func testCT255_IdleLeaseStateIsRemoved() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireRead(url)
        var count = await manager.trackedStateCount
        XCTAssertEqual(count, 1)
        await manager.releaseRead(url)
        count = await manager.trackedStateCount
        XCTAssertEqual(count, 0)

        await manager.acquireWrite(url)
        count = await manager.trackedStateCount
        XCTAssertEqual(count, 1)
        await manager.releaseWrite(url)
        count = await manager.trackedStateCount
        XCTAssertEqual(count, 0)

        await manager.pin(url)
        count = await manager.trackedStateCount
        XCTAssertEqual(count, 1)
        await manager.unpin(url)
        count = await manager.trackedStateCount
        XCTAssertEqual(count, 0)
    }

    func testCT256_WaitingWriterRunsBeforeNewReaders() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireRead(url)
        actor Events {
            private var values: [String] = []
            func append(_ value: String) { values.append(value) }
            func snapshot() -> [String] { values }
        }
        let events = Events()
        let writer = Task {
            await manager.acquireWrite(url)
            await events.append("writer")
            await manager.releaseWrite(url)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let reader = Task {
            await manager.acquireRead(url)
            await events.append("reader")
            await manager.releaseRead(url)
        }
        await manager.releaseRead(url)
        await writer.value
        await reader.value
        let order = await events.snapshot()
        XCTAssertEqual(order, ["writer", "reader"], "等待中的 Writer 必须先于新 Reader 获得租约")
    }

    func testEvictionBatchExcludesReadsForEveryURLAccessedByFileProvider() async {
        let manager = LocalCopyLeaseManager()
        let first = URL(fileURLWithPath: "/tmp/codetime-lease-first")
        let second = URL(fileURLWithPath: "/tmp/codetime-lease-second")
        await manager.acquireRead(first)

        let eviction = Task {
            await manager.acquireEvictionBatch()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        await manager.releaseRead(first)
        await eviction.value

        actor Events {
            private var values: [String] = []
            func append(_ value: String) { values.append(value) }
            func snapshot() -> [String] { values }
        }
        let events = Events()
        let read = Task {
            await manager.acquireRead(second)
            await events.append("reader")
            await manager.releaseRead(second)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        let whileEvicting = await events.snapshot()
        XCTAssertTrue(whileEvicting.isEmpty, "驱逐批次结束前，其他 URL 的读取也必须等待")

        await manager.endEvictionBatch()
        await read.value
        let completed = await events.snapshot()
        XCTAssertEqual(completed, ["reader"])
    }

    func testEvictionBatchWaiterResumesOnlyAfterLastConcurrentRead() async {
        let manager = LocalCopyLeaseManager()
        let first = URL(fileURLWithPath: "/tmp/codetime-lease-batch-first")
        let second = URL(fileURLWithPath: "/tmp/codetime-lease-batch-second")
        let third = URL(fileURLWithPath: "/tmp/codetime-lease-batch-third")
        await manager.acquireRead(first)
        await manager.acquireRead(second)

        let waiter = Task {
            await manager.acquireEvictionBatch()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        await manager.releaseRead(first)
        let otherRead = Task {
            await manager.acquireRead(third)
            await manager.releaseRead(third)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        await manager.releaseRead(second)
        await waiter.value
        let whileEvicting = await manager.activeReadCountForTesting
        XCTAssertEqual(whileEvicting, 0, "全局驱逐窗口内不得启动新的协调读取")
        await manager.endEvictionBatch()
        await otherRead.value
        let afterEviction = await manager.activeReadCountForTesting
        XCTAssertEqual(afterEviction, 0, "恢复的读取释放后，下一轮驱逐必须可以继续")
    }

    func testQueuedEvictionBatchesAreExclusiveAndMakeProgress() async {
        let manager = LocalCopyLeaseManager()
        await manager.acquireEvictionBatch()
        let started = expectation(description: "second batch acquired")
        let second = Task {
            await manager.acquireEvictionBatch()
            started.fulfill()
            await manager.endEvictionBatch()
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while await manager.queuedEvictionCountForTesting == 0, ContinuousClock.now < deadline {
            await Task.yield()
        }
        // Ending an individual URL claim must not release the batch itself.
        let claimed = await manager.beginEviction(url)
        XCTAssertTrue(claimed)
        await manager.endEviction(url)
        let queued = await manager.queuedEvictionCountForTesting
        XCTAssertEqual(queued, 1)
        await manager.endEvictionBatch()
        await fulfillment(of: [started], timeout: 2)
        await second.value
    }

    func testCT219_CoordinatedReadEvictsOnlyAfterLastReader() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lease-coord-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("value.bin")
        try Data("lease-value".utf8).write(to: file)

        final class Probe: UbiquitousItemProbing, @unchecked Sendable {
            var evicted: [URL] = []
            private let lock = NSLock()
            func isUploaded(_ url: URL) async -> Bool { true }
            func isUbiquitous(_ url: URL) async -> Bool { true }
            func downloadState(_ url: URL) async -> CloudItemState {
                snapshot().contains(url) ? .notDownloaded : .current
            }
            func evict(_ url: URL) async throws {
                lock.lock(); evicted.append(url); lock.unlock()
            }
            func snapshot() -> [URL] { lock.lock(); defer { lock.unlock() }; return evicted }
        }
        let probe = Probe()
        let coordinator = CloudAccessCoordinator(
            access: LocalFileAccess(),
            tracker: NoopUploadTracker(),
            eviction: ICloudEvictionManager(probe: probe),
            leaseManager: LocalCopyLeaseManager()
        )
        let first = try await coordinator.read(file)
        XCTAssertEqual(first, Data("lease-value".utf8))
        await coordinator.flushReadEvictionsForTesting()
        XCTAssertEqual(probe.snapshot().count, 1, "最后一个读取者结束后应释放本地副本")
    }
}
