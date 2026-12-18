import Darwin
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
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [],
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
            // The filesystem already exposes allocation and materialization.
            // Querying iCloud resource values would contact FileProvider for each file.
            var metadata = stat()
            let result = url.withUnsafeFileSystemRepresentation { path in
                path.map { lstat($0, &metadata) } ?? -1
            }
            guard result == 0 else { continue }
            let kind = metadata.st_mode & S_IFMT
            let isDataless = metadata.st_flags & UInt32(SF_DATALESS) != 0
            if kind == S_IFDIR && isDataless {
                enumerator.skipDescendants()
            }
            guard kind == S_IFREG else { continue }
            if isDataless {
                snapshot.releasedFiles += 1
                continue
            }
            snapshot.materializedFiles += 1
            // The Darwin stat ABI reports st_blocks in 512-byte units.
            snapshot.materializedBytes += Int64(metadata.st_blocks) * 512
        }
        return snapshot
    }
}
