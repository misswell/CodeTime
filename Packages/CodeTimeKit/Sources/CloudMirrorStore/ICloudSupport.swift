import Foundation
import Darwin
import SharedModels
import CodeTimeSecurity

// MARK: - Upload tracking (§3.4)

public struct NoopUploadTracker: CloudUploadTracking {
    public init() {}
    public func waitForUpload(_ url: URL, timeout: TimeInterval) async throws {}
}

enum UbiquitousUploadObservation: @unchecked Sendable {
    case missing
    case notICloudItem
    case ubiquitous(isUploaded: Bool, uploadingError: NSError?)
}

private enum CloudMetadataIO {
    static func run<Value: Sendable>(
        timeout: TimeInterval = CloudProviderIO.defaultMetadataTimeout,
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        do {
            return try await CloudProviderIO.run(
                lane: .providerMetadata,
                timeout: timeout,
                work
            )
        } catch let error as CloudProviderIOError {
            throw CloudReadUnavailable(error.localizedDescription)
        }
    }
}

/// Strict iCloud upload tracker.
///
/// Every uncertainty is an error: missing metadata, a non-ubiquitous file, a
/// container mismatch or a timeout can never be interpreted as "uploaded".
public struct UbiquitousUploadTracker: CloudUploadTracking {
    private let containerURL: URL?
    private let diagnostics: ICloudUploadDiagnostics?

    public init(containerURL: URL? = nil, diagnostics: ICloudUploadDiagnostics? = nil) {
        self.containerURL = containerURL?.standardizedFileURL
        self.diagnostics = diagnostics
    }

    public func waitForUpload(_ url: URL, timeout: TimeInterval) async throws {
        let metadataQuery = await UbiquitousMetadataQueryFallback()
        do {
            // A fresh URL per poll: resource values on the same instance can be
            // served from cache, which kept reporting an uploading error for a
            // pack that had already reached `uploaded`.
            let path = url.path
            try await waitForUpload(url, timeout: timeout) {
                try observation(of: URL(fileURLWithPath: path), stage: "provider-poll")
            } metadataObserving: {
                await metadataQuery.observation(of: $0, diagnostics: diagnostics)
            }
            await metadataQuery.stop()
        } catch {
            await metadataQuery.stop()
            throw error
        }
    }

    func waitForUpload(
        _ url: URL,
        timeout: TimeInterval,
        observing: @escaping @Sendable () throws -> UbiquitousUploadObservation,
        metadataObserving: (@Sendable (URL) async -> UbiquitousUploadObservation?)? = nil
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        var firstUploadedAt: Date?
        var lastUploadingError: NSError?
        var lastProbeError: CloudReadUnavailable?
        while Date() < deadline {
            try Task.checkCancellation()
            let observation: UbiquitousUploadObservation
            do {
                let remaining = max(0.05, deadline.timeIntervalSinceNow)
                observation = try await CloudMetadataIO.run(
                    timeout: min(CloudProviderIO.defaultMetadataTimeout, remaining)
                ) {
                    try observing()
                }
            } catch let error as CloudReadUnavailable {
                lastProbeError = error
                if Date() >= deadline { break }
                try await Task.sleep(nanoseconds: 300_000_000)
                continue
            }
            switch observation {
            case .missing:
                throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：文件不存在，无法确认上传")
            case .notICloudItem:
                throw CloudStoreError.notICloudItem(url.lastPathComponent)
            case let .ubiquitous(isUploaded, uploadingError):
                if let containerURL, !Self.isInsideContainer(url, container: containerURL) {
                    throw CloudStoreError.cloudContainerMismatch(url.path)
                }
                lastUploadingError = uploadingError
                if uploadingError != nil {
                    // cloudd may report 4355 immediately after a coordinated write
                    // while the item is still entering its upload queue. Keep polling
                    // until the deadline and never publish on an unconfirmed result.
                    //
                    // The second opinion is required whenever the provider reports an
                    // error, including when it also says "not uploaded": that flag is
                    // part of what goes stale. `CloudMirrorRegressionTests.testCT322`
                    // pins this down, and a gating on `isUploaded` broke it.
                    //
                    if let crossCheck = await metadataObserving?(url),
                       case let .ubiquitous(crossCheckedUploaded, crossCheckError) = crossCheck,
                       crossCheckedUploaded,
                       crossCheckError == nil {
                        if let first = firstUploadedAt,
                           Date().timeIntervalSince(first) >= 0.2 {
                            return
                        }
                        firstUploadedAt = firstUploadedAt ?? Date()
                    } else {
                        firstUploadedAt = nil
                    }
                } else if isUploaded {
                    if let first = firstUploadedAt, Date().timeIntervalSince(first) >= 0.2 {
                        return
                    }
                    firstUploadedAt = firstUploadedAt ?? Date()
                } else {
                    firstUploadedAt = nil
                }
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        if let lastUploadingError {
            if Self.isTemporarilyUnavailableProviderError(lastUploadingError) {
                throw CloudStoreError.uploadIncomplete(
                    "iCloud 正在排队处理上传，尚未得到 Provider 确认。"
                    + "本地加密备份已安全保留，请稍后重试。"
                    + "（\(providerErrorDetail(lastUploadingError))）"
                )
            }
            throw CloudStoreError.uploadIncomplete(
                "\(url.lastPathComponent)：\(providerErrorDetail(lastUploadingError))"
            )
        }
        if let lastProbeError {
            throw CloudStoreError.metadataUnavailable(lastProbeError.localizedDescription)
        }
        throw CloudStoreError.uploadNotConfirmed(url.lastPathComponent)
    }

    private static func isTemporarilyUnavailableProviderError(_ error: NSError) -> Bool {
        error.domain == NSCocoaErrorDomain && error.code == 4355
    }

    private func observation(of url: URL, stage: String) throws -> UbiquitousUploadObservation {
        let values = try Self.values(of: url, diagnostics: diagnostics)
        if let diagnostics {
            diagnostics.record(stage, fields: [
                "insideExpectedContainer": containerURL.map { Self.isInsideContainer(url, container: $0) } ?? false,
                "isUbiquitousItem": values.isUbiquitousItem.map { $0 as Any } ?? NSNull(),
                "isUploaded": values.ubiquitousItemIsUploaded.map { $0 as Any } ?? NSNull(),
                "isUploading": values.ubiquitousItemIsUploading.map { $0 as Any } ?? NSNull(),
            ], error: values.ubiquitousItemUploadingError)
        }
        guard values.isUbiquitousItem == true else {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .missing
            }
            return .notICloudItem
        }
        return .ubiquitous(
            isUploaded: values.ubiquitousItemIsUploaded == true,
            uploadingError: values.ubiquitousItemUploadingError
        )
    }

    private static func isInsideContainer(_ url: URL, container: URL) -> Bool {
        let path = url.standardizedFileURL.pathComponents
        let root = container.standardizedFileURL.pathComponents
        return path.count >= root.count && Array(path.prefix(root.count)) == root
    }

    /// Metadata errors are surfaced, never swallowed.
    static func values(of url: URL, diagnostics: ICloudUploadDiagnostics? = nil) throws -> URLResourceValues {
        do {
            return try url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey,
                .ubiquitousItemUploadingErrorKey,
                .ubiquitousItemContainerDisplayNameKey,
            ])
        } catch {
            diagnostics?.record("provider-metadata-read", error: error)
            throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }
}

enum UbiquitousMetadataQueryConfiguration {
    static func predicate(for url: URL) -> NSPredicate {
        NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, url.lastPathComponent)
    }
}

/// A strict, lazy NSMetadataQuery fallback for the stale URLResourceValues
/// snapshot that can follow a coordinated ubiquitous write. It is only created
/// and queried after the primary provider read reports an upload error.
@MainActor
private final class UbiquitousMetadataQueryFallback {
    private var query: NSMetadataQuery?
    private var queryStarted = false
    private var filename: String?

    func observation(
        of url: URL,
        diagnostics: ICloudUploadDiagnostics?
    ) -> UbiquitousUploadObservation? {
        let query = preparedQuery(for: url, diagnostics: diagnostics)
        query.disableUpdates()
        defer { query.enableUpdates() }

        let expectedPath = url.standardizedFileURL.path
        let matches: [NSMetadataItem] = query.results.compactMap { value in
            guard let item = value as? NSMetadataItem else { return nil }
            let itemURL = item.value(forAttribute: NSMetadataItemURLKey) as? URL
                ?? (item.value(forAttribute: NSMetadataItemPathKey) as? String)
                    .map { URL(fileURLWithPath: $0) }
            guard itemURL?.standardizedFileURL.path == expectedPath else { return nil }
            return item
        }
        guard matches.count == 1, let item = matches.first else {
            diagnostics?.record("provider-metadata-query", fields: [
                "queryStarted": queryStarted,
                "queryCount": query.resultCount,
                "exactMatchCount": matches.count,
                "confirmedUploaded": false,
            ])
            return nil
        }

        let isUploaded = (item.value(forAttribute: NSMetadataUbiquitousItemIsUploadedKey) as? NSNumber)?.boolValue
        let isUploading = (item.value(forAttribute: NSMetadataUbiquitousItemIsUploadingKey) as? NSNumber)?.boolValue
        let uploadingError = item.value(forAttribute: NSMetadataUbiquitousItemUploadingErrorKey) as? NSError
        let confirmed = isUploaded == true && isUploading == false && uploadingError == nil
        diagnostics?.record("provider-metadata-query", fields: [
            "queryStarted": queryStarted,
            "queryCount": query.resultCount,
            "exactMatchCount": matches.count,
            "isUploaded": isUploaded.map { $0 as Any } ?? NSNull(),
            "isUploading": isUploading.map { $0 as Any } ?? NSNull(),
            "confirmedUploaded": confirmed,
        ], error: uploadingError)
        guard let isUploaded, let isUploading else { return nil }
        return .ubiquitous(
            isUploaded: isUploaded && !isUploading && uploadingError == nil,
            uploadingError: uploadingError
        )
    }

    func stop() {
        query?.stop()
        query = nil
        queryStarted = false
        filename = nil
    }

    private func preparedQuery(
        for url: URL,
        diagnostics: ICloudUploadDiagnostics?
    ) -> NSMetadataQuery {
        if let query, filename == url.lastPathComponent { return query }
        query?.stop()
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        // Limit the provider-side index scan to the one random/content-addressed
        // filename, then enforce the exact standardized URL below. If the item
        // is not indexed yet, the writer keeps polling until its deadline.
        query.predicate = UbiquitousMetadataQueryConfiguration.predicate(for: url)
        query.notificationBatchingInterval = 0.2
        queryStarted = query.start()
        if !queryStarted {
            diagnostics?.record("provider-metadata-query-start", fields: [
                "started": false,
            ])
        }
        self.query = query
        filename = url.lastPathComponent
        return query
    }
}

func providerErrorDetail(_ error: Error) -> String {
    let value = error as NSError
    let detail = "\(value.domain) \(value.code)：\(value.localizedDescription)"
    guard let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError else { return detail }
    return detail + "（\(underlying.domain) \(underlying.code)：\(underlying.localizedDescription)）"
}

// MARK: - iCloud file state

public enum CloudItemState: Sendable, Equatable {
    case local
    case current
    case notDownloaded
    case downloading
    case unavailable(String)
}

/// A value snapshot of the provider download state. Keeping this separate from
/// `URLResourceValues` lets the regression test model a cached URL versus the
/// fresh URL used by the production polling loop.
struct UbiquitousDownloadObservation: @unchecked Sendable {
    var isUbiquitousItem: Bool?
    var status: URLUbiquitousItemDownloadingStatus?
    var error: NSError?
}

public enum UbiquitousFiles {
    /// Returns a precise download state. A metadata read failure is reported as
    /// `.unavailable`, never treated as a missing file.
    public static func state(of url: URL) -> CloudItemState {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey,
        ]
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: keys)
        } catch {
            return .unavailable(error.localizedDescription)
        }
        guard values.isUbiquitousItem == true else {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .unavailable("文件不存在：\(url.lastPathComponent)")
            }
            return .local
        }
        if let error = values.ubiquitousItemDownloadingError {
            return .unavailable(error.localizedDescription)
        }
        switch values.ubiquitousItemDownloadingStatus {
        case .current, .downloaded:
            return .current
        case .notDownloaded:
            return .notDownloaded
        default:
            return .downloading
        }
    }

    public static func ensureDownloaded(_ url: URL, timeout: TimeInterval = 300) async throws {
        let initial = try await CloudMetadataIO.run(
            timeout: min(CloudProviderIO.defaultMetadataTimeout, max(0.05, timeout))
        ) {
            try downloadObservation(of: url)
        }
        try await waitForConfirmedDownload(
            url,
            timeout: timeout,
            initial: initial,
            refreshURL: { URL(fileURLWithPath: $0.path) },
            observe: downloadObservation,
            startDownload: {
                do { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
                catch {
                    throw CloudStoreError.notDownloaded("\($0.lastPathComponent)：\(error.localizedDescription)")
                }
            },
            pause: {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        )
    }

    /// Like `ensureDownloaded`, but returns immediately when the file already has
    /// local bytes.
    ///
    /// `ubiquitousItemDownloadingStatus` reports `.current` for a fully uploaded
    /// item and `.downloaded` only for one that was fetched. Neither describes
    /// "this file was written here and is being uploaded right now", so waiting
    /// for a download confirmation on such a file stalls until the timeout. Local
    /// reads (hashing an object we just wrote) must not wait on upload state.
    public static func ensureDownloadedIfNeeded(_ url: URL, timeout: TimeInterval = 300) async throws {
        let probeTimeout = min(CloudProviderIO.defaultMetadataTimeout, max(0.05, timeout))
        // A dataless placeholder has no local bytes; only then is a download the
        // right thing to wait for. `fileSize` is the logical size and is non-zero
        // even for a placeholder; checking it here skipped the download and sent
        // a dataless file straight into NSFileCoordinator, which then blocked.
        // Check the local inode BEFORE querying provider metadata. Materialised
        // files are already readable and must not queue behind background iCloud
        // metadata checks.
        let localState: (exists: Bool, hasLocalBytes: Bool)
        do {
            localState = try await CloudProviderIO.run(
                lane: .localFilesystem,
                timeout: probeTimeout
            ) {
                var info = stat()
                guard lstat(url.path, &info) == 0 else {
                    if errno == ENOENT { return (false, false) }
                    throw CloudStoreError.metadataUnavailable(
                        "\(url.lastPathComponent)：无法读取本地文件状态"
                    )
                }
                let isDataless = info.st_flags & UInt32(SF_DATALESS) != 0
                return (true, !isDataless && (info.st_blocks > 0 || info.st_size == 0))
            }
        } catch let error as CloudProviderIOError {
            throw CloudReadUnavailable(error.localizedDescription)
        }
        if localState.hasLocalBytes { return }
        guard localState.exists else {
            throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：文件不存在")
        }
        let initial = try await CloudMetadataIO.run(timeout: probeTimeout) {
            try downloadObservation(of: url)
        }
        guard initial.isUbiquitousItem == true else {
            // It exists locally but was not tagged as an iCloud item. There is
            // no download to wait for.
            return
        }
        var waitingInitial = initial
        waitingInitial.status = .notDownloaded
        try await waitForConfirmedDownload(
            url,
            timeout: timeout,
            initial: waitingInitial,
            refreshURL: { URL(fileURLWithPath: $0.path) },
            observe: downloadObservation,
            startDownload: {
                do { try FileManager.default.startDownloadingUbiquitousItem(at: $0) }
                catch {
                    throw CloudStoreError.notDownloaded("\($0.lastPathComponent)：\(error.localizedDescription)")
                }
            },
            pause: {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        )
    }

    static func waitForConfirmedDownload(
        _ url: URL,
        timeout: TimeInterval,
        initial: UbiquitousDownloadObservation,
        refreshURL: @escaping @Sendable (URL) -> URL,
        observe: @escaping @Sendable (URL) throws -> UbiquitousDownloadObservation,
        startDownload: @escaping @Sendable (URL) throws -> Void,
        pause: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard initial.isUbiquitousItem == true else {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：文件不存在")
            }
            return
        }
        if initial.status == .current || initial.status == .downloaded {
            return
        }
        if let error = initial.error {
            throw CloudStoreError.notDownloaded("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        let probeTimeout = min(CloudProviderIO.defaultMetadataTimeout, max(0.05, timeout))
        try await CloudMetadataIO.run(timeout: probeTimeout) {
            try startDownload(url)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let remaining = max(0.05, deadline.timeIntervalSinceNow)
            let current: UbiquitousDownloadObservation
            do {
                current = try await CloudMetadataIO.run(
                    timeout: min(CloudProviderIO.defaultMetadataTimeout, remaining)
                ) {
                    try observe(refreshURL(url))
                }
            } catch let error as CloudReadUnavailable {
                if Date() >= deadline { throw error }
                try await pause()
                continue
            }
            if let error = current.error {
                throw CloudStoreError.notDownloaded("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
            if current.status == .current || current.status == .downloaded {
                return
            }
            try await pause()
        }
        throw CloudStoreError.notDownloaded(url.lastPathComponent)
    }

    private static func downloadObservation(of url: URL) throws -> UbiquitousDownloadObservation {
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey,
        ]
        do {
            let values = try url.resourceValues(forKeys: keys)
            return UbiquitousDownloadObservation(
                isUbiquitousItem: values.isUbiquitousItem,
                status: values.ubiquitousItemDownloadingStatus,
                error: values.ubiquitousItemDownloadingError as NSError?
            )
        } catch {
            throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
    }
}

// MARK: - Coordinated file access (§3.5)

public protocol CloudFileAccess: Sendable {
    func read(_ url: URL) async throws -> Data
    func writeAtomically(_ data: Data, to url: URL) async throws
    func move(_ source: URL, to destination: URL) async throws
    func copy(_ source: URL, to destination: URL) async throws
    func remove(_ url: URL) async throws
    func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL]
    func ensureDirectory(_ url: URL) async throws
    func download(_ url: URL, timeout: TimeInterval) async throws
    func hash(_ url: URL) async throws -> String
}

public struct LocalFileAccess: CloudFileAccess {
    public init() {}

    public func read(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .utility) {
            try autoreleasepool { try Data(contentsOf: url) }
        }.value
    }

    public func writeAtomically(_ data: Data, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Each object write is its own pool: a long backup must not accumulate
        // Foundation's temporary buffers until the task ends.
        try autoreleasepool { try data.write(to: url, options: .atomic) }
    }

    public func move(_ source: URL, to destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: source, to: destination)
    }

    public func copy(_ source: URL, to destination: URL) async throws {
        try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: source, to: destination)
        }.value
    }

    public func remove(_ url: URL) async throws {
        try FileManager.default.removeItem(at: url)
    }

    public func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        )
    }

    public func ensureDirectory(_ url: URL) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func download(_ url: URL, timeout: TimeInterval) async throws {
        try await UbiquitousFiles.ensureDownloaded(url, timeout: timeout)
    }

    public func hash(_ url: URL) async throws -> String {
        try await Task.detached(priority: .utility) { try Hashing.sha256Hex(fileURL: url) }.value
    }
}

/// Every iCloud access goes through `NSFileCoordinator`. Coordination failures and
/// inner errors are both surfaced; the coordinated URL is used inside the block.
public struct ICloudCoordinatedFileAccess: CloudFileAccess {
    private let diagnostics: ICloudUploadDiagnostics?

    public init(diagnostics: ICloudUploadDiagnostics? = nil) { self.diagnostics = diagnostics }

    public func read(_ url: URL) async throws -> Data {
        try await withDownloadedRead(url) { actual in
            try autoreleasepool { try Data(contentsOf: actual) }
        }
    }

    func withDownloadedRead<T: Sendable>(
        _ url: URL,
        _ read: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        try await UbiquitousFiles.ensureDownloadedIfNeeded(url, timeout: 300)
        return try await coordinateReading(url, read)
    }

    public func writeAtomically(_ data: Data, to url: URL) async throws {
        diagnostics?.file("file-before-write", url: url)
        let started = DispatchTime.now().uptimeNanoseconds
        defer { diagnostics?.file("file-after-write", url: url) }
        try await ensureDirectory(url.deletingLastPathComponent())
        try await coordinateWriting(url) { actual in
            try autoreleasepool { try data.write(to: actual, options: .atomic) }
        }
        diagnostics?.record("atomic-write-complete", fields: [
            "durationNanoseconds": DispatchTime.now().uptimeNanoseconds - started, "requestedBytes": data.count,
        ])
    }

    public func move(_ source: URL, to destination: URL) async throws {
        try await ensureDirectory(destination.deletingLastPathComponent())
        try await CloudProviderIO.run(
            lane: .fileCoordination,
            timeout: CloudProviderIO.defaultFileTimeout
        ) {
            var coordinatorError: NSError?
            var innerError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: source,
                options: .forMoving,
                writingItemAt: destination,
                options: .forReplacing,
                error: &coordinatorError
            ) { actualSource, actualDestination in
                do { try FileManager.default.moveItem(at: actualSource, to: actualDestination) }
                catch { innerError = error }
            }
            if let coordinatorError {
                throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription)
            }
            if let innerError { throw innerError }
        }
    }

    public func copy(_ source: URL, to destination: URL) async throws {
        try await ensureDirectory(destination.deletingLastPathComponent())
        try await CloudProviderIO.run(
            lane: .fileCoordination,
            timeout: CloudProviderIO.defaultFileTimeout
        ) {
            var coordinatorError: NSError?
            var innerError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(
                readingItemAt: source,
                options: [],
                writingItemAt: destination,
                options: .forReplacing,
                error: &coordinatorError
            ) { actualSource, actualDestination in
                do { try FileManager.default.copyItem(at: actualSource, to: actualDestination) }
                catch { innerError = error }
            }
            if let coordinatorError {
                throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription)
            }
            if let innerError { throw innerError }
        }
    }

    public func remove(_ url: URL) async throws {
        try await coordinateWriting(url) { actual in
            try FileManager.default.removeItem(at: actual)
        }
    }

    public func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
        try await coordinateReading(url) { actual in
            try FileManager.default.contentsOfDirectory(
                at: actual,
                includingPropertiesForKeys: keys,
                options: []
            )
        }
    }

    public func ensureDirectory(_ url: URL) async throws {
        try await CloudProviderIO.run(
            lane: .fileCoordination,
            timeout: CloudProviderIO.defaultFileTimeout
        ) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    public func download(_ url: URL, timeout: TimeInterval) async throws {
        try await UbiquitousFiles.ensureDownloaded(url, timeout: timeout)
    }

    public func hash(_ url: URL) async throws -> String {
        // Only fetch a placeholder that has no local bytes. A file this process
        // just wrote (the migration copies every object here, then hashes it) is
        // fully materialised already; asking iCloud to "confirm a download" for
        // it waits up to the timeout while the item is merely *uploading*.
        // `hash` is a local read: it must not block on iCloud's upload state.
        try await UbiquitousFiles.ensureDownloadedIfNeeded(url, timeout: 300)
        return try await coordinateReading(url) { actual in
            try Hashing.sha256Hex(fileURL: actual)
        }
    }

    /// Only replay failed read coordination, never a write or an accessor
    /// that has already run. Preserve the provider code before localization.
    static func retryReadCoordination<T>(
        pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        attempt: () async throws -> T
    ) async throws -> T {
        let delays: [Duration] = [.milliseconds(400), .seconds(2)]
        var retries = 0
        while true {
            try Task.checkCancellation()
            do { return try await attempt() }
            catch let failure as CoordinationFailure {
                let original = failure.error
                if original.domain == NSCocoaErrorDomain,
                   [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(original.code) {
                    throw original
                }
                var current: NSError? = original
                var reason: String?
                for _ in 0..<5 {
                    guard let error = current else { break }
                    if (error.domain == "NSFileProviderErrorDomain" && error.code == -5009) ||
                        (error.domain == NSURLErrorDomain && [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                            NSURLErrorCannotConnectToHost, NSURLErrorNotConnectedToInternet].contains(error.code)) {
                        reason = error.domain + "/" + String(error.code)
                        break
                    }
                    current = error.userInfo[NSUnderlyingErrorKey] as? NSError
                }
                guard let reason else { throw CloudStoreError.coordinationFailed(original.localizedDescription) }
                guard retries < delays.count else { throw CloudReadUnavailable(reason) }
                try await pause(delays[retries])
                retries += 1
            }
        }
    }

    struct CoordinationFailure: Error { let error: NSError }

    private func coordinateReading<T: Sendable>(
        _ url: URL,
        _ body: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        try await Self.retryReadCoordination {
            do {
                return try await CloudProviderIO.run(
                    lane: .fileCoordination,
                    timeout: CloudProviderIO.defaultFileTimeout
                ) {
                    var coordinatorError: NSError?
                    var innerError: Error?
                    var result: T?
                    var entered = false
                    NSFileCoordinator(filePresenter: nil).coordinate(
                        readingItemAt: url, options: [], error: &coordinatorError
                    ) { actual in
                        entered = true
                        do { result = try body(actual) }
                        catch { innerError = error }
                    }
                    if let coordinatorError {
                        if !entered { throw CoordinationFailure(error: coordinatorError) }
                        throw CloudStoreError.coordinationFailed(
                            coordinatorError.localizedDescription
                        )
                    }
                    if let innerError { throw innerError }
                    guard let result else {
                        throw CloudStoreError.coordinationFailed(
                            "协调读取未返回结果：" + url.lastPathComponent
                        )
                    }
                    return result
                }
            } catch let error as CloudProviderIOError {
                throw CloudReadUnavailable(error.localizedDescription)
            }
        }
    }

    private func coordinateWriting<T: Sendable>(
        _ url: URL,
        _ body: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        try await CloudProviderIO.run(
            lane: .fileCoordination,
            timeout: CloudProviderIO.defaultFileTimeout
        ) {
            var coordinatorError: NSError?
            var innerError: Error?
            var result: T?
            NSFileCoordinator(filePresenter: nil).coordinate(
                writingItemAt: url, options: [], error: &coordinatorError
            ) { actual in
                do { result = try body(actual) }
                catch { innerError = error }
            }
            diagnostics?.record("file-coordination", fields: [
                "accessorCalled": result != nil || innerError != nil,
                "coordinateSucceeded": coordinatorError == nil,
            ], error: coordinatorError)
            if let coordinatorError {
                throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription)
            }
            if let innerError {
                diagnostics?.record("coordinated-write-error", error: innerError)
                throw innerError
            }
            guard let result else {
                throw CloudStoreError.coordinationFailed(
                    "协调写入未返回结果：\(url.lastPathComponent)"
                )
            }
            return result
        }
    }
}
