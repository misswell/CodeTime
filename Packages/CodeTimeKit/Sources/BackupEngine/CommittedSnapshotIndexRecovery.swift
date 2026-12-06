import Foundation
import SharedModels

/// Repairs a rebuildable SQLite index from an already-confirmed remote commit.
/// Recovery reads authenticated metadata only. It neither republishes a
/// snapshot nor writes to the source or to any restore destination.
public enum CommittedSnapshotIndexRecovery {
    public static func rebuild(
        record: SnapshotRecordV3,
        confirmedCommit commit: SnapshotCommit,
        deviceID: String,
        keyRing: RepositoryKeyRing,
        source: any CloudObjectSource,
        index: any StagedSnapshotIndex,
        excluding localDataRoot: URL
    ) async throws {
        guard commit.deviceID == deviceID, commit.formatVersion == CloudFormatV3.version,
              commit.projectID == record.projectID, commit.snapshotID == record.snapshotID,
              commit.parentSnapshotID == record.parentSnapshotID, commit.manifestPayloadHash == record.manifestPayloadHash,
              commit.fileCount == record.fileCount, commit.totalBytes == record.totalBytes else {
            throw CloudRestoreError.manifestCorrupt
        }
        let reader = CloudRestoreEngine(keyRing: keyRing, source: source)
        let manifest = try await reader.loadManifest(for: commit)
        guard manifest.deviceID == deviceID, manifest.projectID == record.projectID,
              manifest.snapshotID == record.snapshotID, manifest.parentSnapshotID == record.parentSnapshotID,
              manifest.rootNodeID == record.rootNodeID, manifest.fileCount == record.fileCount,
              manifest.totalBytes == record.totalBytes, manifest.formatVersion == CloudFormatV3.version else {
            throw CloudRestoreError.manifestCorrupt
        }

        let staging = try ProjectScanStaging(excluding: localDataRoot)
        var pending: [FileNode] = []
        var fileCount = 0
        try await reader.visitRecoveryFiles(manifest, includeSymbolicLinks: true) { file in
            guard file.nodeID == file.computedNodeID else { throw CloudRestoreError.invalidPath(file.path) }
            pending.append(file)
            fileCount += 1
            if pending.count == 512 {
                try staging.stageCommittedFiles(pending, keyVersion: manifest.keyVersion)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try staging.stageCommittedFiles(pending, keyVersion: manifest.keyVersion)
        guard fileCount == manifest.fileCount, try staging.finalChunkCount() == manifest.chunkCount else {
            throw CloudRestoreError.manifestCorrupt
        }
        var committed = record
        committed.commitState = .committed
        try await index.importCommittedIndex(committed, from: staging.databaseURL)
    }
}
