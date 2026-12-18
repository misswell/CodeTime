import XCTest
import Foundation
@testable import CloudMirrorStore
@testable import SharedModels
@testable import CodeTimeSecurity
@testable import BackupEngine

/// CT-172: every metadata write uses the same confirm → verify → evict path.
final class CloudAccessCoordinatorTests: XCTestCase {
    private var workspace: URL!
    private let masterKey = Data("coordinator-key".utf8)
    private let projectID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    final class RecordingUploadTracker: CloudUploadTracking, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedTimeout: TimeInterval?

        func waitForUpload(_ url: URL, timeout: TimeInterval) async throws {
            lock.lock()
            recordedTimeout = timeout
            lock.unlock()
        }

        func timeout() -> TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return recordedTimeout
        }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-access-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        try super.tearDownWithError()
    }

    final class RecordingProbe: UbiquitousItemProbing, @unchecked Sendable {
        var evicted: [URL] = []
        var uploaded = true
        private let lock = NSLock()

        func isUploaded(_ url: URL) async -> Bool {
            lock.lock(); defer { lock.unlock() }
            return uploaded
        }

        func evict(_ url: URL) async throws {
            lock.lock(); defer { lock.unlock() }
            evicted.append(url)
        }

        func isUbiquitous(_ url: URL) async -> Bool { true }
        func downloadState(_ url: URL) async -> CloudItemState {
            snapshot().contains(url) ? .notDownloaded : .current
        }

        func snapshot() -> [URL] {
            lock.lock(); defer { lock.unlock() }
            return evicted
        }
    }

    func testReadCoordinationRetryIsBoundedAndNeverReplaysAnAccessor() async throws {
        typealias Access = ICloudCoordinatedFileAccess
        let temporary = NSError(domain: "NSFileProviderErrorDomain", code: -5009)
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSUnderlyingErrorKey: temporary])
        var attempts = 0
        var pauses: [Duration] = []
        let value: Int = try await Access.retryReadCoordination(pause: { pauses.append($0) }) {
            attempts += 1
            if attempts < 3 { throw Access.CoordinationFailure(error: wrapped) }
            return 42
        }
        XCTAssertEqual(value, 42)
        XCTAssertEqual(pauses, [.milliseconds(400), .seconds(2)])
        attempts = 0
        do {
            try await Access.retryReadCoordination(pause: { _ in }) {
                attempts += 1
                throw Access.CoordinationFailure(error: temporary)
            } as Void
            XCTFail("An unavailable provider cannot be treated as verified")
        } catch is CloudReadUnavailable {}
        XCTAssertEqual(attempts, 3)
        for error in [temporary, NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)] {
            do {
                try await Access.retryReadCoordination(pause: { _ in XCTFail("Must not retry") }) {
                    if error == temporary { throw error }
                    throw Access.CoordinationFailure(error: error)
                } as Void
                XCTFail("Expected read error")
            } catch let received as NSError {
                XCTAssertEqual(received.domain, error.domain)
                XCTAssertEqual(received.code, error.code)
            }
        }
    }

    func testCT175_HashMismatchPreventsEviction() async throws {
        let probe = RecordingProbe()
        let coordinator = CloudAccessCoordinator(
            access: LocalFileAccess(),
            tracker: NoopUploadTracker(),
            eviction: ICloudEvictionManager(probe: probe)
        )
        let url = workspace.appendingPathComponent("metadata.bin")
        let bytes = Data("confirmed bytes".utf8)
        try bytes.write(to: url)

        do {
            try await coordinator.confirmAndRelease(
                url: url,
                expectedHash: CanonicalHashing.sha256Hex(Data("different".utf8))
            )
            XCTFail("哈希不一致时不得释放本地副本")
        } catch {
            // expected
        }
        XCTAssertTrue(probe.snapshot().isEmpty)

        try await coordinator.confirmAndRelease(
            url: url,
            expectedHash: CanonicalHashing.sha256Hex(bytes)
        )
        XCTAssertEqual(probe.snapshot(), [url])
    }

    func testCT327_DefaultUploadTimeoutCoversInitialICloudQueueBacklog() async throws {
        let tracker = RecordingUploadTracker()
        let coordinator = CloudAccessCoordinator(
            access: LocalFileAccess(),
            tracker: tracker,
            eviction: nil
        )

        try await coordinator.waitForUpload(workspace.appendingPathComponent("queued.bin"))

        XCTAssertEqual(tracker.timeout(), CloudAccessCoordinator.defaultUploadTimeout)
        XCTAssertGreaterThan(tracker.timeout() ?? 0, 120)
        XCTAssertEqual(CloudObjectStoreV3.defaultUploadTimeout, 900)
    }

    func testUploadObservationCollectsSizeInSingleProviderQuery() async throws {
        let url = workspace.appendingPathComponent("observed.bin")
        let bytes = Data(repeating: 0x5A, count: 12_345)
        try bytes.write(to: url)
        let coordinator = CloudAccessCoordinator(
            access: LocalFileAccess(),
            tracker: NoopUploadTracker(),
            eviction: nil
        )

        let observation = await coordinator.uploadObservation(url)
        XCTAssertEqual(observation.disposition, .localDurable)
        XCTAssertEqual(observation.storedSize, Int64(bytes.count))

        let missing = await coordinator.uploadObservation(
            workspace.appendingPathComponent("missing.bin")
        )
        XCTAssertEqual(missing.disposition, .missing)
        XCTAssertNil(missing.storedSize)
    }

    func testStartupKeepsFormatAndDeviceRegistryAvailableLocally() async throws {
        let probe = RecordingProbe()
        let store = CloudObjectStoreV3(
            root: workspace.appendingPathComponent("v3", isDirectory: true),
            deviceID: "device-A",
            masterKey: masterKey,
            eviction: ICloudEvictionManager(probe: probe)
        )
        _ = try await store.prepare(deviceName: "Mac A")
        _ = try await store.prepare(deviceName: "Mac A")
        _ = try await store.readFormat()
        let records = try await store.deviceRecordsStrict()
        XCTAssertEqual(records.map(\.deviceID), ["device-A"])
        XCTAssertFalse(probe.snapshot().contains(store.layout.formatFile))
        XCTAssertFalse(probe.snapshot().contains(store.layout.deviceRecordURL))
    }

    func testFormatReadUsesMaterializedBytesWithoutWaitingForDownloadConfirmation() async throws {
        final class AlreadyDownloadedAccess: CloudFileAccess, @unchecked Sendable {
            let local = LocalFileAccess()
            private(set) var unconditionalDownloads = 0

            func read(_ url: URL) async throws -> Data {
                try await UbiquitousFiles.ensureDownloadedIfNeeded(url, timeout: 300)
                return try await local.read(url)
            }

            func download(_ url: URL, timeout: TimeInterval) async throws {
                unconditionalDownloads += 1
                throw CloudStoreError.notDownloaded("test must not wait for provider download state")
            }

            func writeAtomically(_ data: Data, to url: URL) async throws {
                try await local.writeAtomically(data, to: url)
            }

            func move(_ source: URL, to destination: URL) async throws {
                try await local.move(source, to: destination)
            }

            func copy(_ source: URL, to destination: URL) async throws {
                try await local.copy(source, to: destination)
            }

            func remove(_ url: URL) async throws { try await local.remove(url) }
            func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
                try await local.list(url, keys: keys)
            }
            func ensureDirectory(_ url: URL) async throws { try await local.ensureDirectory(url) }
            func hash(_ url: URL) async throws -> String { try await local.hash(url) }
        }

        let root = workspace.appendingPathComponent("v3", isDirectory: true)
        let access = AlreadyDownloadedAccess()
        let store = CloudObjectStoreV3(
            root: root,
            deviceID: "device-A",
            masterKey: masterKey,
            access: access
        )
        let format = try await store.prepare(deviceName: "Mac A")
        let prepared = try await store.prepare(deviceName: "Mac A")
        let read = try await store.readFormat()

        XCTAssertEqual(prepared, format)
        XCTAssertEqual(read, format)
        XCTAssertEqual(access.unconditionalDownloads, 0)
    }

    func testCT176_NodesManifestsAndCommitsAllEvictAfterConfirmation() async throws {
        let probe = RecordingProbe()
        let eviction = ICloudEvictionManager(probe: probe)
        let store = CloudObjectStoreV3(
            root: workspace.appendingPathComponent("v3", isDirectory: true),
            deviceID: "device-A",
            masterKey: masterKey,
            eviction: eviction
        )
        try await store.prepare(deviceName: "Mac A")

        let tree = MerkleTreeBuilder().build(files: [])
        _ = try await store.putNode(tree.root)

        let snapshotID = "snap-evict"
        let manifest = Data("sealed-manifest".utf8)
        let manifestHash = try await store.putManifest(
            manifest, projectID: projectID, snapshotID: snapshotID
        )
        let commit = SnapshotCommit(
            snapshotID: snapshotID,
            projectID: projectID,
            deviceID: "device-A",
            parentSnapshotID: nil,
            committedAt: Date(),
            manifestPayloadHash: manifestHash,
            nodeCount: 1,
            fileCount: 0,
            totalBytes: 0,
            formatVersion: CloudFormatV3.version
        )
        try await store.putCommit(commit)

        let evictedPaths = Set(probe.snapshot().map(\.path))
        XCTAssertTrue(
            evictedPaths.contains(store.layout.nodeURL(tree.root.nodeID).path),
            "节点上传确认后必须释放本地副本"
        )
        XCTAssertTrue(
            evictedPaths.contains(
                store.layout.manifestURL(projectID: projectID, snapshotID: snapshotID).path
            ),
            "Manifest 上传确认后必须释放本地副本"
        )
        XCTAssertTrue(
            evictedPaths.contains(
                store.layout.commitURL(projectID: projectID, snapshotID: snapshotID).path
            ),
            "Commit 上传确认后必须释放本地副本"
        )
    }

    func testReadEvictionIsCoalescedOffTheReadPath() async throws {
        let probe = RecordingProbe()
        let coordinator = CloudAccessCoordinator(
            access: LocalFileAccess(),
            tracker: NoopUploadTracker(),
            eviction: ICloudEvictionManager(probe: probe)
        )
        let first = workspace.appendingPathComponent("first.bin")
        let second = workspace.appendingPathComponent("second.bin")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)

        _ = try await coordinator.read(first)
        _ = try await coordinator.read(second)
        XCTAssertTrue(probe.snapshot().isEmpty, "读取返回时不应等待 FileProvider 驱逐")

        await coordinator.flushReadEvictionsForTesting()
        XCTAssertEqual(Set(probe.snapshot()), Set([first, second]))
    }

    func testScheduledReadEvictionWaitsUntilEveryFileProviderReadHasFinished() async throws {
        actor ReadGate {
            private var started = false
            private var released = false
            private var startWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func waitForRelease() async {
                started = true
                let waiters = startWaiters
                startWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
                guard !released else { return }
                await withCheckedContinuation { releaseWaiters.append($0) }
            }

            func waitUntilStarted() async {
                guard !started else { return }
                await withCheckedContinuation { startWaiters.append($0) }
            }

            func release() {
                released = true
                let waiters = releaseWaiters
                releaseWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }

        final class BlockingAccess: CloudFileAccess, @unchecked Sendable {
            let local = LocalFileAccess()
            let blockedURL: URL
            let gate = ReadGate()

            init(blockedURL: URL) {
                self.blockedURL = blockedURL
            }

            func read(_ url: URL) async throws -> Data {
                if url == blockedURL {
                    await gate.waitForRelease()
                }
                return try await local.read(url)
            }

            func download(_ url: URL, timeout: TimeInterval) async throws {
                try await local.download(url, timeout: timeout)
            }
            func writeAtomically(_ data: Data, to url: URL) async throws {
                try await local.writeAtomically(data, to: url)
            }
            func move(_ source: URL, to destination: URL) async throws {
                try await local.move(source, to: destination)
            }
            func copy(_ source: URL, to destination: URL) async throws {
                try await local.copy(source, to: destination)
            }
            func remove(_ url: URL) async throws { try await local.remove(url) }
            func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
                try await local.list(url, keys: keys)
            }
            func ensureDirectory(_ url: URL) async throws {
                try await local.ensureDirectory(url)
            }
            func hash(_ url: URL) async throws -> String { try await local.hash(url) }
        }

        let probe = RecordingProbe()
        let first = workspace.appendingPathComponent("first.bin")
        let stillReading = workspace.appendingPathComponent("still-reading.bin")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: stillReading)
        let access = BlockingAccess(blockedURL: stillReading)
        let coordinator = CloudAccessCoordinator(
            access: access,
            tracker: NoopUploadTracker(),
            eviction: ICloudEvictionManager(probe: probe)
        )

        _ = try await coordinator.read(first)
        let read = Task {
            try await coordinator.read(stillReading)
        }
        await access.gate.waitUntilStarted()
        // The scheduler's production timer is one second. Let it fire while the
        // second coordinated read still holds a FileProvider read lease.
        try await Task.sleep(for: .seconds(1.25))
        XCTAssertTrue(
            probe.snapshot().isEmpty,
            "定时驱逐不得绕过全局批次锁并与其他对象的读取并发"
        )

        await access.gate.release()
        _ = try await read.value
        for _ in 0..<20 {
            if Set(probe.snapshot()) == Set([first, stillReading]) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(Set(probe.snapshot()), Set([first, stillReading]))
    }
}
