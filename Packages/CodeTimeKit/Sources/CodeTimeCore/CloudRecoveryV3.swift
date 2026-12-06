import Foundation
import SharedModels
import BackupEngine
import CloudMirrorStore

public enum V3RecoveryVerification: Sendable, Equatable {
    case unreadable
    case metadataValid
    case referencesAvailable
    case dataVerified
}

/// One project discovered in a Cloud Format v3 container. Nothing here contains
/// file contents or project paths — v3 never stores those in discoverable form.
public struct V3RecoveryProject: Sendable, Equatable, Identifiable {
    public var projectID: UUID
    public var sourceDeviceID: String
    public var snapshotCount: Int
    public var latestSnapshotID: String?
    public var latestBackupAt: Date?
    public var latestFileCount: Int
    public var latestBytes: Int64
    public var verification: V3RecoveryVerification
    public var restorable: Bool { verification == .referencesAvailable || verification == .dataVerified }
    public var detail: String

    /// The same project may continue on two devices; both histories stay
    /// selectable, so identity includes the device namespace.
    public var id: String { "\(sourceDeviceID)-\(projectID.uuidString)" }
}

/// New-Mac discovery for Cloud Format v3 (§9.5).
///
/// Discovery authenticates snapshot metadata and confirms referenced locations.
/// Payload bytes are read during restore or explicit integrity verification.
public enum CloudRecoveryV3 {
    public static func scan(
        root: URL,
        masterKey: Data,
        keyMode: RepositoryKeyMode = .generated,
        keyRing: RepositoryKeyRing? = nil,
        access: any CloudFileAccess = LocalFileAccess(),
        eviction: ICloudEvictionManager? = nil,
        leaseManager: LocalCopyLeaseManager = LocalCopyLeaseManager(),
        verifyData: Bool = false,
        onlyCandidateID: String? = nil
    ) async throws -> [V3RecoveryProject] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let entries = try await access.list(root.deletingLastPathComponent(), keys: keys)
        guard let formatRoot = entries.first(where: { $0.lastPathComponent == root.lastPathComponent }) else {
            return []
        }
        let formatEntries = try await access.list(formatRoot, keys: keys)
        guard let devicesRoot = formatEntries.first(where: { $0.lastPathComponent == "devices" }) else {
            throw CloudStoreError.metadataUnavailable("云端 v3 设备目录尚不可用")
        }
        let devices = try await access.list(devicesRoot, keys: keys)

        var results: [V3RecoveryProject] = []
        for deviceURL in devices where !deviceURL.lastPathComponent.hasPrefix(".") {
            try Task.checkCancellation()
            let deviceID = deviceURL.lastPathComponent
            if let onlyCandidateID, !onlyCandidateID.hasPrefix(deviceID + "-") { continue }
            let ring = keyRing ?? RepositoryKeyRing(
                current: RepositoryKeyMaterial(mode: keyMode, masterKey: masterKey)
            )
            let store = CloudObjectStoreV3(
                root: root, deviceID: deviceID, keyRing: ring,
                access: access, eviction: eviction, leaseManager: leaseManager,
                localDurableIsUploaded: !(access is ICloudCoordinatedFileAccess)
            )
            for projectID in try await store.strictProjectIDs() {
                try Task.checkCancellation()
                var candidate = V3RecoveryProject(
                    projectID: projectID, sourceDeviceID: deviceID, snapshotCount: 0,
                    latestSnapshotID: nil, latestBackupAt: nil, latestFileCount: 0,
                    latestBytes: 0, verification: .unreadable, detail: ""
                )
                if let onlyCandidateID, candidate.id != onlyCandidateID { continue }
                do {
                    let commits = try await store.strictCommits(projectID: projectID)
                    guard let latest = commits.max(by: { ($0.committedAt, $0.snapshotID) < ($1.committedAt, $1.snapshotID) }) else {
                        continue
                    }
                    candidate.snapshotCount = commits.count
                    candidate.latestSnapshotID = latest.snapshotID
                    candidate.latestBackupAt = latest.committedAt
                    candidate.latestFileCount = latest.fileCount
                    candidate.latestBytes = latest.totalBytes
                    let reader = CloudRestoreEngine(keyRing: ring, source: store)
                    let manifest = try await reader.loadManifest(projectID: projectID, snapshotID: latest.snapshotID)
                    guard latest.projectID == projectID, latest.deviceID == deviceID,
                          manifest.projectID == projectID, manifest.snapshotID == latest.snapshotID,
                          manifest.deviceID == deviceID, manifest.formatVersion == CloudFormatV3.version,
                          manifest.fileCount == latest.fileCount, manifest.totalBytes == latest.totalBytes else {
                        throw CloudRestoreError.manifestCorrupt
                    }
                    candidate.verification = .metadataValid
                    try await requireUnblocked(latest.snapshotID, in: store)
                    if verifyData {
                        try await reader.verifyRecoveryTree(manifest)
                    } else {
                        try await requirePayloadLocations(manifest, reader: reader, store: store)
                    }
                    try await requireUnblocked(latest.snapshotID, in: store)
                    candidate.verification = verifyData ? .dataVerified : .referencesAvailable
                    candidate.detail = verifyData ? "完整数据已验证" : "清单及引用位置已验证，恢复时校验数据"
                } catch {
                    try Task.checkCancellation()
                    let stage = candidate.verification == .metadataValid ? "元数据有效，数据校验失败" : "版本元数据不可读"
                    candidate.detail = "\(stage)：\(error)"
                }
                results.append(candidate)
            }
        }
        return results.sorted {
            ($0.latestBackupAt ?? .distantPast) > ($1.latestBackupAt ?? .distantPast)
        }
    }

    private static func requirePayloadLocations(
        _ manifest: SnapshotManifest,
        reader: CloudRestoreEngine,
        store: CloudObjectStoreV3
    ) async throws {
        var packs = Set<String>()
        var objects = Set<String>()
        try await reader.visitRecoveryFiles(manifest) { file in
            for chunk in file.chunks {
                try Task.checkCancellation()
                if let packID = chunk.packID {
                    guard packs.insert(packID).inserted else { continue }
                    let state = try await store.packState(packID)
                    guard state.isDurablyPresent else {
                        throw CloudObjectStoreV3Error.notConfirmed("数据包 \(packID)：\(state)")
                    }
                } else if objects.insert(chunk.objectID).inserted {
                    let state = try await store.objectState(chunk.objectID)
                    guard state.isDurablyPresent else {
                        throw CloudObjectStoreV3Error.notConfirmed("数据块 \(chunk.objectID)：\(state)")
                    }
                }
            }
        }
    }

    private static func requireUnblocked(_ snapshotID: String, in store: CloudObjectStoreV3) async throws {
        if try await store.blockedSnapshotIDs().contains(snapshotID) {
            throw CodeTimeError.gcUnsafe(reason: "版本 \(snapshotID) 正在 GC 清理计划中")
        }
    }

    /// All committed versions for one project, newest first.
    public static func snapshots(
        root: URL,
        deviceID: String,
        projectID: UUID,
        masterKey: Data,
        keyMode: RepositoryKeyMode = .generated,
        access: any CloudFileAccess = LocalFileAccess()
    ) async throws -> [SnapshotCommit] {
        let store = CloudObjectStoreV3(
            root: root, deviceID: deviceID, masterKey: masterKey, keyMode: keyMode, access: access
        )
        return try await store.strictCommits(projectID: projectID)
            .sorted { $0.committedAt > $1.committedAt }
    }
}
