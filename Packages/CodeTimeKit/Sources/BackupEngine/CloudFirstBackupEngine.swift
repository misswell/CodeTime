import Foundation
import CryptoKit
import SharedModels
import CodeTimeSecurity

public enum CloudFirstEngineError: LocalizedError, Sendable, Equatable {
    case scanIncomplete(reason: String, paths: [String])
    case unstableFile(path: String, attempts: Int)
    case fileReadFailed(path: String, detail: String)
    case uploadFailed(path: String, detail: String)
    case spoolFull(pendingBytes: Int64, limitBytes: Int64)
    /// The startup disk has no room left after the reserve. Separate from
    /// `spoolFull` because the fix is "free up space", not "wait for iCloud".
    case diskSpaceExhausted(freeBytes: Int64, reserveBytes: Int64)
    case referenceNotDurable(objectID: String, detail: String)
    case directoryMetadataLimit(path: String, entries: Int, bytes: Int64)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .scanIncomplete(let reason, let paths):
            return "项目扫描未完成：\(reason)（\(paths.prefix(3).joined(separator: "、"))）"
        case .unstableFile(let path, let attempts):
            return "文件在备份读取期间持续变化，已尝试 \(attempts) 次：\(path)"
        case .fileReadFailed(let path, let detail):
            return "无法读取项目文件 \(path)：\(detail)"
        case .uploadFailed(let path, let detail):
            return "项目文件 \(path) 的备份数据上传失败：\(detail)"
        case .spoolFull(let pending, let limit):
            return "待上传数据达到上限（\(CodeTimeFormat.bytes(pending)) / \(CodeTimeFormat.bytes(limit))）"
        case .diskSpaceExhausted(let free, let reserve):
            return "启动磁盘空间不足（可用 \(CodeTimeFormat.bytes(free))，保留 \(CodeTimeFormat.bytes(reserve))）"
        case .referenceNotDurable(let id, let detail):
            return "iCloud 尚未确认备份对象 \(id.prefix(8))：\(detail)"
        case .directoryMetadataLimit(let path, let entries, let bytes):
            return "目录 \(path) 超出备份格式上限（\(entries) 项，\(CodeTimeFormat.bytes(bytes))）"
        case .cancelled:
            return "备份已取消"
        }
    }

    public var diagnosticCode: String {
        switch self {
        case .scanIncomplete: return "ICLOUD_DIRECTORY_UNAVAILABLE"
        case .unstableFile, .fileReadFailed: return "ICLOUD_RESTORE_FAILED"
        case .uploadFailed: return "ICLOUD_UPLOAD_FAILED"
        case .spoolFull: return "ICLOUD_UPLOAD_TIMEOUT"
        case .diskSpaceExhausted: return "DISK_SPACE_LOW"
        case .referenceNotDurable: return "ICLOUD_UPLOAD_FAILED"
        case .directoryMetadataLimit: return "V3_DIRECTORY_METADATA_LIMIT"
        case .cancelled: return "ICLOUD_UPLOAD_TIMEOUT"
        }
    }
}

public struct BackupRunOptions: Sendable {
    public var chunker: ChunkerConfig
    /// Uploads in flight. 2 by default, 4 for a "balanced" profile.
    public var uploadConcurrency: Int
    /// Attempts for a file whose identity moves while it is being read.
    public var maxReadAttempts: Int
    /// Don't keep a stale source inventory across a long iCloud preflight.
    var sourceRefreshInterval: Duration = .seconds(30)
    /// Publish even when part of the tree could not be read. Default false: a
    /// snapshot that silently misses files is worse than a failed backup.
    public var allowIncompleteScan: Bool
    /// Pack encoded objects at or below this size into immutable packs instead of
    /// writing one iCloud item per chunk (CT-157). nil disables packing.
    public var packObjectsUpTo: Int?
    /// Re-read every file at least once per calendar day. Size+mtime reuse is a
    /// performance heuristic, never a guarantee; this is the periodic full
    /// content verification §7.2 requires.
    public var verifyUnchangedContentDaily: Bool
    public var phaseObserver: (@Sendable (BackupPhaseSample) -> Void)?
    public var scratchDatabaseObserver: (@Sendable (URL) -> Void)?
    public var packPayloadObserver: (@Sendable (Int) -> Void)?

    public init(
        chunker: ChunkerConfig = .default,
        uploadConcurrency: Int = 2,
        maxReadAttempts: Int = 3,
        allowIncompleteScan: Bool = false,
        packObjectsUpTo: Int? = 128 * 1024,
        verifyUnchangedContentDaily: Bool = true,
        phaseObserver: (@Sendable (BackupPhaseSample) -> Void)? = nil,
        scratchDatabaseObserver: (@Sendable (URL) -> Void)? = nil,
        packPayloadObserver: (@Sendable (Int) -> Void)? = nil
    ) {
        self.chunker = chunker
        self.uploadConcurrency = max(1, uploadConcurrency)
        self.maxReadAttempts = max(1, maxReadAttempts)
        self.allowIncompleteScan = allowIncompleteScan
        self.packObjectsUpTo = packObjectsUpTo
        self.verifyUnchangedContentDaily = verifyUnchangedContentDaily
        self.phaseObserver = phaseObserver
        self.scratchDatabaseObserver = scratchDatabaseObserver
        self.packPayloadObserver = packPayloadObserver
    }

    public static let `default` = BackupRunOptions()
}

public struct BackupPhaseSample: Sendable {
    public enum Phase: String, Sendable {
        case scan, reusePreflight, upload, merkle, verifyReferences, commitMarker, localIndex
    }

    public let phase: Phase
    public let temporaryIndexBytes: Int64
    public let peakPackPayloadBytes: Int
    public let filesScanned: Int
    public let filesCompleted: Int

    init(
        phase: Phase,
        temporaryIndexBytes: Int64,
        peakPackPayloadBytes: Int,
        filesScanned: Int = 0,
        filesCompleted: Int = 0
    ) {
        self.phase = phase
        self.temporaryIndexBytes = temporaryIndexBytes
        self.peakPackPayloadBytes = peakPackPayloadBytes
        self.filesScanned = filesScanned
        self.filesCompleted = filesCompleted
    }
}

public struct BackupRunReport: Sendable, Equatable {
    public var snapshotID: String
    public var parentSnapshotID: String?
    public var filesScanned: Int
    public var filesChanged: Int
    public var filesReused: Int
    public var filesRemoved: Int
    public var bytesRead: Int64
    public var bytesUploaded: Int64
    public var bytesDeduped: Int64
    public var objectsUploaded: Int
    public var objectsReused: Int
    public var nodesUploaded: Int
    public var packsUploaded: Int
    public var nodeCount: Int
    public var totalBytes: Int64
    public var excludedFileCount: Int
    public var excludedSize: Int64
    public var committed: Bool
    /// The local encrypted snapshot and its resumable publish intent are durable,
    /// while an independent publisher still has to confirm every cloud object and
    /// directory node before it may write the Commit marker.
    public var pendingCloudPublish: Bool
    public var manifestPayloadHash: String?
    /// Non-fatal notes (excluded content, allowed partial scans).
    public var notes: [String]

    public init(
        snapshotID: String,
        parentSnapshotID: String? = nil,
        filesScanned: Int = 0,
        filesChanged: Int = 0,
        filesReused: Int = 0,
        filesRemoved: Int = 0,
        bytesRead: Int64 = 0,
        bytesUploaded: Int64 = 0,
        bytesDeduped: Int64 = 0,
        objectsUploaded: Int = 0,
        objectsReused: Int = 0,
        nodesUploaded: Int = 0,
        packsUploaded: Int = 0,
        nodeCount: Int = 0,
        totalBytes: Int64 = 0,
        excludedFileCount: Int = 0,
        excludedSize: Int64 = 0,
        committed: Bool = false,
        pendingCloudPublish: Bool = false,
        manifestPayloadHash: String? = nil,
        notes: [String] = []
    ) {
        self.snapshotID = snapshotID
        self.parentSnapshotID = parentSnapshotID
        self.filesScanned = filesScanned
        self.filesChanged = filesChanged
        self.filesReused = filesReused
        self.filesRemoved = filesRemoved
        self.bytesRead = bytesRead
        self.bytesUploaded = bytesUploaded
        self.bytesDeduped = bytesDeduped
        self.objectsUploaded = objectsUploaded
        self.objectsReused = objectsReused
        self.nodesUploaded = nodesUploaded
        self.packsUploaded = packsUploaded
        self.nodeCount = nodeCount
        self.totalBytes = totalBytes
        self.excludedFileCount = excludedFileCount
        self.excludedSize = excludedSize
        self.committed = committed
        self.pendingCloudPublish = pendingCloudPublish
        self.manifestPayloadHash = manifestPayloadHash
        self.notes = notes
    }
}

/// Cloud-first backup engine for Cloud Format v3.
///
/// Streaming end to end: a file is chunked, encoded, deduplicated and uploaded
/// chunk by chunk, so peak memory is one chunk plus one encoded object — never
/// the file, never the project. Nothing is copied into a local repository; after
/// the commit marker is confirmed the only local state is the index plus any
/// uploads that have not been confirmed yet.
///
/// Publication is ordered and observable:
/// chunks → nodes → manifest (encrypted) → commit marker.
/// A version that did not reach its commit marker is invisible to readers.
public struct CloudFirstBackupEngine: Sendable {
    /// Synchronous FileProvider metadata calls are expensive and can block a
    /// worker thread. Keep this separate from content upload concurrency.
    private static let remoteMetadataConcurrency = 2
    /// A reference checked shortly before publication need not be queried
    /// again during the same backup run. GC has a minimum one-day grace period,
    /// and older receipts are always rechecked before Commit.
    private static let durableReceiptMaxAge: TimeInterval = 15 * 60

    private let keyRing: RepositoryKeyRing
    private var masterKey: Data { keyRing.current.masterKey }
    private var keyMode: RepositoryKeyMode { keyRing.mode }
    private let deviceID: String
    private let index: CloudSnapshotIndex
    private let sink: CloudObjectSink
    private let options: BackupRunOptions
    private let clock: @Sendable () -> Date

    public init(
        masterKey: Data,
        keyMode: RepositoryKeyMode = .generated,
        deviceID: String,
        index: CloudSnapshotIndex,
        sink: CloudObjectSink,
        options: BackupRunOptions = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            keyRing: RepositoryKeyRing(
                current: RepositoryKeyMaterial(mode: keyMode, masterKey: masterKey)
            ),
            deviceID: deviceID, index: index, sink: sink, options: options, clock: clock
        )
    }

    public init(
        keyRing: RepositoryKeyRing,
        deviceID: String,
        index: CloudSnapshotIndex,
        sink: CloudObjectSink,
        options: BackupRunOptions = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.keyRing = keyRing
        self.deviceID = deviceID
        self.index = index
        self.sink = sink
        self.options = options
        self.clock = clock
    }

    public func manifestContext(projectID: UUID, snapshotID: String) -> String {
        "v3:manifest:\(projectID.uuidString):\(snapshotID)"
    }

    // MARK: - Run

    public func run(
        projectID: UUID,
        root: URL,
        matcher: ExclusionMatcher,
        scanOptions: ScanOptions = .default,
        snapshotID: String = UUID().uuidString,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> BackupRunReport {
        if isCancelled() { throw CloudFirstEngineError.cancelled }

        options.phaseObserver?(BackupPhaseSample(
            phase: .scan,
            temporaryIndexBytes: 0,
            peakPackPayloadBytes: 0
        ))
        let deferredCandidate = sink as? any DeferredCloudPublishSink
        let deferredSink: (any DeferredCloudPublishSink)?
        if let deferredCandidate,
           await deferredCandidate.isDeferredCloudPublishEnabled() {
            deferredSink = deferredCandidate
        } else {
            deferredSink = nil
        }
        let persistentStagingDirectory: URL?
        if let deferredSink {
            persistentStagingDirectory = try await deferredSink
                .cloudPublishStagingDirectory(snapshotID: snapshotID)
        } else {
            persistentStagingDirectory = nil
        }
        let staging = try ProjectScanStaging(
            excluding: root,
            persistentDirectory: persistentStagingDirectory
        )
        options.scratchDatabaseObserver?(staging.databaseURL)
        let scanner = ProjectScanner(matcher: matcher, options: scanOptions)
        func checkedScan() throws -> ScanResult {
            let scan = try staging.scan(
                with: scanner, root: root, minimumChunkSize: options.chunker.minSize, isCancelled: isCancelled
            )
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            if !scan.isComplete && !options.allowIncompleteScan {
                throw CloudFirstEngineError.scanIncomplete(
                    reason: scan.truncatedReason ?? "项目扫描不完整",
                    paths: Array(scan.permissionErrors.prefix(20))
                )
            }
            try staging.checkScannedDirectoryBudgets()
            return scan
        }
        var scan = try checkedScan()
        let preflightStart = ContinuousClock.now
        options.phaseObserver?(BackupPhaseSample(
            phase: .scan,
            temporaryIndexBytes: staging.diskBytes,
            peakPackPayloadBytes: 0,
            filesScanned: staging.fileCount
        ))

        let parent = try await index
            .snapshotRecords(projectID: projectID, limit: 20)
            .first { $0.isCommitted }

        let encoder = ObjectEncoder(keyRing: keyRing)
        let batchSize = 512
        var previousPath: String?
        while true {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            let page = try await index.fileNodes(projectID: projectID, after: previousPath, limit: batchSize)
            guard let last = page.last else { break }
            previousPath = last.path
            try staging.requestChunks(in: page)
            if page.count < batchSize { break }
        }
        // A local SQLite row is not proof that the cloud object still exists.
        // Probe remote metadata before seeding the registry or reusing a file
        // node; a stale row must force a re-read/re-upload, never a snapshot that
        // references bytes iCloud no longer has.
        let registry = try ObjectRegistry(excluding: root)
        if let observeScratch = options.scratchDatabaseObserver, let url = await registry.databaseURL {
            observeScratch(url)
        }
        var lastObjectID = ""
        while true {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            let ids = try staging.requestedChunkPage(after: lastObjectID, limit: batchSize)
            guard let last = ids.last else { break }
            lastObjectID = last
            let chunks = try await index.knownChunks(ids)
            let readyIDs = try await verifiedRemoteObjectIDs(in: chunks, staging: staging)
            try await registry.seedConfirmed(chunks, readyIDs: readyIDs)
        }
        let observer = options.phaseObserver
        if let observer {
            observer(BackupPhaseSample(
                phase: .reusePreflight,
                temporaryIndexBytes: staging.diskBytes + (await registry.diskBytes),
                peakPackPayloadBytes: 0,
                filesScanned: staging.fileCount
            ))
        }
        // A Git index or editor file can be atomically replaced during cloud
        // verification. Refresh the inventory once, before staging any file.
        // Only the source scan expires. Keep the verified chunk registry.
        if preflightStart.duration(to: .now) >= options.sourceRefreshInterval {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            try staging.clearSourceInventory()
            scan = try checkedScan()
        }
        var report = BackupRunReport(
            snapshotID: snapshotID,
            parentSnapshotID: parent?.snapshotID,
            filesScanned: staging.fileCount,
            excludedFileCount: scan.excludedCount,
            excludedSize: scan.excludedBytes
        )

        var packBuffer = options.packObjectsUpTo.map {
            PackBuffer(
                threshold: $0,
                sink: sink,
                deferredSink: deferredSink,
                builder: ObjectPackBuilder(),
                registry: registry,
                keepUploadedLocations: false,
                payloadObserver: options.packPayloadObserver
            )
        }

        // Reuse: unchanged size+mtime lets the previous node's chunk list stand.
        // At least once per day every file is re-read (periodic full verification).
        let now = clock()
        let forceFullRead = options.verifyUnchangedContentDaily
            && parent.map { !Calendar.current.isDate($0.createdAt, inSameDayAs: now) } == true
        var history = FileIndexCursor(index: index, projectID: projectID, pageSize: batchSize)
        var previous = try await history.next()
        var lastScanPath: String?
        var filesCompleted = 0
        options.phaseObserver?(BackupPhaseSample(
            phase: .upload,
            temporaryIndexBytes: staging.diskBytes + (await registry.diskBytes),
            peakPackPayloadBytes: 0,
            filesScanned: staging.fileCount
        ))
        while true {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            let entries = try staging.entries(after: lastScanPath, limit: batchSize)
            guard let last = entries.last else { break }
            lastScanPath = last.path

            var pending: [ScannedEntry] = []
            var completed: [FileNode] = []
            for entry in entries {
                if entry.kind == .directory {
                    continue
                }

                while let file = previous, file.path.utf8.lexicographicallyPrecedes(entry.path.utf8) {
                    previous = try await history.next()
                    report.filesRemoved += 1
                    if isCancelled() { throw CloudFirstEngineError.cancelled }
                }
                if let file = previous, file.path.utf8.elementsEqual(entry.path.utf8) {
                    previous = try await history.next()
                    if !forceFullRead, Self.looksUnchanged(entry: entry, previous: file),
                       Int64(file.chunks.count) <= ProjectScanStaging.maximumChunkCount(
                           size: ProjectScanStaging.reservedFileSize(entry), minimumChunkSize: options.chunker.minSize
                       ),
                       try await registry.hasConfirmedLocations(for: file.chunks) {
                        completed.append(file)
                        report.filesReused += 1
                        continue
                    }
                }
                pending.append(entry)
            }

            report.filesChanged += pending.count
            try await withThrowingTaskGroup(of: (FileNode, FileOutcome).self) { group in
                var nextOffset = 0
                let window = min(options.uploadConcurrency, pending.count)

                func enqueue() {
                    // Cancellation stops scheduling NEW files; files already in
                    // flight finish uploading their current chunk and are allowed
                    // to settle before the snapshot is abandoned.
                    guard !isCancelled() else { return }
                    guard nextOffset < pending.count else { return }
                    let entry = pending[nextOffset]
                    nextOffset += 1
                    group.addTask { [packBuffer] in
                        try await self.buildFileNode(
                            entry: entry,
                            root: root,
                            encoder: encoder,
                            registry: registry,
                            packBuffer: packBuffer,
                            deferredSink: deferredSink,
                            isCancelled: isCancelled
                        )
                    }
                }

                for _ in 0..<window { enqueue() }
                while let (node, outcome) = try await group.next() {
                    completed.append(node)
                    report.bytesRead += outcome.bytesRead
                    report.bytesUploaded += outcome.bytesUploaded
                    report.bytesDeduped += outcome.bytesDeduped
                    report.objectsUploaded += outcome.objectsUploaded
                    report.objectsReused += outcome.objectsReused
                    enqueue()
                }
            }
            filesCompleted += completed.count
            options.phaseObserver?(BackupPhaseSample(
                phase: .upload,
                temporaryIndexBytes: staging.diskBytes + (await registry.diskBytes),
                peakPackPayloadBytes: 0,
                filesScanned: staging.fileCount,
                filesCompleted: filesCompleted
            ))
            try staging.transaction {
                try staging.discardProcessedEntries(through: last.path)
                for file in completed { try staging.stageFile(file) }
            }
        }
        while previous != nil {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            report.filesRemoved += 1
            previous = try await history.next()
        }
        // Flush packs and rewrite the references that landed in one. A cancelled
        // run still lets an in-progress pack finish: those bytes are safe to reuse
        // and deleting them would only waste work; it must not publish, though.
        if let packBuffer {
            do {
                _ = try await packBuffer.finalize()
                report.packsUploaded = await packBuffer.uploadedPackCount
            } catch let error as UploadQueueError {
                throw Self.mapUploadError(error)
            }
        }

        let packPeak = observer == nil ? 0 : (await packBuffer?.peakPayloadBytes ?? 0)
        packBuffer = nil
        await registry.discardFinishedRun()
        let registryBytes = observer == nil ? 0 : (await registry.diskBytes)
        func observe(_ phase: BackupPhaseSample.Phase) {
            observer?(BackupPhaseSample(
                phase: phase,
                temporaryIndexBytes: staging.diskBytes + registryBytes,
                peakPackPayloadBytes: packPeak,
                filesScanned: staging.fileCount,
                filesCompleted: staging.fileCount
            ))
        }
        observe(.upload)

        // Build and publish one directory at a time. Its parents need only the
        // resulting directory entry, which stays in the run's scratch database.
        var cursor: ProjectScanStaging.Directory?
        var rootNodeID = ""
        var fileCount = 0
        while let directory = try staging.nextDirectory(after: cursor) {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            cursor = directory
            try staging.checkDirectoryBudget(directory)
            var files = try staging.files(in: directory)
            let packLocations = try await registry.newPackLocations(for: files)
            for index in files.indices {
                for offset in files[index].chunks.indices {
                    let id = files[index].chunks[offset].objectID
                    guard let location = packLocations[id] else { continue }
                    files[index].chunks[offset].packID = location.packID
                    files[index].chunks[offset].packOffset = location.offset
                }
                files[index] = files[index].withComputedID()
            }
            let node = DirectoryNode(
                path: directory.path, files: files, directories: try staging.childEntries(in: directory),
                mode: directory.metadata?.mode, modifiedAt: directory.metadata?.modifiedAt
            ).withComputedID()
            try ProjectScanStaging.checkFinalDirectoryBudget(node)
            if deferredSink == nil, try await sink.putNode(node) {
                report.nodesUploaded += 1
            }
            try staging.finishDirectory(directory, node: node, keyVersion: encoder.keyVersion)
            report.nodeCount += 1
            if directory.path.isEmpty {
                rootNodeID = node.nodeID
                // Seed only the root already in hand. The timeline checks the commit
                // state before exposing it. A cache miss never fails the backup.
                if node.files.count + node.directories.count <= 4096,
                   let pages = index as? any TimelineDirectoryIndex {
                    try? await pages.cacheDirectory(TimelineDirectory(node), projectID: projectID)
                }
                fileCount = node.fileCount
                report.totalBytes = node.totalBytes
            }
        }
        observe(.merkle)

        if deferredSink == nil {
            // Final barrier before publishing metadata: every chunk the tree will
            // reference must be durably present and, where the production sink
            // supports it, content-validated. A deletion/corruption between upload
            // and commit must not produce an unrecoverable snapshot.
            try await assertAllReferencesDurable(staging, isCancelled: isCancelled)
            observe(.verifyReferences)
        }

        if isCancelled() { throw CloudFirstEngineError.cancelled }
        let manifest = SnapshotManifest(
            snapshotID: snapshotID,
            projectID: projectID,
            deviceID: deviceID,
            createdAt: clock(),
            parentSnapshotID: parent?.snapshotID,
            rootNodeID: rootNodeID,
            fileCount: fileCount,
            totalBytes: report.totalBytes,
            chunkCount: try staging.finalChunkCount(),
            formatVersion: CloudFormatV3.version,
            keyVersion: encoder.keyVersion
        )
        let manifestPayload = try JSONEncoder().encode(manifest)
        let sealedManifest = keyMode.isEncrypted
            ? try CryptoBox.seal(
                manifestPayload,
                masterKey: masterKey,
                context: manifestContext(projectID: projectID, snapshotID: snapshotID)
            )
            : manifestPayload

        var record = SnapshotRecordV3(
            snapshotID: snapshotID,
            projectID: projectID,
            parentSnapshotID: parent?.snapshotID,
            createdAt: manifest.createdAt,
            rootNodeID: rootNodeID,
            fileCount: manifest.fileCount,
            totalBytes: manifest.totalBytes,
            uploadState: .uploading,
            commitState: .pending
        )
        try await index.upsertSnapshot(record)

        if deferredSink != nil {
            guard let publishIndex = index as? any CloudPublishIntentIndex else {
                throw CodeTimeError.cloudPublishIncomplete(
                    "本地索引无法持久化后台发布任务"
                )
            }
            let manifestHash = CanonicalHashing.sha256Hex(sealedManifest)
            let commit = SnapshotCommit(
                snapshotID: snapshotID,
                projectID: projectID,
                deviceID: deviceID,
                parentSnapshotID: parent?.snapshotID,
                committedAt: clock(),
                manifestPayloadHash: manifestHash,
                nodeCount: report.nodeCount,
                fileCount: manifest.fileCount,
                totalBytes: manifest.totalBytes,
                formatVersion: CloudFormatV3.version
            )
            var intent = CloudPublishIntentV3(
                snapshotID: snapshotID,
                projectID: projectID,
                parentSnapshotID: parent?.snapshotID,
                deviceID: deviceID,
                createdAt: manifest.createdAt,
                stagingDirectoryPath: staging.workingDirectoryURL.path,
                sealedManifest: sealedManifest,
                manifestPayloadHash: manifestHash,
                commit: commit,
                rootNodeID: rootNodeID,
                nodeCount: report.nodeCount,
                fileCount: manifest.fileCount,
                totalBytes: manifest.totalBytes,
                keyVersion: encoder.keyVersion
            )
            // The publish intent is the durable handoff. Only after it exists may
            // the scan database be retained beyond the local backup process.
            try await publishIndex.enqueueCloudPublish(intent)
            do {
                try await publishIndex.importPreparedIndex(
                    record,
                    from: staging.databaseURL
                )
                intent.localIndexImported = true
                try await publishIndex.enqueueCloudPublish(intent)
            } catch {
                report.notes.append(
                    "本地快照已暂存，恢复索引将在后台发布时重试：\(error.localizedDescription)"
                )
            }
            staging.retainForCloudPublish()
            report.pendingCloudPublish = true
            report.manifestPayloadHash = manifestHash
            observe(.localIndex)
            if !scan.isComplete {
                report.notes.append("扫描不完整（allowIncompleteScan）：部分文件未纳入本快照")
            }
            if scan.excludedCount > 0 {
                report.notes.append(
                    "已按排除规则跳过 \(scan.excludedCount) 项（\(scan.excludedBytes) 字节）"
                )
            }
            return report
        }

        if isCancelled() { throw CloudFirstEngineError.cancelled }
        let manifestHash = try await sink.putManifest(
            sealedManifest,
            projectID: projectID,
            snapshotID: snapshotID
        )
        record.manifestPayloadHash = manifestHash
        record.uploadState = .uploaded
        try await index.upsertSnapshot(record)

        // Commit last. If this throws, the version stays invisible — the correct
        // outcome for a half-published snapshot. Cancellation is checked here, at
        // the last point where publishing can still be prevented.
        if isCancelled() { throw CloudFirstEngineError.cancelled }
        let commit = SnapshotCommit(
            snapshotID: snapshotID,
            projectID: projectID,
            deviceID: deviceID,
            parentSnapshotID: parent?.snapshotID,
            committedAt: clock(),
            manifestPayloadHash: manifestHash,
            nodeCount: report.nodeCount,
            fileCount: manifest.fileCount,
            totalBytes: manifest.totalBytes,
            formatVersion: CloudFormatV3.version
        )
        try await sink.putCommit(commit)
        observe(.commitMarker)
        record.commitState = .committed
        report.committed = true
        report.manifestPayloadHash = manifestHash
        // The remote commit is already durable. An SQLite failure must leave
        // the pre-commit row intact for reconciliation, without retrying the
        // entire backup or reporting a remote failure to the caller.
        do {
            if let index = index as? any StagedSnapshotIndex {
                try await index.importCommittedIndex(record, from: staging.databaseURL)
            } else {
                try await index.replaceFileIndex(projectID: projectID, files: staging.filesForSmallIndex(), snapshotID: snapshotID)
                try await index.upsertChunks(staging.chunksForSmallIndex())
                try await index.upsertSnapshot(record)
            }
        } catch {
            report.notes.append("远端快照已提交，本地索引待恢复：\(error.localizedDescription)")
        }
        observe(.localIndex)
        if !scan.isComplete {
            report.notes.append("扫描不完整（allowIncompleteScan）：部分文件未纳入本快照")
        }
        if scan.excludedCount > 0 {
            report.notes.append("已按排除规则跳过 \(scan.excludedCount) 项（\(scan.excludedBytes) 字节）")
        }
        return report
    }

    private struct FileIndexCursor {
        let index: CloudSnapshotIndex
        let projectID: UUID
        let pageSize: Int
        private var lastPath: String?
        private var buffer: [FileNode] = []
        private var offset = 0
        private var reachedEnd = false

        init(index: CloudSnapshotIndex, projectID: UUID, pageSize: Int) {
            self.index = index
            self.projectID = projectID
            self.pageSize = pageSize
        }

        mutating func next() async throws -> FileNode? {
            if offset == buffer.count {
                guard !reachedEnd else { return nil }
                buffer = try await index.fileNodes(projectID: projectID, after: lastPath, limit: pageSize)
                offset = 0
                reachedEnd = buffer.count < pageSize
                lastPath = buffer.last?.path
            }
            guard offset < buffer.count else { return nil }
            let file = buffer[offset]
            offset += 1
            return file
        }
    }

    // MARK: - Per file

    public struct FileOutcome: Sendable, Equatable {
        public var bytesRead: Int64
        public var bytesUploaded: Int64
        public var bytesDeduped: Int64
        public var objectsUploaded: Int
        public var objectsReused: Int

        public init(
            bytesRead: Int64 = 0,
            bytesUploaded: Int64 = 0,
            bytesDeduped: Int64 = 0,
            objectsUploaded: Int = 0,
            objectsReused: Int = 0
        ) {
            self.bytesRead = bytesRead
            self.bytesUploaded = bytesUploaded
            self.bytesDeduped = bytesDeduped
            self.objectsUploaded = objectsUploaded
            self.objectsReused = objectsReused
        }
    }

    func buildFileNode(
        entry: ScannedEntry,
        root: URL,
        encoder: ObjectEncoder,
        registry: ObjectRegistry,
        packBuffer: PackBuffer?,
        deferredSink: (any DeferredCloudPublishSink)?,
        isCancelled: @Sendable () -> Bool
    ) async throws -> (FileNode, FileOutcome) {
        switch entry.kind {
        case .symlink:
            let node = FileNode(
                path: entry.path,
                kind: .symlink,
                size: entry.size,
                modifiedAt: entry.modifiedAt,
                mode: entry.mode,
                linkTarget: entry.linkTarget,
                contentHash: CanonicalHashing.sha256Hex(Data((entry.linkTarget ?? "").utf8)),
                chunks: [],
                identity: entry.identity
            )
            return (node, FileOutcome())
        case .directory:
            let node = FileNode(
                path: entry.path, kind: .directory, size: 0,
                modifiedAt: entry.modifiedAt, mode: entry.mode
            )
            return (node, FileOutcome())
        case .file:
            break
        }

        let url = root.appendingPathComponent(entry.path)
        var attempt = 0
        while true {
            attempt += 1
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            // Open once and read from this descriptor. A path swap after opening
            // cannot redirect the bytes; O_NOFOLLOW rejects a symlink planted at
            // the final component.
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                if attempt >= options.maxReadAttempts {
                    throw CloudFirstEngineError.fileReadFailed(path: entry.path, detail: "无法打开文件")
                }
                continue
            }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            let before = ProjectScanner.identity(descriptor: descriptor)
            let reservedSize = ProjectScanStaging.reservedFileSize(entry)
            if let before, before.size > reservedSize
                || (!entry.identity.isZero && (before.device != entry.identity.device || before.inode != entry.identity.inode)) {
                throw CloudFirstEngineError.unstableFile(path: entry.path, attempts: attempt)
            }

            var refs: [ChunkRef] = []
            var digest = SHA256()
            var outcome = FileOutcome()

            do {
                var iterator = FastCDCChunker(config: options.chunker).makeIterator(handle: handle)
                while let chunk = try iterator.next(isCancelled: isCancelled) {
                    if isCancelled() { throw CloudFirstEngineError.cancelled }
                    if outcome.bytesRead + Int64(chunk.size) > reservedSize {
                        throw CloudFirstEngineError.unstableFile(path: entry.path, attempts: attempt)
                    }
                    digest.update(data: chunk.data)
                    outcome.bytesRead += Int64(chunk.size)

                    let objectID = encoder.objectID(for: chunk.data)
                    if let ready = try await registry.readyLocation(objectID) {
                        outcome.bytesDeduped += Int64(chunk.size)
                        outcome.objectsReused += 1
                        // A packed chunk must keep its pack reference: the object
                        // does not exist as a standalone cloud item.
                        refs.append(
                            ChunkRef(
                                objectID: objectID,
                                plaintextSize: chunk.size,
                                storedSize: ready.storedSize,
                                compression: 0,
                                packID: ready.packID,
                                packOffset: ready.packOffset
                            )
                        )
                        continue
                    }
                    let encoded = try encoder.encode(chunk: chunk.data)
                    if let packBuffer, let threshold = options.packObjectsUpTo,
                       encoded.storedSize <= threshold {
                        // If a standalone writer already owns this ID, wait for its
                        // confirmed location instead of creating a second copy.
                        if await registry.isUploading(objectID) {
                            if let ready = try await registry.waitForReady(objectID) {
                                outcome.bytesDeduped += Int64(chunk.size)
                                outcome.objectsReused += 1
                                refs.append(
                                    ChunkRef(
                                        objectID: objectID,
                                        plaintextSize: chunk.size,
                                        storedSize: ready.storedSize,
                                        compression: 0,
                                        packID: ready.packID,
                                        packOffset: ready.packOffset
                                    )
                                )
                                continue
                            }
                        }
                        // Small objects go into an immutable pack. The reference is
                        // a placeholder until finalize() confirms the pack; the
                        // pack buffer deduplicates the same object ID across files.
                        let staged: Bool
                        do {
                            staged = try await packBuffer.append(objectID: objectID, payload: encoded.payload)
                        } catch {
                            throw Self.uploadFailure(error, path: entry.path)
                        }
                        if staged {
                            outcome.bytesUploaded += Int64(encoded.storedSize)
                            outcome.objectsUploaded += 1
                        } else {
                            outcome.bytesDeduped += Int64(chunk.size)
                            outcome.objectsReused += 1
                        }
                        refs.append(
                            ChunkRef(
                                objectID: objectID,
                                plaintextSize: encoded.originalSize,
                                storedSize: encoded.storedSize,
                                compression: encoded.compression.rawValue
                            )
                        )
                        continue
                    }

                    switch try await registry.acquireStandalone(objectID) {
                    case .ready(let ready):
                        outcome.bytesDeduped += Int64(chunk.size)
                        outcome.objectsReused += 1
                        refs.append(
                            ChunkRef(
                                objectID: objectID,
                                plaintextSize: chunk.size,
                                storedSize: ready.storedSize,
                                compression: 0,
                                packID: ready.packID,
                                packOffset: ready.packOffset
                            )
                        )
                    case .upload:
                        do {
                            let location: StoredObjectLocation
                            if let deferredSink {
                                location = try await deferredSink.stageObjectForPublish(
                                    objectID,
                                    payload: encoded.payload,
                                    storedSize: encoded.storedSize
                                )
                            } else {
                                location = try await sink.ensureObjectReady(
                                    objectID,
                                    payload: encoded.payload,
                                    storedSize: encoded.storedSize
                                )
                            }
                            try await registry.complete(objectID, location: location)
                            outcome.bytesUploaded += Int64(encoded.storedSize)
                            outcome.objectsUploaded += 1
                            refs.append(
                                ChunkRef(
                                    objectID: objectID,
                                    plaintextSize: encoded.originalSize,
                                    storedSize: location.storedSize,
                                    compression: encoded.compression.rawValue,
                                    packID: location.packID,
                                    packOffset: location.packOffset
                                )
                            )
                        } catch {
                            let failure = Self.uploadFailure(error, path: entry.path)
                            await registry.fail(objectID, error: failure)
                            throw failure
                        }
                    }
                }
            } catch let error as ChunkerError {
                if case .cancelled = error {
                    throw CloudFirstEngineError.cancelled
                }
                throw CloudFirstEngineError.fileReadFailed(path: entry.path, detail: "\(error)")
            } catch let error as UploadQueueError {
                throw Self.mapUploadError(error)
            } catch let error as CloudFirstEngineError {
                throw error
            } catch {
                if isCancelled() || error is CancellationError {
                    throw CloudFirstEngineError.cancelled
                }
                throw CloudFirstEngineError.fileReadFailed(
                    path: entry.path,
                    detail: error.localizedDescription
                )
            }

            let after = ProjectScanner.identity(descriptor: descriptor)
            if let before, let after, before != after {
                // The file changed while streaming: discard and retry rather than
                // publish chunks that never existed in one consistent state.
                if attempt >= options.maxReadAttempts {
                    throw CloudFirstEngineError.unstableFile(path: entry.path, attempts: attempt)
                }
                continue
            }

            let hash = CanonicalHashing.hexBytes(digest.finalize())
            let modified = before.map { Date(timeIntervalSince1970: Double($0.modifiedNanos) / 1_000_000_000) }
                ?? entry.modifiedAt
            let node = FileNode(
                path: entry.path,
                kind: .file,
                size: outcome.bytesRead,
                modifiedAt: modified,
                mode: entry.mode,
                contentHash: hash,
                chunks: refs,
                identity: before
            )
            return (node, outcome)
        }
    }

    /// A chunk that already exists remotely: plaintext size is authoritative,
    /// stored size is unknown without re-encoding and is reported as plaintext.
    static func reusedRef(objectID: String, size: Int) -> ChunkRef {
        ChunkRef(objectID: objectID, plaintextSize: size, storedSize: size, compression: 0)
    }

    static func mapUploadError(_ error: UploadQueueError) -> CloudFirstEngineError {
        switch error {
        case .spoolFull(let pending, let limit):
            return .spoolFull(pendingBytes: pending, limitBytes: limit)
        case .diskSpaceExhausted(let free, let reserve):
            return .diskSpaceExhausted(freeBytes: free, reserveBytes: reserve)
        default:
            return .uploadFailed(path: "spool", detail: "\(error)")
        }
    }

    private static func uploadFailure(_ error: Error, path: String) -> CloudFirstEngineError {
        if error is CancellationError { return .cancelled }
        if let error = error as? CloudFirstEngineError { return error }
        if let error = error as? UploadQueueError { return mapUploadError(error) }
        return .uploadFailed(path: path, detail: String(describing: error))
    }

    private func assertAllReferencesDurable(
        _ staging: ProjectScanStaging,
        isCancelled: @Sendable () -> Bool
    ) async throws {
        let checkedAt = clock()
        let cutoff = checkedAt.addingTimeInterval(-Self.durableReceiptMaxAge)
        var cursor = ""
        while true {
            if isCancelled() { throw CloudFirstEngineError.cancelled }
            let locations = try staging.locationPage(after: cursor, limit: 512)
            guard let last = locations.last else { return }
            cursor = last.key
            let pending = try locations.filter { location in
                let isFresh = try staging.isDurablyVerified(location.key, notBefore: cutoff)
                return !isFresh
            }
            guard !pending.isEmpty else { continue }
            try await withThrowingTaskGroup(of: String.self) { group in
                var next = 0
                func enqueue() {
                    guard !isCancelled(), next < pending.count else { return }
                    let location = pending[next]
                    next += 1
                    group.addTask {
                        guard try await self.probeRemoteDurability(kind: location.kind, id: location.id) else {
                            throw CloudFirstEngineError.referenceNotDurable(
                                objectID: location.id, detail: "Commit 前最终一致性检查失败（\(location.kind)）"
                            )
                        }
                        return location.key
                    }
                }
                for _ in 0..<min(Self.remoteMetadataConcurrency, pending.count) {
                    enqueue()
                }
                while let key = try await group.next() {
                    try staging.markDurableLocations([key], at: checkedAt)
                    enqueue()
                }
            }
        }
    }

    // MARK: - Remote reuse verification

    /// Probes cloud metadata for every chunk the local index claims is reusable.
    /// Packs are checked once per pack; standalone objects once per object.
    /// `.failed` is treated as not reusable (the caller will re-upload it);
    /// An inaccessible item must become readable before the snapshot can proceed.
    private func verifiedRemoteObjectIDs(
        in known: [String: ChunkRecordV3],
        staging: ProjectScanStaging
    ) async throws -> Set<String> {
        var packIDs = Set<String>()
        var standaloneIDs = Set<String>()
        for (id, record) in known {
            guard record.storedSize > 0 || record.packID != nil else { continue }
            if let packID = record.packID {
                packIDs.insert(packID)
            } else {
                standaloneIDs.insert(id)
            }
        }

        var probes: [(key: String, kind: String, id: String)] = []
        probes.append(contentsOf: packIDs.map { ("pack:" + $0, "pack", $0) })
        probes.append(contentsOf: standaloneIDs.map { ("object:" + $0, "object", $0) })
        var ready = Set<String>()
        var pending: [(key: String, kind: String, id: String)] = []
        for probe in probes {
            if let result = try staging.preflightResult(for: probe.key) {
                if result { ready.insert(probe.key) }
            } else {
                pending.append(probe)
            }
        }
        var results: [String: Bool] = [:]
        try await withThrowingTaskGroup(of: (String, Bool).self) { group in
            var next = 0
            let window = min(Self.remoteMetadataConcurrency, pending.count)
            func enqueue() {
                guard next < pending.count else { return }
                let probe = pending[next]
                next += 1
                group.addTask {
                    (probe.key, try await self.probeRemoteDurability(kind: probe.kind, id: probe.id))
                }
            }
            for _ in 0..<window { enqueue() }
            while let result = try await group.next() {
                if result.1 { ready.insert(result.0) }
                results[result.0] = result.1
                enqueue()
            }
        }
        try staging.savePreflightResults(results)
        let freshlyVerified = results.compactMap { $0.value ? $0.key : nil }
        try staging.markDurableLocations(freshlyVerified, at: clock())

        var result = Set<String>()
        for (id, record) in known {
            guard record.storedSize > 0 || record.packID != nil else { continue }
            if let packID = record.packID {
                if ready.contains("pack:" + packID) { result.insert(id) }
            } else if ready.contains("object:" + id) {
                result.insert(id)
            }
        }
        return result
    }

    private func probeRemoteDurability(kind: String, id: String) async throws -> Bool {
        let deadline = Date().addingTimeInterval(30)
        var unavailableRetries = 0
        while true {
            let state: CloudObjectState
            if kind == "pack" {
                state = try await sink.packState(id)
            } else {
                state = try await sink.objectState(id)
            }
            switch state {
            case .uploaded, .verified, .packed:
                // State proves presence, not intact bytes. The production
                // UploadQueue validates content before a new snapshot reuses it.
                do {
                    if let validator = sink as? any RemoteReuseValidating {
                        if kind == "pack" {
                            try await validator.validateReusablePack(id)
                        } else {
                            try await validator.validateReusableObject(id)
                        }
                    }
                    return true
                } catch let error as CloudObjectLifecycleError {
                    guard case .stateUnavailable = error, unavailableRetries < 2 else {
                        throw error
                    }
                }
            case .absent, .staged, .localDurable, .failed:
                return false
            case .uploading:
                if Date() >= deadline {
                    throw CloudObjectLifecycleError.uploadNotConfirmed(
                        objectID: id,
                        detail: "远端对象仍在上传，无法确认可复用"
                    )
                }
                try await Task.sleep(nanoseconds: 100_000_000)
                continue
            case .inaccessible(let detail):
                guard unavailableRetries < 2 else {
                    throw CloudObjectLifecycleError.stateUnavailable(objectID: id, detail: detail)
                }
            }
            // File Provider can briefly change or withhold metadata while an
            // item is materialized. Recheck the full state and integrity.
            unavailableRetries += 1
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Reuse heuristic

    /// A file whose size and mtime match the index can reuse its chunks without
    /// reading. Content is still verified on restore; a `touch` only costs a
    /// re-read, never a wrong backup.
    static func looksUnchanged(entry: ScannedEntry, previous: FileNode) -> Bool {
        guard previous.kind == entry.kind else { return false }
        if entry.kind == .symlink {
            return previous.linkTarget == entry.linkTarget
        }
        guard previous.size == entry.size, previous.contentHash != nil else { return false }
        // Without a stored identity (old index) content is re-read once; a size
        // and mtime match alone must never be treated as proof.
        guard let previousIdentity = previous.identity else { return false }
        return previousIdentity.matches(entry.identity)
    }
}
