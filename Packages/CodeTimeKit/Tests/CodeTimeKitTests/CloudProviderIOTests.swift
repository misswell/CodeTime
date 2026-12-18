import XCTest
import Foundation
import Darwin
@testable import CloudMirrorStore

final class CloudProviderIOTests: XCTestCase {
    func testBlockedProviderWorkStaysOffCooperativePoolAndTimesOut() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blockerCount = CloudProviderIO.metadataConcurrency

        let blockers = Task {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for value in 0..<blockerCount {
                    group.addTask {
                        try await CloudProviderIO.run(
                            lane: .providerMetadata,
                            timeout: 5
                        ) {
                            started.signal()
                            release.wait()
                            return value
                        }
                    }
                }
                var values: [Int] = []
                for try await value in group {
                    values.append(value)
                }
                return values.sorted()
            }
        }

        for _ in 0..<blockerCount {
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        }

        let clock = ContinuousClock()
        let cooperativeStart = clock.now
        let cooperativeCompleted = try await Task {
            try await Task.sleep(for: .milliseconds(40))
            return true
        }.value
        XCTAssertTrue(cooperativeCompleted)
        XCTAssertLessThan(
            cooperativeStart.duration(to: clock.now),
            .seconds(1),
            "Provider 阻塞不得占满 Swift 协作线程池"
        )

        let timeoutStart = clock.now
        do {
            _ = try await CloudProviderIO.run(
                lane: .providerMetadata,
                timeout: 0.15
            ) {
                release.wait()
                return 99
            }
            XCTFail("Provider 查询必须在超时后返回")
        } catch let error as CloudProviderIOError {
            XCTAssertEqual(error, .timedOut(seconds: 0.15))
        }
        XCTAssertLessThan(timeoutStart.duration(to: clock.now), .seconds(1))

        for _ in 0..<(blockerCount * 2) {
            release.signal()
        }
        let completed = try await blockers.value
        XCTAssertEqual(completed, Array(0..<blockerCount))
    }

    func testCancellationCompletesWhileProviderWorkIsStillBlocked() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let task = Task {
            try await CloudProviderIO.run(
                lane: .fileCoordination,
                timeout: 10
            ) {
                started.signal()
                release.wait()
                return 1
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        let clock = ContinuousClock()
        let cancelStart = clock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后的 Provider 查询不得报告成功")
        } catch is CancellationError {
            // expected
        }
        XCTAssertLessThan(cancelStart.duration(to: clock.now), .seconds(1))
        release.signal()
    }

    func testStalledSystemMetadataDoesNotBlockLocalFilesystemLane() async throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stalled = Task {
            try await CloudProviderIO.run(
                lane: .systemMetadata,
                timeout: 5
            ) {
                started.signal()
                release.wait()
                return 1
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        let localValue = try await CloudProviderIO.run(
            lane: .localFilesystem,
            timeout: 1
        ) {
            42
        }
        XCTAssertEqual(localValue, 42)

        let clock = ContinuousClock()
        let queuedStart = clock.now
        do {
            _ = try await CloudProviderIO.run(
                lane: .systemMetadata,
                timeout: 0.1
            ) {
                2
            }
            XCTFail("单并发系统元数据队列忙时，后续查询必须超时而不是并发堆积")
        } catch let error as CloudProviderIOError {
            XCTAssertEqual(error, .timedOut(seconds: 0.1))
        }
        XCTAssertLessThan(queuedStart.duration(to: clock.now), .seconds(1))

        release.signal()
        let stalledValue = try await stalled.value
        XCTAssertEqual(stalledValue, 1)
    }

    func testLocalFilesystemTimeoutSignalsCancellationToLongWalk() async throws {
        let stopped = DispatchSemaphore(value: 0)
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await CloudProviderIO.runCancellable(
                lane: .localFilesystem,
                timeout: 0.12
            ) { token in
                while !token.isCancelled {
                    usleep(2_000)
                }
                stopped.signal()
                return 1
            }
            XCTFail("本地扫描必须在超时后返回")
        } catch let error as CloudProviderIOError {
            XCTAssertEqual(error, .timedOut(seconds: 0.12))
        }
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
        XCTAssertEqual(
            stopped.wait(timeout: .now() + 2),
            .success,
            "超时后扫描任务必须收到取消信号并退出，不能长期占用 IO 队列"
        )
    }

    func testBlockedEvictionDoesNotBlockMetadataOrStackMoreProviderRequests() async throws {
        CloudProviderIO.resetEvictionGateForTesting()
        defer { CloudProviderIO.resetEvictionGateForTesting() }

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        let blocked = Task {
            try await CloudProviderIO.runEvictionIfAvailable(timeout: 0.2) {
                started.signal()
                release.wait()
                exited.signal()
                return 7
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)

        let metadata = try await CloudProviderIO.run(
            lane: .providerMetadata,
            timeout: 1
        ) {
            42
        }
        XCTAssertEqual(metadata, 42, "驱逐阻塞时元数据查询仍必须可用")

        let secondStart = ContinuousClock().now
        let second = try await CloudProviderIO.runEvictionIfAvailable(timeout: 1) {
            99
        }
        XCTAssertNil(second, "已有驱逐卡住时不得再堆积新的 FileProvider 请求")
        XCTAssertLessThan(
            secondStart.duration(to: ContinuousClock().now),
            .seconds(1)
        )

        do {
            _ = try await blocked.value
            XCTFail("底层驱逐超时后必须返回错误")
        } catch let error as CloudProviderIOError {
            XCTAssertEqual(error, .timedOut(seconds: 0.2))
        }

        release.signal()
        XCTAssertEqual(
            exited.wait(timeout: .now() + 2),
            .success,
            "测试结束时必须释放被模拟阻塞的底层调用"
        )
    }
}
