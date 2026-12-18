import Foundation
import SharedModels

public struct CloudSnapshotPublishReport: Sendable, Equatable {
    public var publishedSnapshots: [String]
    public var pendingSnapshots: Int
    public var pendingUploads: Int
    public var pendingUploadBytes: Int64
    public var deferredReason: String?
    public var errors: [String]

    public init(
        publishedSnapshots: [String] = [],
        pendingSnapshots: Int = 0,
        pendingUploads: Int = 0,
        pendingUploadBytes: Int64 = 0,
        deferredReason: String? = nil,
        errors: [String] = []
    ) {
        self.publishedSnapshots = publishedSnapshots
        self.pendingSnapshots = pendingSnapshots
        self.pendingUploads = pendingUploads
        self.pendingUploadBytes = pendingUploadBytes
        self.deferredReason = deferredReason
        self.errors = errors
    }

    public var hasPendingWork: Bool {
        pendingSnapshots > 0 || pendingUploads > 0
    }
}

/// Independent cloud publication phase. It never scans or modifies the source
/// project. All encrypted payloads already live in the upload journal; this type
/// drains them, uploads the retained directory tree, verifies every reference and
/// only then writes Manifest and Commit.
public struct CloudSnapshotPublisher: Sendable {
    /// How many node writes may be awaiting provider confirmation at once.
    /// Enough to hide iCloud latency without flooding its upload queue.
    private static let nodeWriteConcurrency = 8
    /// Entries per node pack. 512 small nodes keeps a pack near a few MB while
    /// still cutting the item count by three orders of magnitude.
    private static let nodePackEntryLimit = 512
    /// Size guard for unusually large directories in one pack.
    private static let nodePackByteLimit = 6 * 1024 * 1024
    /// FileProvider metadata reads are synchronous XPC calls. A small window
    /// is enough to amortize latency without overwhelming the provider.
    private static let referenceCheckConcurrency = 2
    /// Reuse a provider confirmation from the companion scan for this window.
    /// GC has a minimum one-day grace period; older receipts force a recheck.
    private static let durableReceiptMaxAge: TimeInterval = 15 * 60

    private let queue: UploadQueue
    private let sink: any CloudObjectSink
    private let source: any CloudObjectSource
    private let index: any CloudSnapshotIndex & CloudPublishIntentIndex
    private let clock: @Sendable () -> Date
    private let onPublished:
        @Sendable (CloudPublishIntentV3) async -> Void

    public init(
        queue: UploadQueue,
        sink: any CloudObjectSink,
        source: any CloudObjectSource,
        index: any CloudSnapshotIndex & CloudPublishIntentIndex,
        onPublished: @escaping @Sendable (CloudPublishIntentV3) async -> Void,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.queue = queue
        self.sink = sink
        self.source = source
        self.index = index
        self.clock = clock
        self.onPublished = onPublished
    }

    public func publishPending(
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async -> CloudSnapshotPublishReport {
        var report = CloudSnapshotPublishReport()
        let drain = await queue.resumePending(isCancelled: isCancelled)
        let spool = await queue.status()
        report.pendingUploads = spool.pendingTasks
        report.pendingUploadBytes = spool.pendingBytes
        if spool.pendingTasks > 0 || drain.failed > 0 {
            report.deferredReason =
                "iCloud 仍在后台接收加密对象（\(spool.pendingTasks) 个任务，"
                + "\(CodeTimeFormat.bytes(spool.pendingBytes))）"
            return report
        }
        guard !isCancelled() else {
            report.deferredReason = "云端发布已暂停"
            return report
        }

        let intents: [CloudPublishIntentV3]
        do {
            intents = try await index.pendingCloudPublishes(limit: 32)
        } catch {
            report.errors.append("读取后台发布队列失败：\(error.localizedDescription)")
            return report
        }

        for intent in intents {
            if isCancelled() {
                report.deferredReason = "云端发布已暂停"
                break
            }
            do {
                let published = try await publish(
                    intent,
                    isCancelled: isCancelled
                )
                if published {
                    report.publishedSnapshots.append(intent.snapshotID)
                    await onPublished(intent)
                }
            } catch let error as CloudSnapshotPublisherDeferred {
                report.deferredReason = error.detail
                break
            } catch is CancellationError {
                report.deferredReason = "云端发布已暂停"
                break
            } catch {
                report.errors.append(
                    "快照 \(intent.snapshotID) 云端发布暂缓：\(error.localizedDescription)"
                )
                break
            }
        }

        let remainingUploads = await queue.status()
        report.pendingUploads = remainingUploads.pendingTasks
        report.pendingUploadBytes = remainingUploads.pendingBytes
        do {
            report.pendingSnapshots = try await index.pendingCloudPublishes(limit: 1000).count
        } catch {
            report.errors.append("统计后台发布队列失败：\(error.localizedDescription)")
        }
        return report
    }

    private func publish(
        _ queuedIntent: CloudPublishIntentV3,
        isCancelled: @Sendable () -> Bool
    ) async throws -> Bool {
        var intent = queuedIntent
        if let existing = try? await source.readCommit(
            projectID: intent.projectID,
            snapshotID: intent.snapshotID
        ), existing == intent.commit {
            try await markCommitted(intent, manifestHash: intent.manifestPayloadHash)
            return true
        }
        let staging: ProjectScanStaging
        do {
            staging = try ProjectScanStaging(
                existingPersistentDirectory: URL(
                    fileURLWithPath: intent.stagingDirectoryPath,
                    isDirectory: true
                )
            )
        } catch {
            throw CloudSnapshotPublisherDeferred(
                detail: "本地发布元数据暂时不可读，稍后重试：\(error.localizedDescription)"
            )
        }
        if intent.localIndexImported != true {
            try await importLocalIndexIfNeeded(intent, staging: staging)
            intent.localIndexImported = true
            try await index.enqueueCloudPublish(intent)
        }

        if let existing = try? await source.readCommit(
            projectID: intent.projectID,
            snapshotID: intent.snapshotID
        ), existing == intent.commit {
            try await markCommitted(intent, manifestHash: intent.manifestPayloadHash)
            staging.discardWhenClosed()
            return true
        }

        // Upload the complete directory tree only after every data object is
        // confirmed. A node is metadata, but a Commit referencing a provider-
        // pending node would still be unsafe.
        var cursor: ProjectScanStaging.Directory?
        var observedRootNodeID: String?
        // A node write is not a local file write: `putNode` waits for the
        // provider to confirm the upload (two consecutive observations, 0.3s
        // polls), then re-reads it to check the hash and releases the local copy.
        // That is ~10s of provider latency per directory, so a project with
        // thousands of directories took most of a day when written one at a
        // time. The nodes are content addressed and independent, so a bounded
        // pool runs several confirmations concurrently.
        let sink = self.sink
        // A pack turns several directory nodes into one cloud item. iCloud
        // confirms a 2 KB node no faster than a 6 MB pack, so a project with
        // thousands of directories is the difference between minutes and days.
        // Sinks that cannot pack fall back to one item per node.
        let canPack = await sink.nodePackingAvailable()
        if canPack {
            var buffer: [DirectoryNode] = []
            var bufferBytes = 0
            func flush() async throws {
                guard !buffer.isEmpty else { return }
                _ = try await sink.putNodesAsPack(buffer)
                buffer.removeAll(keepingCapacity: true)
                bufferBytes = 0
            }
            while let directory = try staging.nextDirectory(after: cursor) {
                if isCancelled() { throw CancellationError() }
                cursor = directory
                let node = DirectoryNode(
                    path: directory.path,
                    files: try staging.files(in: directory),
                    directories: try staging.childEntries(in: directory),
                    mode: directory.metadata?.mode,
                    modifiedAt: directory.metadata?.modifiedAt
                ).withComputedID()
                try ProjectScanStaging.checkFinalDirectoryBudget(node)
                if directory.path.isEmpty {
                    observedRootNodeID = node.nodeID
                }
                buffer.append(node)
                bufferBytes += node.files.count + node.directories.count + 256
                if buffer.count >= Self.nodePackEntryLimit
                    || bufferBytes >= Self.nodePackByteLimit {
                    try await flush()
                }
            }
            try await flush()
        } else {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                while let directory = try staging.nextDirectory(after: cursor) {
                    if isCancelled() { throw CancellationError() }
                    cursor = directory
                    let node = DirectoryNode(
                        path: directory.path,
                        files: try staging.files(in: directory),
                        directories: try staging.childEntries(in: directory),
                        mode: directory.metadata?.mode,
                        modifiedAt: directory.metadata?.modifiedAt
                    ).withComputedID()
                    try ProjectScanStaging.checkFinalDirectoryBudget(node)
                    if directory.path.isEmpty {
                        observedRootNodeID = node.nodeID
                    }
                    group.addTask { _ = try await sink.putNode(node) }
                    inFlight += 1
                    if inFlight >= Self.nodeWriteConcurrency {
                        try await group.next()
                        inFlight -= 1
                    }
                }
                try await group.waitForAll()
            }
        }
        guard observedRootNodeID == intent.rootNodeID else {
            throw CloudSnapshotPublisherDeferred(
                detail: "本地发布元数据与根节点不一致，已停止发布"
            )
        }

        try await assertAllReferencesDurable(
            staging,
            isCancelled: isCancelled
        )
        if isCancelled() { throw CancellationError() }

        let manifestHash = try await sink.putManifest(
            intent.sealedManifest,
            projectID: intent.projectID,
            snapshotID: intent.snapshotID
        )
        guard manifestHash == intent.manifestPayloadHash else {
            throw CloudSnapshotPublisherDeferred(
                detail: "Manifest 哈希与本地发布意图不一致"
            )
        }
        try await index.updateSnapshot(
            intent.snapshotID,
            uploadState: .uploaded,
            commitState: .pending,
            manifestPayloadHash: manifestHash
        )
        if isCancelled() { throw CancellationError() }

        try await sink.putCommit(intent.commit)
        let committed = SnapshotRecordV3(
            snapshotID: intent.snapshotID,
            projectID: intent.projectID,
            parentSnapshotID: intent.parentSnapshotID,
            createdAt: intent.createdAt,
            rootNodeID: intent.rootNodeID,
            fileCount: intent.fileCount,
            totalBytes: intent.totalBytes,
            uploadState: .uploaded,
            commitState: .committed,
            manifestPayloadHash: manifestHash
        )
        try await index.upsertSnapshot(committed)
        try await index.removeCloudPublish(intent.snapshotID)
        staging.discardWhenClosed()
        return true
    }

    private func importLocalIndexIfNeeded(
        _ intent: CloudPublishIntentV3,
        staging: ProjectScanStaging
    ) async throws {
        let pending = SnapshotRecordV3(
            snapshotID: intent.snapshotID,
            projectID: intent.projectID,
            parentSnapshotID: intent.parentSnapshotID,
            createdAt: intent.createdAt,
            rootNodeID: intent.rootNodeID,
            fileCount: intent.fileCount,
            totalBytes: intent.totalBytes,
            uploadState: .uploading,
            commitState: .pending
        )
        do {
            try await index.importPreparedIndex(
                pending,
                from: staging.databaseURL
            )
        } catch {
            throw CloudSnapshotPublisherDeferred(
                detail: "本地恢复索引暂时不可导入，稍后重试：\(error.localizedDescription)"
            )
        }
    }

    private func markCommitted(
        _ intent: CloudPublishIntentV3,
        manifestHash: String
    ) async throws {
        let committed = SnapshotRecordV3(
            snapshotID: intent.snapshotID,
            projectID: intent.projectID,
            parentSnapshotID: intent.parentSnapshotID,
            createdAt: intent.createdAt,
            rootNodeID: intent.rootNodeID,
            fileCount: intent.fileCount,
            totalBytes: intent.totalBytes,
            uploadState: .uploaded,
            commitState: .committed,
            manifestPayloadHash: manifestHash
        )
        try await index.upsertSnapshot(committed)
        try await index.removeCloudPublish(intent.snapshotID)
    }

    private func assertAllReferencesDurable(
        _ staging: ProjectScanStaging,
        isCancelled: @Sendable () -> Bool
    ) async throws {
        let checkedAt = clock()
        let cutoff = checkedAt.addingTimeInterval(-Self.durableReceiptMaxAge)
        let sink = self.sink
        var cursor = ""
        while true {
            if isCancelled() { throw CancellationError() }
            let locations = try staging.locationPage(after: cursor, limit: 512)
            guard let last = locations.last else { return }
            cursor = last.key
            let pending = try locations.filter { location in
                let isFresh = try staging.isDurablyVerified(location.key, notBefore: cutoff)
                return !isFresh
            }
            guard !pending.isEmpty else { continue }

            // Every reference is a provider round trip. References freshly
            // confirmed by the reuse preflight skip this second sweep; newly
            // staged objects still must be confirmed here before Commit.
            try await withThrowingTaskGroup(of: String.self) { group in
                var next = 0
                func enqueue() {
                    guard !isCancelled(), next < pending.count else { return }
                    let location = pending[next]
                    next += 1
                    let kind = location.kind
                    let id = location.id
                    let key = location.key
                    group.addTask {
                        try await Self.requireDurable(kind: kind, id: id, sink: sink)
                        return key
                    }
                }
                for _ in 0..<min(Self.referenceCheckConcurrency, pending.count) {
                    enqueue()
                }
                while let key = try await group.next() {
                    try staging.markDurableLocations([key], at: checkedAt)
                    enqueue()
                }
            }
        }
    }

    /// Throws `CloudSnapshotPublisherDeferred` unless the provider holds the
    /// referenced object or pack.
    private static func requireDurable(
        kind: String,
        id: String,
        sink: any CloudObjectSink
    ) async throws {
        let state: CloudObjectState
        if kind == UploadQueue.packKind {
            state = try await sink.packState(id)
        } else {
            state = try await sink.objectState(id)
        }
        switch state {
        case .uploaded, .verified, .packed:
            return
        case .uploading, .staged, .localDurable:
            throw CloudSnapshotPublisherDeferred(
                detail: "iCloud 仍在后台处理数据（\(kind):\(id.prefix(8))）"
            )
        case .absent:
            throw CloudSnapshotPublisherDeferred(
                detail: "Provider 尚未确认 \(kind) 对象，本地 spool 已保留"
            )
        case .failed(let detail):
            throw CloudSnapshotPublisherDeferred(
                detail: "Provider 暂未完成上传，稍后重试：\(detail)"
            )
        case .inaccessible(let detail):
            throw CloudSnapshotPublisherDeferred(
                detail: "暂时无法读取 Provider 状态，稍后重试：\(detail)"
            )
        }
    }
}

private struct CloudSnapshotPublisherDeferred: Error {
    let detail: String
}
