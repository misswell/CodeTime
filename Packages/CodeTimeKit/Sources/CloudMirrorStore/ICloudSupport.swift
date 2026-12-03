import Foundation
import SharedModels
import CodeTimeSecurity

// MARK: - Upload tracking (§3.4)

public struct NoopUploadTracker: CloudUploadTracking {
    public init() {}
    public func waitForUpload(_ url: URL, timeout: TimeInterval) async throws {}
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
        let deadline = Date().addingTimeInterval(timeout)
        var confirmedAt: Date?
        while Date() < deadline {
            try Task.checkCancellation()
            let values = try observedValues(of: url, stage: "provider-poll")
            guard values.isUbiquitousItem == true else {
                // A missing item has no metadata at all; reporting "not in iCloud"
                // would hide the real failure from the caller.
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：文件不存在，无法确认上传")
                }
                throw CloudStoreError.notICloudItem(url.lastPathComponent)
            }
            if let containerURL, !Self.isInsideContainer(url, container: containerURL) {
                throw CloudStoreError.cloudContainerMismatch(url.path)
            }
            if let uploadError = values.ubiquitousItemUploadingError {
                throw CloudStoreError.uploadIncomplete("\(url.lastPathComponent)：\(providerErrorDetail(uploadError))")
            }
            if values.ubiquitousItemIsUploaded == true {
                // Re-confirm after a short interval so a transient "uploaded"
                // observation is not trusted on its own.
                if let first = confirmedAt, Date().timeIntervalSince(first) >= 0.2 {
                    try Task.checkCancellation()
                    let again = try observedValues(of: url, stage: "provider-reconfirmation")
                    if let uploadError = again.ubiquitousItemUploadingError {
                        throw CloudStoreError.uploadIncomplete("\(url.lastPathComponent)：\(providerErrorDetail(uploadError))")
                    }
                    guard again.isUbiquitousItem == true, again.ubiquitousItemIsUploaded == true else {
                        confirmedAt = nil
                        try await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    if let containerURL, !Self.isInsideContainer(url, container: containerURL) {
                        throw CloudStoreError.cloudContainerMismatch(url.path)
                    }
                    return
                }
                confirmedAt = confirmedAt ?? Date()
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw CloudStoreError.uploadNotConfirmed(url.lastPathComponent)
    }

    private func observedValues(of url: URL, stage: String) throws -> URLResourceValues {
        let values = try Self.values(of: url, diagnostics: diagnostics)
        if let diagnostics {
            let fresh = URL(fileURLWithPath: url.path)
            let progress = try? fresh.resourceValues(forKeys: [.ubiquitousItemIsUploadingKey])
            diagnostics.record(stage, fields: [
                "insideExpectedContainer": containerURL.map { Self.isInsideContainer(url, container: $0) } ?? false,
                "isUbiquitousItem": values.isUbiquitousItem.map { $0 as Any } ?? NSNull(),
                "isUploaded": values.ubiquitousItemIsUploaded.map { $0 as Any } ?? NSNull(),
                "isUploading": progress?.ubiquitousItemIsUploading.map { $0 as Any } ?? NSNull(),
            ], error: values.ubiquitousItemUploadingError)
        }
        return values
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
                .ubiquitousItemUploadingErrorKey,
                .ubiquitousItemContainerDisplayNameKey,
            ])
        } catch {
            diagnostics?.record("provider-metadata-read", error: error)
            throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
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
        let keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemDownloadingErrorKey,
        ]
        let initial: URLResourceValues
        do {
            initial = try url.resourceValues(forKeys: keys)
        } catch {
            throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        guard initial.isUbiquitousItem == true else {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：文件不存在")
            }
            return
        }
        if initial.ubiquitousItemDownloadingStatus == .current
            || initial.ubiquitousItemDownloadingStatus == .downloaded {
            return
        }
        if let error = initial.ubiquitousItemDownloadingError {
            throw CloudStoreError.notDownloaded("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        } catch {
            throw CloudStoreError.notDownloaded("\(url.lastPathComponent)：\(error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            let current: URLResourceValues
            do {
                current = try url.resourceValues(forKeys: keys)
            } catch {
                throw CloudStoreError.metadataUnavailable("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
            if let error = current.ubiquitousItemDownloadingError {
                throw CloudStoreError.notDownloaded("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
            if current.ubiquitousItemDownloadingStatus == .current
                || current.ubiquitousItemDownloadingStatus == .downloaded {
                return
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw CloudStoreError.notDownloaded(url.lastPathComponent)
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
        // On a new Mac, format.json and recovery-info.json may still be dataless
        // iCloud placeholders. Reading without downloading can fail or return an
        // empty file; make the download explicit.
        try await download(url, timeout: 300)
        return try coordinateReading(url) { actual in
            try autoreleasepool { try Data(contentsOf: actual) }
        }
    }

    public func writeAtomically(_ data: Data, to url: URL) async throws {
        diagnostics?.file("file-before-write", url: url)
        let started = DispatchTime.now().uptimeNanoseconds
        defer { diagnostics?.file("file-after-write", url: url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try coordinateWriting(url) { actual in
            try autoreleasepool { try data.write(to: actual, options: .atomic) }
        }
        diagnostics?.record("atomic-write-complete", fields: [
            "durationNanoseconds": DispatchTime.now().uptimeNanoseconds - started, "requestedBytes": data.count,
        ])
    }

    public func move(_ source: URL, to destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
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
        if let coordinatorError { throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription) }
        if let innerError { throw innerError }
    }

    public func copy(_ source: URL, to destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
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
        if let coordinatorError { throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription) }
        if let innerError { throw innerError }
    }

    public func remove(_ url: URL) async throws {
        try coordinateWriting(url) { actual in
            try FileManager.default.removeItem(at: actual)
        }
    }

    public func list(_ url: URL, keys: [URLResourceKey]) async throws -> [URL] {
        try coordinateReading(url) { actual in
            try FileManager.default.contentsOfDirectory(
                at: actual,
                includingPropertiesForKeys: keys,
                options: []
            )
        }
    }

    public func ensureDirectory(_ url: URL) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func download(_ url: URL, timeout: TimeInterval) async throws {
        try await UbiquitousFiles.ensureDownloaded(url, timeout: timeout)
    }

    public func hash(_ url: URL) async throws -> String {
        try await download(url, timeout: 300)
        return try coordinateReading(url) { actual in
            try Hashing.sha256Hex(fileURL: actual)
        }
    }

    private func coordinateReading<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinatorError: NSError?
        var innerError: Error?
        var result: T?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinatorError) { actual in
            do { result = try body(actual) }
            catch { innerError = error }
        }
        if let coordinatorError {
            if coordinatorError.domain == NSCocoaErrorDomain,
               coordinatorError.code == NSFileNoSuchFileError || coordinatorError.code == NSFileReadNoSuchFileError {
                throw coordinatorError
            }
            throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription)
        }
        if let innerError { throw innerError }
        guard let result else { throw CloudStoreError.coordinationFailed("协调读取未返回结果：\(url.lastPathComponent)") }
        return result
    }

    private func coordinateWriting<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinatorError: NSError?
        var innerError: Error?
        var result: T?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinatorError) { actual in
            do { result = try body(actual) }
            catch { innerError = error }
        }
        diagnostics?.record("file-coordination", fields: [
            "accessorCalled": result != nil || innerError != nil, "coordinateSucceeded": coordinatorError == nil,
        ], error: coordinatorError)
        if let coordinatorError { throw CloudStoreError.coordinationFailed(coordinatorError.localizedDescription) }
        if let innerError {
            diagnostics?.record("coordinated-write-error", error: innerError)
            throw innerError
        }
        guard let result else { throw CloudStoreError.coordinationFailed("协调写入未返回结果：\(url.lastPathComponent)") }
        return result
    }
}
