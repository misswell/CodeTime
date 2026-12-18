import Foundation
import SharedModels
import CodeTimeSecurity

/// The single path for reading/writing iCloud-backed files.
///
/// Every write follows the same lifecycle: write atomically → wait until the
/// provider confirms the upload → optionally re-read and hash the bytes → release
/// the local copy only when it is safe. Nodes, manifests, commits, objects and
/// packs all use this type; a provider state is never inferred from "the file
/// exists in the container".
public struct CloudAccessCoordinator: Sendable {
    /// Initial iCloud backups can queue for much longer than two minutes even
    /// when the provider is healthy. This remains a bounded confirmation wait:
    /// callers must never infer success from the timeout.
    public static let defaultUploadTimeout: TimeInterval = 900
    public static let defaultMetadataTimeout: TimeInterval = 10

    public enum UploadDisposition: Sendable, Equatable {
        case missing
        /// A plain local mirror file has no iCloud upload step; once written it is
        /// the durable backing store.
        case localDurable
        case uploaded
        case uploading
        case failed(String)
        case metadataUnavailable(String)
    }

    struct UploadDispositionObservation: Sendable {
        var disposition: UploadDisposition
        var storedSize: Int64?
    }

    public let access: CloudFileAccess
    public let leaseManager: LocalCopyLeaseManager
    private let tracker: CloudUploadTracking
    private let eviction: ICloudEvictionManager?
    private let uploadTimeout: TimeInterval
    private let metadataTimeout: TimeInterval
    private let observer: (@Sendable (EvictionOutcome) -> Void)?
    private let readEvictionScheduler: ReadLocalCopyEvictionScheduler?
    /// True for real iCloud containers: a brand-new file can briefly lack
    /// ubiquitous metadata before the provider adopts it. In that window it is
    /// still uploading, not a durable local mirror.
    private let expectsUbiquitous: Bool
    /// Test seam for exercising provider upload-state transitions without a real
    /// iCloud account. Production leaves this nil.
    private let uploadDispositionOverride: (@Sendable (URL) async -> UploadDisposition)?

    public init(
        access: CloudFileAccess,
        tracker: CloudUploadTracking,
        eviction: ICloudEvictionManager?,
        uploadTimeout: TimeInterval = Self.defaultUploadTimeout,
        metadataTimeout: TimeInterval = Self.defaultMetadataTimeout,
        evictionObserver: (@Sendable (EvictionOutcome) -> Void)? = nil,
        leaseManager: LocalCopyLeaseManager = LocalCopyLeaseManager(),
        expectsUbiquitous: Bool = false,
        uploadDispositionOverride: (@Sendable (URL) async -> UploadDisposition)? = nil
    ) {
        self.access = access
        self.leaseManager = leaseManager
        self.tracker = tracker
        self.eviction = eviction
        self.uploadTimeout = uploadTimeout
        self.metadataTimeout = metadataTimeout
        self.observer = evictionObserver
        if let eviction {
            self.readEvictionScheduler = ReadLocalCopyEvictionScheduler(
                leaseManager: leaseManager,
                eviction: eviction,
                observer: evictionObserver
            )
        } else {
            self.readEvictionScheduler = nil
        }
        self.expectsUbiquitous = expectsUbiquitous
        self.uploadDispositionOverride = uploadDispositionOverride
    }

    // MARK: - Coordinated file operations

    public func read(_ url: URL, releaseLocalCopy: Bool = true) async throws -> Data {
        try await withReadLease(url, releaseLocalCopy: releaseLocalCopy) {
            try await access.read(url)
        }
    }

    func withReadLease<T: Sendable>(
        _ url: URL,
        releaseLocalCopy: Bool = true,
        read: () async throws -> T
    ) async throws -> T {
        await leaseManager.acquireRead(url)
        do {
            let result = try await read()
            await leaseManager.releaseRead(url)
            if releaseLocalCopy { await readEvictionScheduler?.enqueue(url) }
            return result
        } catch {
            await leaseManager.releaseRead(url)
            throw error
        }
    }

    /// Reads under a local-copy lease and evicts only when this was the last
    /// reader. A different process is handled by the eviction manager's provider
    /// checks; an in-process restore cannot lose its file mid-read.
    public func readLeased(_ url: URL, releaseLocalCopy: Bool = true) async throws -> Data {
        try await read(url, releaseLocalCopy: releaseLocalCopy)
    }

    public func evictIfSafe(_ url: URL) async {
        guard let eviction else { return }
        guard await leaseManager.beginEviction(url) else { return }
        let outcome = await eviction.evictLocalCopies(of: [url])
        observer?(outcome)
        await leaseManager.endEviction(url)
        await readEvictionScheduler?.retryProviderFailures(outcome)
    }

    /// Test seam: perform queued post-read eviction immediately instead of
    /// waiting for the production batching interval.
    func flushReadEvictionsForTesting() async {
        await readEvictionScheduler?.flushNow()
    }

    public func writeAtomically(_ data: Data, to url: URL) async throws {
        try await access.writeAtomically(data, to: url)
    }

    public func move(_ source: URL, to destination: URL) async throws {
        try await access.move(source, to: destination)
    }

    public func copy(_ source: URL, to destination: URL) async throws {
        try await access.copy(source, to: destination)
    }

    public func remove(_ url: URL) async throws {
        try await access.remove(url)
    }

    public func list(_ directory: URL, keys: [URLResourceKey]) async throws -> [URL] {
        try await access.list(directory, keys: keys)
    }

    public func ensureDirectory(_ directory: URL) async throws {
        try await access.ensureDirectory(directory)
    }

    public func download(_ url: URL, timeout: TimeInterval = 300) async throws {
        try await access.download(url, timeout: timeout)
    }

    // MARK: - Upload confirmation

    /// Waits for provider upload confirmation without evicting.
    public func waitForUpload(_ url: URL) async throws {
        try await tracker.waitForUpload(url, timeout: uploadTimeout)
    }

    /// Confirms that the provider accepted the bytes and, when configured,
    /// releases the local copy.
    ///
    /// - Parameter expectedHash: SHA-256 of the exact bytes that must be visible
    ///   at `url` after confirmation. Metadata files (nodes, manifests, commits)
    ///   are always checked; a nil value is used only for large encrypted data
    ///   whose content is independently verified by `RemoteIntegrityVerifier`
    ///   before a restore reads it.
    /// - Parameter releaseLocalCopy: pass false for tiny metadata files (nodes).
    ///   Eviction runs several FileProvider metadata queries and an eviction
    ///   request per file, which costs far more than the few kilobytes it saves;
    ///   on a project with thousands of directory nodes that overhead dominated
    ///   the whole publish.
    public func confirmAndRelease(
        url: URL,
        expectedHash: String? = nil,
        releaseLocalCopy: Bool = true
    ) async throws {
        await leaseManager.acquireWrite(url)
        do {
            try await tracker.waitForUpload(url, timeout: uploadTimeout)
            if let expectedHash {
                let actual = try await access.hash(url)
                guard actual == expectedHash else {
                    throw CloudStoreError.uploadIncomplete(
                        "\(url.lastPathComponent)：上传后的内容哈希不一致"
                    )
                }
            }
            if releaseLocalCopy, access is ICloudCoordinatedFileAccess, let readEvictionScheduler {
                // Finish the write before queuing cleanup. FileProvider can keep a
                // just-confirmed upload busy for seconds, and a batch needs all
                // writers to drain before it can safely claim a local copy.
                await leaseManager.releaseWrite(url)
                await readEvictionScheduler.enqueueConfirmedUpload(url)
                return
            }
            if releaseLocalCopy, let eviction {
                let outcome = await eviction.evictLocalCopies(of: [url])
                observer?(outcome)
                await readEvictionScheduler?.retryProviderFailures(outcome)
            }
            await leaseManager.releaseWrite(url)
        } catch {
            await leaseManager.releaseWrite(url)
            throw error
        }
    }

    /// Inspects the provider's upload state without downloading the object. This
    /// is the only cheap way to distinguish "file exists locally" from "iCloud
    /// accepted the bytes".
    public func uploadDisposition(_ url: URL) async -> UploadDisposition {
        await uploadObservation(url).disposition
    }

    func uploadObservation(_ url: URL) async -> UploadDispositionObservation {
        if let uploadDispositionOverride {
            return UploadDispositionObservation(
                disposition: await uploadDispositionOverride(url),
                storedSize: nil
            )
        }
        do {
            return try await CloudProviderIO.run(
                lane: .providerMetadata,
                timeout: metadataTimeout
            ) {
                Self.readUploadObservation(url, expectsUbiquitous: expectsUbiquitous)
            }
        } catch let error as CloudProviderIOError {
            return UploadDispositionObservation(
                disposition: .metadataUnavailable(error.localizedDescription),
                storedSize: nil
            )
        } catch is CancellationError {
            return UploadDispositionObservation(
                disposition: .metadataUnavailable("iCloud 元数据查询已取消"),
                storedSize: nil
            )
        } catch {
            return UploadDispositionObservation(
                disposition: .metadataUnavailable(error.localizedDescription),
                storedSize: nil
            )
        }
    }

    private static func readUploadObservation(
        _ url: URL,
        expectsUbiquitous: Bool
    ) -> UploadDispositionObservation {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemUploadingErrorKey,
            .fileSizeKey,
        ]
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: keys)
        } catch {
            let failure = error as NSError
            if isMissingFileError(failure) {
                return UploadDispositionObservation(disposition: .missing, storedSize: nil)
            }
            if !FileManager.default.fileExists(atPath: url.path) {
                return UploadDispositionObservation(disposition: .missing, storedSize: nil)
            }
            return UploadDispositionObservation(
                disposition: .metadataUnavailable(error.localizedDescription),
                storedSize: nil
            )
        }
        let storedSize = values.fileSize.map(Int64.init)
        if values.isUbiquitousItem != true {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return UploadDispositionObservation(disposition: .missing, storedSize: nil)
            }
            // In an iCloud-backed namespace a non-ubiquitous regular file is in
            // the adoption window; do not report it as a durable local file.
            return UploadDispositionObservation(
                disposition: expectsUbiquitous ? .uploading : .localDurable,
                storedSize: storedSize
            )
        }
        if let error = values.ubiquitousItemUploadingError {
            return UploadDispositionObservation(
                disposition: .failed(providerErrorDetail(error)),
                storedSize: storedSize
            )
        }
        if values.ubiquitousItemIsUploaded == true {
            return UploadDispositionObservation(
                disposition: .uploaded,
                storedSize: storedSize
            )
        }
        return UploadDispositionObservation(
            disposition: .uploading,
            storedSize: storedSize
        )
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
            || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
    }

    /// File existence is only a hint; callers that need correctness use
    /// `readIfPresent` / strict enumeration instead.
    public func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func hash(_ url: URL) async throws -> String {
        try await access.hash(url)
    }
}

/// Post-read eviction is housekeeping, not part of the read result. FileProvider
/// can block an eviction request for many seconds, so doing it inline made a
/// complete v3 verification wait once per object. Coalescing nearby reads also
/// avoids creating one detached task for every immutable chunk.
actor ReadLocalCopyEvictionScheduler {
    private let leaseManager: LocalCopyLeaseManager
    private let eviction: ICloudEvictionManager
    private let observer: (@Sendable (EvictionOutcome) -> Void)?
    private let batchDelay: Duration

    private var deferred: Set<URL> = []
    private var awaitingRetried: Set<URL> = []
    private var retryScheduled = false
    private var confirmed: Set<URL> = []
    private var confirmedScheduled = false
    private var pending: Set<URL> = []
    private var scheduledGeneration: UInt64?
    private var generation: UInt64 = 0

    init(
        leaseManager: LocalCopyLeaseManager,
        eviction: ICloudEvictionManager,
        observer: (@Sendable (EvictionOutcome) -> Void)?,
        batchDelay: Duration = .seconds(1)
    ) {
        self.leaseManager = leaseManager
        self.eviction = eviction
        self.observer = observer
        self.batchDelay = batchDelay
    }

    func enqueueConfirmedUpload(_ url: URL) {
        let fresh = URL(fileURLWithPath: url.path)
        pending.remove(fresh)
        deferred.remove(fresh)
        awaitingRetried.remove(fresh)
        confirmed.insert(fresh)
        guard !confirmedScheduled else { return }
        confirmedScheduled = true
        Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(15))
            await self.flushConfirmed()
        }
    }

    func flushConfirmed() async {
        let candidates = confirmed
        confirmed.removeAll(keepingCapacity: true)
        confirmedScheduled = false
        await release(candidates, mayRetry: true)
    }

    /// Coalesce one delayed pass, without holding any lease while waiting.
    func retryProviderFailures(_ outcome: EvictionOutcome) {
        for (url, code) in zip(outcome.failed, outcome.failureCodes) {
            guard deferred.count < 64 else { break }
            if code == "NSCocoaErrorDomain/512"
                || code == "NSCocoaErrorDomain/255"
                || code == "CloudProviderIOErrorDomain/512" {
                deferred.insert(URL(fileURLWithPath: url.path))
            }
        }
        for url in outcome.awaitingRelease {
            guard deferred.count < 64 else { break }
            let fresh = URL(fileURLWithPath: url.path)
            if awaitingRetried.insert(fresh).inserted {
                deferred.insert(fresh)
            }
        }
        guard !deferred.isEmpty, !retryScheduled else { return }
        retryScheduled = true
        Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(30))
            await self.flushDeferred()
        }
    }

    func flushDeferred() async {
        retryScheduled = false
        let candidates = deferred
        deferred.removeAll(keepingCapacity: true)
        await release(candidates, mayRetry: false)
    }

    func enqueue(_ url: URL) {
        let fresh = URL(fileURLWithPath: url.path)
        guard !confirmed.contains(fresh) else { return }
        deferred.remove(fresh)
        pending.insert(fresh)
        scheduleIfNeeded()
    }

    func flushNow() async {
        generation &+= 1
        scheduledGeneration = generation
        await flush()
        await flushConfirmed()
    }

    private func scheduleIfNeeded() {
        guard scheduledGeneration == nil, !pending.isEmpty else { return }
        generation &+= 1
        let scheduled = generation
        scheduledGeneration = scheduled
        Task {
            try? await Task.sleep(for: batchDelay)
            await self.flush(generation: scheduled)
        }
    }

    private func flush(generation scheduled: UInt64? = nil) async {
        if let scheduled, scheduledGeneration != scheduled { return }
        scheduledGeneration = nil

        guard !pending.isEmpty else { return }
        let candidates = pending
        pending.removeAll(keepingCapacity: true)
        await release(candidates, mayRetry: true)
        scheduleIfNeeded()
    }

    private func release(_ candidates: Set<URL>, mayRetry: Bool) async {
        // Give queued readers a turn between small batches, even during a
        // full verification. Never sleep for a provider retry under this lock.
        var remaining = candidates
        while !remaining.isEmpty {
            await leaseManager.acquireEvictionBatch()
            var claimed: [URL] = []
            for _ in 0..<8 {
                guard let url = remaining.popFirst() else { break }
                if await leaseManager.beginEviction(url) { claimed.append(url) }
            }
            let outcome = await eviction.evictLocalCopies(of: claimed, retryImmediately: false)
            for url in claimed { await leaseManager.endEviction(url) }
            await leaseManager.endEvictionBatch()
            guard !claimed.isEmpty else { continue }
            observer?(outcome)
            if mayRetry { retryProviderFailures(outcome) }
        }
    }
}
