import Foundation

/// Which storage engine produced a metric, so the UI can label the number
/// honestly instead of implying both engines report the same thing.
public enum StorageMetricSource: Sendable, Equatable {
    /// The cloud-first engine measured it directly.
    case cloudFirst
    /// The legacy Kopia engine measured it from its own repository.
    case legacyRepository
    /// The value comes from published cloud generations.
    case cloudGenerations
    /// Nothing has been measured yet (for example before the first backup).
    case unavailable
}

/// One dashboard figure with the caption that explains what it counts.
public struct StorageMetric: Sendable, Equatable {
    public var bytes: Int64?
    public var files: Int?
    public var source: StorageMetricSource
    public var caption: String

    public init(bytes: Int64?, files: Int? = nil, source: StorageMetricSource, caption: String) {
        self.bytes = bytes
        self.files = files
        self.source = source
        self.caption = caption
    }
}

/// Resolves the dashboard's byte figures for either engine.
///
/// The dashboard used to read `V3StorageStatus` alone, so a Kopia install — where
/// that status is nil by design — rendered every figure as "—" even though the
/// numbers existed. These helpers pick the best available source and record which
/// one they used, so "no number" always means "not measured yet", never
/// "unsupported engine".
///
/// Inputs are plain values rather than `V3StorageStatus` so this stays in the
/// shared models module and can be tested without the engine stack.
public enum StorageMetrics {
    /// Everything this app occupies on local disk.
    public static func local(
        cloudFirstTotal: Int64?,
        legacyRepositoryBytes: Int64?
    ) -> StorageMetric {
        if let cloudFirstTotal {
            return StorageMetric(
                bytes: cloudFirstTotal,
                source: .cloudFirst,
                caption: "含 iCloud 本地副本"
            )
        }
        if let legacyRepositoryBytes {
            return StorageMetric(
                bytes: legacyRepositoryBytes,
                source: .legacyRepository,
                caption: "本机仓库"
            )
        }
        return StorageMetric(bytes: nil, source: .unavailable, caption: "等待统计完成")
    }

    /// Bytes stored in the cloud after deduplication.
    public static func cloud(
        cloudFirstChunkBytes: Int64?,
        publishedBytes: Int64?,
        cloudConfigured: Bool
    ) -> StorageMetric {
        if let cloudFirstChunkBytes {
            return StorageMetric(
                bytes: cloudFirstChunkBytes,
                source: .cloudFirst,
                caption: "增量去重后"
            )
        }
        if let publishedBytes, publishedBytes > 0 {
            return StorageMetric(
                bytes: publishedBytes,
                source: .cloudGenerations,
                caption: "已发布版本"
            )
        }
        guard cloudConfigured else {
            return StorageMetric(bytes: nil, source: .unavailable, caption: "仅本机备份")
        }
        return StorageMetric(bytes: nil, source: .unavailable, caption: "等待首次云端发布")
    }

    /// Bytes of the newest committed snapshot per project, before deduplication.
    public static func content(
        cloudFirstBytes: Int64?,
        cloudFirstFiles: Int?,
        newestSnapshotFiles: Int?,
        newestSnapshotBytes: Int64?
    ) -> StorageMetric {
        if let cloudFirstBytes {
            return StorageMetric(
                bytes: cloudFirstBytes,
                files: cloudFirstFiles,
                source: .cloudFirst,
                caption: contentCaption(files: cloudFirstFiles)
            )
        }
        if let newestSnapshotBytes, let newestSnapshotFiles {
            return StorageMetric(
                bytes: newestSnapshotBytes,
                files: newestSnapshotFiles,
                source: .legacyRepository,
                caption: contentCaption(files: newestSnapshotFiles)
            )
        }
        return StorageMetric(bytes: nil, source: .unavailable, caption: "等待首次备份")
    }

    /// A byte total with no file count must not read as "0 个文件": the engine
    /// reports 0 for statistics it never computed, and claiming zero files for a
    /// multi-gigabyte snapshot is simply false.
    private static func contentCaption(files: Int?) -> String {
        guard let files, files > 0 else { return "去重前" }
        return "去重前 · \(files) 个文件"
    }

    /// Totals of the newest complete snapshot in each project, matching the
    /// basis the cloud-first engine reports as `backupContentBytes`.
    public static func newestSnapshotTotals(
        from snapshots: [(projectID: UUID, createdAt: Date, fileCount: Int, totalSize: Int64)]
    ) -> (files: Int, bytes: Int64)? {
        var newest: [UUID: (createdAt: Date, fileCount: Int, totalSize: Int64)] = [:]
        for snapshot in snapshots {
            if let current = newest[snapshot.projectID], current.createdAt >= snapshot.createdAt {
                continue
            }
            newest[snapshot.projectID] = (snapshot.createdAt, snapshot.fileCount, snapshot.totalSize)
        }
        guard !newest.isEmpty else { return nil }
        return (
            files: newest.values.reduce(0) { $0 + $1.fileCount },
            bytes: newest.values.reduce(Int64(0)) { $0 + $1.totalSize }
        )
    }
}
