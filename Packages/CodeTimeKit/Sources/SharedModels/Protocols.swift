import Foundation

/// A snapshot-creation and restore engine. Implementations must not modify user files
/// except inside `restore`, and writes are always explicit.
public protocol BackupEngine: Sendable {
    func ensureRepository() async throws

    func createSnapshot(
        project: Project,
        policy: BackupPolicy,
        trigger: BackupTrigger
    ) async throws -> Snapshot

    func listSnapshots(project: Project) async throws -> [Snapshot]

    func listDirectory(snapshotID: String, path: String) async throws -> [FileEntry]

    func readFile(snapshotID: String, path: String, maxBytes: Int) async throws -> Data

    func restore(
        snapshotID: String,
        path: String?,
        destination: URL,
        overwrite: Bool
    ) async throws

    func diff(from snapshotA: String, to snapshotB: String) async throws -> SnapshotDiff

    func verify(snapshotID: String) async throws -> VerificationResult
}

/// Cloud mirror abstraction. Generations are only visible once fully uploaded and
/// their manifest has been published.
public protocol CloudStore: Sendable {
    func publish(
        repositoryId: UUID,
        generation: CloudGeneration
    ) async throws

    func listGenerations(
        repositoryId: UUID
    ) async throws -> [CloudGeneration]

    func restoreRepository(
        generationId: UUID,
        destination: URL
    ) async throws

    func verifyGeneration(_ generationId: UUID) async throws -> VerificationResult

    func storageSummary(repositoryId: UUID) async throws -> CloudStorageSummary

    func cleanup(
        repositoryId: UUID,
        gracePeriod: TimeInterval,
        minimumGenerations: Int
    ) async throws -> CloudCleanupReport
}

public struct CloudCleanupReport: Codable, Hashable, Sendable {
    public var deletedObjects: Int
    public var freedBytes: Int64
    public var retainedGenerations: Int
    public var skippedReason: String?
    /// CT-105: objects that WOULD be deleted. Populated even when physical
    /// deletion is disabled, so the UI can show a safe cleanup preview.
    public var plannedDeletes: Int
    /// Generations that would be retired (tombstoned) by a full GC run.
    public var plannedGenerationDeletes: Int

    public init(
        deletedObjects: Int = 0,
        freedBytes: Int64 = 0,
        retainedGenerations: Int = 0,
        skippedReason: String? = nil,
        plannedDeletes: Int = 0,
        plannedGenerationDeletes: Int = 0
    ) {
        self.deletedObjects = deletedObjects
        self.freedBytes = freedBytes
        self.retainedGenerations = retainedGenerations
        self.skippedReason = skippedReason
        self.plannedDeletes = plannedDeletes
        self.plannedGenerationDeletes = plannedGenerationDeletes
    }
}

public protocol CloudUploadTracking: Sendable {
    /// Wait until the file has been confirmed as uploaded by the storage provider.
    func waitForUpload(_ url: URL, timeout: TimeInterval) async throws
}

public protocol MasterKeyProviding: Sendable {
    func masterKey() throws -> Data
}

public protocol RepositoryPasswordProviding: Sendable {
    func repositoryPassword() throws -> String
}

public protocol ActivityLogging: Sendable {
    func log(_ event: ActivityEvent) async
}

public protocol GitCapturing: Sendable {
    func capture(repositoryPath: String) -> GitMetadata?
}

public struct VerificationReport: Codable, Hashable, Sendable {
    public var errorCount: Int
    public var details: String
    public var bytesChecked: Int64

    public init(errorCount: Int = 0, details: String = "", bytesChecked: Int64 = 0) {
        self.errorCount = errorCount
        self.details = details
        self.bytesChecked = bytesChecked
    }
}

// MARK: - Cloud Format v3 seams

/// Where v3 objects, nodes, manifests and commit markers go. Implemented by
/// `CloudObjectStoreV3` on the real container and by an in-memory double in tests.
public protocol CloudObjectSink: Sendable {
    func hasObject(_ objectID: String) async throws -> Bool
    /// Whether this sink publishes directory nodes in packs. Packs turn
    /// thousands of tiny iCloud items into a handful of larger ones, which is
    /// the difference between minutes and days on a project with many
    /// directories.
    func nodePackingAvailable() async -> Bool
    /// Publishes several nodes as one cloud item; nil when unsupported.
    func putNodesAsPack(_ nodes: [DirectoryNode]) async throws -> String?
    @discardableResult
    func putObject(_ payload: Data, objectID: String) async throws -> Bool
    @discardableResult
    func putNode(_ node: DirectoryNode) async throws -> Bool
    /// Immutable pack of already-encrypted objects (see ObjectPackFormat).
    @discardableResult
    func putPack(_ payload: Data, packID: String) async throws -> Bool
    func hasPack(_ packID: String) async throws -> Bool
    /// Explicit lifecycle. These are requirements (not only extension helpers) so
    /// a store's authoritative implementation is used through `any CloudObjectSink`.
    func objectState(_ objectID: String) async throws -> CloudObjectState
    func ensureObjectReady(
        _ objectID: String,
        payload: Data,
        storedSize: Int
    ) async throws -> StoredObjectLocation
    func packState(_ packID: String) async throws -> CloudObjectState
    /// Returns the SHA-256 of the stored payload; the commit marker binds to it.
    func putManifest(_ payload: Data, projectID: UUID, snapshotID: String) async throws -> String
    /// Must only succeed when the manifest exists and still matches its hash.
    func putCommit(_ commit: SnapshotCommit) async throws
}

extension CloudObjectSink {
    /// Sinks that do not implement packing fall back to one item per node.
    public func nodePackingAvailable() async -> Bool { false }
    public func putNodesAsPack(_ nodes: [DirectoryNode]) async throws -> String? { nil }
}

/// Production write seam used by the first phase of a backup. The encrypted
/// object is staged in a durable local queue and may be captured by the engine's
/// tree without waiting for the iCloud Provider to confirm it. Publication of a
/// Commit still requires the independent background publisher to confirm every
/// referenced object and node.
public protocol DeferredCloudPublishSink: Sendable {
    /// Local-mirror and test queues can keep the synchronous compatibility path.
    /// Only a real iCloud-backed production queue opts into background publication.
    func isDeferredCloudPublishEnabled() async -> Bool
    /// A snapshot-specific directory whose scan database survives the local build
    /// and is consumed when the cloud publisher runs.
    func cloudPublishStagingDirectory(snapshotID: String) async throws -> URL
    func stageObjectForPublish(
        _ objectID: String,
        payload: Data,
        storedSize: Int
    ) async throws -> StoredObjectLocation
    @discardableResult
    func stagePackForPublish(_ payload: Data, packID: String) async throws -> Bool
}

/// A provider-backed store can place bytes into the iCloud upload queue without
/// waiting for confirmation. The upload journal retains the exact encrypted
/// copy until a later status sweep confirms that iCloud accepted it.
public protocol CloudObjectSubmitting: Sendable {
    @discardableResult
    func submitObject(_ payload: Data, objectID: String) async throws -> Bool
    @discardableResult
    func submitPack(_ payload: Data, packID: String) async throws -> Bool
}

/// Optional strict content validation for objects/packs being reused by a new
/// snapshot. State probes alone prove existence, not that the bytes are intact.
public protocol RemoteReuseValidating: Sendable {
    func validateReusableObject(_ objectID: String) async throws
    func validateReusablePack(_ packID: String) async throws
}

/// Opaque identity and revision of the bytes at an immutable cloud location.
public protocol RemoteReuseRevisionProviding: Sendable {
    func reuseRevision(_ id: String, isPack: Bool) -> String?
    /// Reads bytes and observes their version while the local copy is available.
    /// Returning nil lets stores without a coordinated read use the normal read path.
    func readWithReuseRevision(_ id: String, isPack: Bool) async throws -> (payload: Data, revision: String?)?
    /// Stable, repository-scoped receipt key when the provider has no local revision.
    func reuseContentReceiptKey(_ id: String, isPack: Bool) -> String?
}

extension RemoteReuseRevisionProviding {
    public func reuseContentReceiptKey(_ id: String, isPack: Bool) -> String? { nil }
    public func readWithReuseRevision(
        _ id: String, isPack: Bool
    ) async throws -> (payload: Data, revision: String?)? { nil }
}

public protocol RemoteReuseVerificationIndex: Sendable {
    func lastReuseVerification(_ revision: String) async throws -> Date?
    func recordReuseVerification(_ revision: String, at: Date) async throws
    func removeReuseVerification(_ revision: String) async throws
}

/// The rebuildable local index the engine consults before doing work.
public protocol CloudSnapshotIndex: Sendable {
    func fileNodes(projectID: UUID) async throws -> [FileNode]
    /// Current files ordered by binary UTF-8 path. `after` is the last path of
    /// the preceding page and is excluded from the next page.
    func fileNodes(projectID: UUID, after path: String?, limit: Int) async throws -> [FileNode]
    func replaceFileIndex(projectID: UUID, files: [FileNode], snapshotID: String) async throws
    func knownObjectIDs(_ objectIDs: [String]) async throws -> Set<String>
    /// Full records for known chunks. A packed chunk must be reused through its
    /// pack reference — the object does not exist as a standalone cloud item.
    func knownChunks(_ objectIDs: [String]) async throws -> [String: ChunkRecordV3]
    func upsertChunks(_ chunks: [ChunkRecordV3]) async throws
    /// A chunk is marked verified only after a real remote download/decrypt.
    func markChunkVerified(_ objectID: String, at: Date) async throws
    func upsertSnapshot(_ record: SnapshotRecordV3) async throws
    func updateSnapshot(
        _ snapshotID: String,
        uploadState: SnapshotUploadState?,
        commitState: SnapshotCommitState?,
        manifestPayloadHash: String?
    ) async throws
    func snapshotRecords(projectID: UUID, limit: Int) async throws -> [SnapshotRecordV3]
    func enqueueUploads(_ uploads: [PendingUploadV3]) async throws
    func removeUpload(_ taskID: String) async throws
    /// Durable upload journal: everything still owed to the cloud, including
    /// tasks that failed or were interrupted mid-upload.
    func pendingUploads(state: UploadTaskState?, limit: Int) async throws -> [PendingUploadV3]
    /// Stable cursor pagination. Recovery must not stop at the first 10k tasks.
    func pendingUploads(
        after cursor: UploadTaskCursor?,
        state: UploadTaskState?,
        limit: Int
    ) async throws -> [PendingUploadV3]
    func uploadTask(_ taskID: String) async throws -> PendingUploadV3?
    func updateUploadState(_ taskID: String, state: UploadTaskState, bumpRetry: Bool) async throws
    func pendingUploadBytes() async throws -> Int64
    /// Snapshots that are still publishing. GC must abort while any exists.
    func inFlightSnapshotCount() async throws -> Int
}

/// Production indexes can import a committed backup's staged files and chunks
/// without materializing them in the backup process. The source is owned by
/// the backup run and remains available until this call returns.
public protocol StagedSnapshotIndex: CloudSnapshotIndex {
    func importCommittedIndex(_ record: SnapshotRecordV3, from stagingDatabase: URL) async throws
}

/// Persists the local-to-cloud publication handoff. This is deliberately
/// separate from the committed snapshot index so an unconfirmed local build is
/// never mistaken for a recoverable cloud version.
public protocol CloudPublishIntentIndex: Sendable {
    func enqueueCloudPublish(_ intent: CloudPublishIntentV3) async throws
    func pendingCloudPublishes(limit: Int) async throws -> [CloudPublishIntentV3]
    func removeCloudPublish(_ snapshotID: String) async throws
    /// Imports the staged file/chunk index without requiring a Commit marker.
    func importPreparedIndex(_ record: SnapshotRecordV3, from stagingDatabase: URL) async throws
}

public struct UploadTaskCursor: Sendable, Equatable {
    public var createdAt: Date
    public var taskID: String

    public init(createdAt: Date, taskID: String) {
        self.createdAt = createdAt
        self.taskID = taskID
    }

    public init(_ upload: PendingUploadV3) {
        self.createdAt = upload.createdAt
        self.taskID = upload.taskID
    }
}

public extension CloudSnapshotIndex {
    /// Fallback for small indexes. SQLite overrides this with a keyset query.
    func fileNodes(projectID: UUID, after path: String?, limit: Int) async throws -> [FileNode] {
        guard limit > 0 else { return [] }
        let files = try await fileNodes(projectID: projectID)
        let ordered = files.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        guard let path else { return Array(ordered.prefix(limit)) }
        return Array(ordered.lazy.filter { path.utf8.lexicographicallyPrecedes($0.path.utf8) }.prefix(limit))
    }

    /// Generic fallback for small/test indexes. Production SQLite overrides this
    /// with a true (created_at, task_id) cursor query.
    func pendingUploads(
        after cursor: UploadTaskCursor?,
        state: UploadTaskState?,
        limit: Int
    ) async throws -> [PendingUploadV3] {
        let page = try await pendingUploads(state: state, limit: limit)
        guard let cursor else { return page }
        return page.filter {
            $0.createdAt > cursor.createdAt
                || ($0.createdAt == cursor.createdAt && $0.taskID > cursor.taskID)
        }
    }
}

/// Read side of Cloud Format v3, used by restore and verification.
public protocol CloudObjectSource: Sendable {
    func readObject(_ objectID: String) async throws -> Data
    func readPack(_ packID: String) async throws -> Data
    /// Strict optional read: `nil` means the object is definitively absent.
    /// Inaccessible/corrupt data throws instead of being reported as missing.
    func readObjectIfPresent(_ objectID: String) async throws -> Data?
    func readPackIfPresent(_ packID: String) async throws -> Data?
    func readNode(_ nodeID: String) async throws -> DirectoryNode
    func readManifestPayload(projectID: UUID, snapshotID: String) async throws -> Data
    func readCommit(projectID: UUID, snapshotID: String) async throws -> SnapshotCommit?
    func commits(projectID: UUID) async throws -> [SnapshotCommit]
}

/// Small bounded cache for decrypted chunks during restore.
public protocol RestoreObjectCache: Sendable {
    func cachedChunk(objectID: String) async throws -> Data?
    func storeChunk(objectID: String, data: Data) async throws
    func finishRestore() async
}

extension RestoreObjectCache {
    public func finishRestore() async {}
}

/// Cache bookkeeping for the bounded download cache.
public protocol ChunkCacheIndex: Sendable {
    func cacheEntry(_ key: String) async throws -> CacheEntryV3?
    func upsertCacheEntry(_ entry: CacheEntryV3) async throws
    func cacheEntries(pinned: Bool?, after: CacheEntryV3?, limit: Int) async throws -> [CacheEntryV3]
    func pinnedCacheEntryCount() async throws -> Int
    func removeCacheEntry(_ key: String) async throws
    func cacheBytes() async throws -> Int64
}

/// Optional durable backoff metadata for pending uploads. Implementations that do
/// not provide it still work; retries then have no persisted delay (tests).
public protocol UploadBackoffIndexing: Sendable {
    func updateUploadBackoff(
        _ taskID: String,
        state: UploadTaskState,
        bumpRetry: Bool,
        nextAttemptAt: Date?
    ) async throws
}

/// Cache of versions discovered in remote commit markers, including versions
/// written by other devices. It can be deleted and rebuilt at any time; it never
/// decides whether a snapshot exists in the cloud.
public protocol RemoteSnapshotIndexing: Sendable {
    func upsertRemoteSnapshots(_ records: [RemoteSnapshotRecord]) async throws
    func remoteSnapshots(projectID: UUID, limit: Int) async throws -> [RemoteSnapshotRecord]
    func markRemoteSnapshotVerified(_ snapshotID: String, at: Date) async throws
    func removeRemoteSnapshot(_ snapshotID: String) async throws
}

/// Migration journal seam (lives here so Persistence can conform without
/// depending on the engine).
public protocol MigrationJournaling: Sendable {
    func appendMigrationEvent(_ entry: MigrationJournalEntryV3) async throws
    func latestMigrationPhase() async throws -> String?
    /// Stable per-project migration record, persisted before any work starts.
    func upsertMigrationRecord(_ record: MigrationRecordV3) async throws
    func migrationRecord(projectID: UUID) async throws -> MigrationRecordV3?
    func migrationRecords(limit: Int) async throws -> [MigrationRecordV3]
}

/// Enumerable, deletable view of Cloud Format v3 used only by garbage
/// collection. Kept separate from `CloudObjectSource` so a reader cannot delete.
extension CloudGarbageCollectible {
    /// Stores without node packs report none: every node is a file.
    public func strictNodePackIDs() async throws -> [String] { [] }
    public func packedNodeIDs() async throws -> [String] { [] }
    public func readNodePack(_ packID: String) async throws -> Data {
        throw CodeTimeError.repositoryUnavailable("节点 Pack 不可读：\(packID)")
    }
    public func deleteNodePack(_ packID: String) async throws {}
}

public protocol CloudGarbageCollectible: CloudObjectSource {
    // Strict enumeration. A missing directory may be an empty namespace, but an
    // unreadable one must throw; GC never treats an I/O failure as "no data".
    func strictProjectIDs() async throws -> [UUID]
    func strictCommits(projectID: UUID) async throws -> [SnapshotCommit]
    func strictStandaloneObjectIDs() async throws -> [String]
    func strictPackIDs() async throws -> [String]
    func strictNodeIDs() async throws -> [String]
    /// Directory nodes are also stored in packs. GC must see them, or a packed
    /// snapshot looks like it is missing its whole tree.
    func strictNodePackIDs() async throws -> [String]
    func readNodePack(_ packID: String) async throws -> Data
    func packedNodeIDs() async throws -> [String]
    func strictTombstonePayloads() async throws -> [Data]

    func deleteObject(_ objectID: String) async throws
    func deletePack(_ packID: String) async throws
    func deleteNode(_ nodeID: String) async throws
    func deleteNodePack(_ packID: String) async throws
    func deleteManifest(projectID: UUID, snapshotID: String) async throws
    func deleteCommit(projectID: UUID, snapshotID: String) async throws
    func putTombstone(_ payload: Data, id: String) async throws
    func deleteTombstone(id: String) async throws

    // GC Epoch / device confirmation. Same-device records are written by this
    // process; acknowledgements for other devices are only ever written by those
    // devices. iCloud is not used as an atomic CAS lock.
    func deviceRecordsStrict() async throws -> [GCDeviceRecord]
    func writeDeviceRecord(_ record: GCDeviceRecord) async throws
    func writeEpoch(_ epoch: GCEpoch) async throws
    func epochsStrict() async throws -> [GCEpoch]
    func writeEpochAck(_ ack: GCEpochAck) async throws
    func epochAcks(epochID: String) async throws -> [String: Date]
    func writeHiddenEpochAck(epochID: String, deviceID: String, at: Date) async throws
    func hiddenEpochAcks(epochID: String) async throws -> [String: Date]
    /// Durable per-device restore barrier. A device with an active barrier must
    /// refuse to restore any of the candidate snapshots.
    func writeDeviceBarrier(_ barrier: GCDeviceBarrier) async throws
    func deviceBarrier(epochID: String, deviceID: String) async throws -> GCDeviceBarrier?
    func deviceBarriers(epochID: String) async throws -> [GCDeviceBarrier]
    func deleteDeviceBarrier(epochID: String, deviceID: String) async throws
    /// All snapshot IDs currently blocked by a prepared/observed barrier.
    func blockedSnapshotIDs() async throws -> Set<String>

    /// Moves a commit marker out of the readable namespace without destroying it.
    func hideCommit(projectID: UUID, snapshotID: String, epochID: String) async throws
    func hiddenCommitIDs(epochID: String) async throws -> [String]
    func deleteHiddenCommit(projectID: UUID, snapshotID: String, epochID: String) async throws
}
