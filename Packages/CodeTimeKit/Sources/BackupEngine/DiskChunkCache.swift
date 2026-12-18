import Foundation
import SharedModels

public struct CacheBudget: Sendable, Equatable {
    public var bytes: Int64
    public init(bytes: Int64) { self.bytes = bytes }

    /// §13.2 presets.
    public static let minimal = CacheBudget(bytes: 128 * 1024 * 1024)
    public static let balanced = CacheBudget(bytes: 256 * 1024 * 1024)
    public static let fastRestore = CacheBudget(bytes: 512 * 1024 * 1024)
}

public struct EvictionReport: Sendable, Equatable {
    public var evictedKeys: [String]
    public var freedBytes: Int64
    public var retainedPinned: Int
    public var failedKeys: [String]
    public var skippedReason: String?

    public init(
        evictedKeys: [String] = [],
        freedBytes: Int64 = 0,
        retainedPinned: Int = 0,
        failedKeys: [String] = [],
        skippedReason: String? = nil
    ) {
        self.evictedKeys = evictedKeys
        self.freedBytes = freedBytes
        self.retainedPinned = retainedPinned
        self.failedKeys = failedKeys
        self.skippedReason = skippedReason
    }
}

public enum ChunkCacheError: Error, Sendable, Equatable {
    case writeFailed(String)
    case readFailed(String)
    case outsideCacheRoot(String)
}

/// Bounded on-disk cache for decrypted chunks.
///
/// Two rules matter more than the LRU policy:
/// 1. The cache only ever deletes files inside its own root — the spool (data that
///    has not been uploaded) is a different directory and is never touched here.
/// 2. Pinned entries (an active restore, an upload in flight) are never evicted,
///    so the budget can be exceeded rather than destroying something in use. The
///    report says so instead of pretending the limit was met.
/// Deliverable name for the bounded download-cache manager.
public typealias CacheManager = DiskChunkCache

public actor DiskChunkCache: RestoreObjectCache {
    public let root: URL
    private let index: ChunkCacheIndex
    private var budgetBytes: Int64
    private static let pageSize = 512

    public init(root: URL, index: ChunkCacheIndex, budget: CacheBudget = .balanced) {
        self.root = root
        self.index = index
        self.budgetBytes = max(0, budget.bytes)
    }

    public func setBudget(_ budget: CacheBudget) async {
        budgetBytes = max(0, budget.bytes)
    }

    public func currentBudget() -> Int64 { budgetBytes }

    public func cachedChunk(objectID: String) async throws -> Data? {
        let lock = try await acquireLock()
        defer { close(lock) }
        guard var entry = try await index.cacheEntry(objectID) else { return nil }
        let url = URL(fileURLWithPath: entry.localPath)
        guard isInsideRoot(url) else { throw ChunkCacheError.outsideCacheRoot(entry.localPath) }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError {
            if Self.isFileMissing(error) {
                try await index.removeCacheEntry(objectID)
                return nil
            }
            throw ChunkCacheError.readFailed(error.localizedDescription)
        }
        entry.lastAccessedAt = Date()
        try await index.upsertCacheEntry(entry)
        return data
    }

    public func storeChunk(objectID: String, data: Data) async throws {
        let lock = try await acquireLock()
        defer { close(lock) }
        let size = Int64(data.count)
        guard budgetBytes > 0, size <= budgetBytes else { return }
        let url = url(for: objectID)
        guard isInsideRoot(url), url.lastPathComponent == objectID, !objectID.hasPrefix(".") else {
            throw ChunkCacheError.outsideCacheRoot(url.path)
        }

        let existing = try await index.cacheEntry(objectID)
        let total = try await index.cacheBytes()
        let additional = max(0, size - (existing?.size ?? 0))
        if total > budgetBytes - additional {
            // Make room in batches. Cache usage is a single indexed SQLite row
            // maintained with the entries, so writes never scan the whole cache.
            let headroom = min(budgetBytes / 16, 8 * 1024 * 1024)
            let target = min(budgetBytes - additional, budgetBytes - headroom)
            let report = try await evict(until: target, total: total, keeping: objectID)
            guard total - report.freedBytes <= budgetBytes - additional else { return }
        }

        let fm = FileManager.default
        try fm.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        do {
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try await index.upsertCacheEntry(CacheEntryV3(
                key: objectID, localPath: url.path, size: size,
                lastAccessedAt: Date(), pinned: existing?.pinned ?? false
            ))
        } catch {
            // Roll back an unindexed new file. Launch reconciliation also handles
            // crashes between installing a file and committing its index entry.
            if existing == nil { try? fm.removeItem(at: url) }
            throw ChunkCacheError.writeFailed(error.localizedDescription)
        }
    }

    public func pin(_ objectID: String) async throws {
        try await setPinned(true, for: objectID)
    }

    public func unpin(_ objectID: String) async throws {
        try await setPinned(false, for: objectID)
    }

    private func setPinned(_ pinned: Bool, for objectID: String) async throws {
        let lock = try await acquireLock()
        defer { close(lock) }
        guard var entry = try await index.cacheEntry(objectID) else { return }
        entry.pinned = pinned
        try await index.upsertCacheEntry(entry)
    }

    @discardableResult
    public func enforceBudget() async throws -> EvictionReport {
        let lock = try await acquireLock()
        defer { close(lock) }
        return try await evict(until: budgetBytes, total: index.cacheBytes())
    }

    public func finishRestore() async {
        // The caller can already be cancelled while finishing a restore.
        await Task.detached(priority: .utility) {
            _ = try? await self.reconcile()
            _ = try? await self.enforceBudget()
        }.value
    }

    public func removeAllUnpinned() async throws -> EvictionReport {
        let lock = try await acquireLock()
        defer { close(lock) }
        return try await evict(until: nil, total: index.cacheBytes())
    }

    private func evict(until target: Int64?, total: Int64, keeping key: String? = nil) async throws -> EvictionReport {
        var report = EvictionReport()
        if let target, total <= target { return report }
        report.retainedPinned = try await index.pinnedCacheEntryCount()
        var cursor: CacheEntryV3?
        while target.map({ total - report.freedBytes > $0 }) ?? true {
            let page = try await index.cacheEntries(pinned: false, after: cursor, limit: Self.pageSize)
            guard let last = page.last else { break }
            cursor = last
            for entry in page where entry.key != key {
                if let target, total - report.freedBytes <= target { break }
                let url = URL(fileURLWithPath: entry.localPath)
                do {
                    try removeCacheFile(at: url)
                    try await index.removeCacheEntry(entry.key)
                    report.evictedKeys.append(entry.key)
                    report.freedBytes += entry.size
                } catch {
                    report.failedKeys.append(entry.key)
                    report.skippedReason = "缓存文件删除失败：\(entry.localPath)"
                }
            }
        }
        if let target, total - report.freedBytes > target, report.skippedReason == nil {
            report.skippedReason = "固定或正在写入的条目占用空间，无法达到缓存预算"
        }
        return report
    }

    /// Removes stale rows and orphan files after an interrupted cache write.
    @discardableResult
    public func reconcile() async throws -> EvictionReport {
        let lock = try await acquireLock()
        defer { close(lock) }
        var report = EvictionReport()
        var known = Set<String>()
        var cursor: CacheEntryV3?
        let fm = FileManager.default
        while true {
            let page = try await index.cacheEntries(pinned: nil, after: cursor, limit: Self.pageSize)
            guard let last = page.last else { break }
            cursor = last
            for entry in page {
                let url = URL(fileURLWithPath: entry.localPath)
                guard isInsideRoot(url) else {
                    report.failedKeys.append(entry.key)
                    report.skippedReason = "缓存索引指向目录之外：\(entry.localPath)"
                    continue
                }
                do {
                    let attributes = try fm.attributesOfItem(atPath: url.path)
                    guard attributes[.type] as? FileAttributeType == .typeRegular else {
                        report.failedKeys.append(entry.key)
                        continue
                    }
                    known.insert(url.standardizedFileURL.path)
                    if attributes[.posixPermissions] as? Int != 0o600 {
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    }
                } catch let error as NSError where Self.isFileMissing(error) {
                    try await index.removeCacheEntry(entry.key)
                    report.evictedKeys.append(entry.key)
                } catch {
                    report.failedKeys.append(entry.key)
                    report.skippedReason = "无法核对缓存文件：\(entry.localPath)"
                }
            }
        }

        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return report }
        for case let url as URL in enumerator {
            guard !known.contains(url.standardizedFileURL.path),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            do {
                try removeCacheFile(at: url)
                report.evictedKeys.append(url.lastPathComponent)
            } catch {
                report.failedKeys.append(url.lastPathComponent)
                report.skippedReason = "缓存孤儿文件删除失败：\(url.path)"
            }
        }
        return report
    }

    public func totalBytes() async throws -> Int64 {
        try await index.cacheBytes()
    }

    public nonisolated func url(for objectID: String) -> URL {
        root.appendingPathComponent(String(objectID.prefix(2)), isDirectory: true)
            .appendingPathComponent(objectID)
    }

    nonisolated func isInsideRoot(_ url: URL) -> Bool {
        let resolvedRoot = root.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent(root.lastPathComponent, isDirectory: true)
        let actualRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
        return resolvedRoot.path == actualRoot.path && candidate.path.hasPrefix(resolvedRoot.path + "/")
    }

    private func removeCacheFile(at url: URL) throws {
        guard isInsideRoot(url), url.lastPathComponent != ".cache.lock" else {
            throw ChunkCacheError.outsideCacheRoot(url.path)
        }
        let fm = FileManager.default
        do {
            let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == .typeRegular else { throw ChunkCacheError.outsideCacheRoot(url.path) }
            try fm.removeItem(at: url)
        } catch let error as NSError where Self.isFileMissing(error) {
            // An absent file is already evicted. Permission errors still retain its row.
        }
    }

    /// Serialize filesystem mutations and their SQLite updates across the app,
    /// agent and reentrant actor calls.
    private func acquireLock() async throws -> Int32 {
        let lockURL = root.appendingPathComponent(".cache.lock")
        let fm = FileManager.default
        guard isInsideRoot(lockURL) else { throw ChunkCacheError.outsideCacheRoot(root.path) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let permissions = try fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
        if permissions != 0o700 {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ChunkCacheError.writeFailed("无法打开下载缓存锁") }
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EAGAIN else {
                    throw ChunkCacheError.writeFailed("无法取得下载缓存锁")
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func isFileMissing(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain,
           error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError {
            return true
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }
}
