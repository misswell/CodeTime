import Foundation

/// How much of the cloud backup this Mac still holds locally. Evicted
/// (dataless) files remain in iCloud and are not counted, so the number is the
/// real local footprint of the backup rather than its logical size.
public enum LocalCopyUsage {
    public struct Snapshot: Sendable, Equatable {
        public var materializedBytes: Int64 = 0
        public var materializedFiles = 0
        public var releasedFiles = 0
        public var truncated = false

        public init() {}
    }

    /// `limit` bounds the walk so a damaged or unexpectedly large tree cannot
    /// stall the caller.
    public static func snapshot(of root: URL, limit: Int = 500_000) -> Snapshot {
        var snapshot = Snapshot()
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .totalFileAllocatedSizeKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return snapshot
        }
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited > limit {
                snapshot.truncated = true
                break
            }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            if values.isUbiquitousItem == true,
               values.ubiquitousItemDownloadingStatus == .notDownloaded {
                snapshot.releasedFiles += 1
                continue
            }
            snapshot.materializedFiles += 1
            snapshot.materializedBytes += Int64(
                values.totalFileAllocatedSize ?? values.fileSize ?? 0
            )
        }
        return snapshot
    }
}
