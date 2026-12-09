import Foundation
import SharedModels

/// Coordinates every object identity within one backup run.
///
/// The old registry put a `storedSize = 0` placeholder into the same dictionary
/// used for reusable chunks, so a second file could reference an object whose
/// upload had not finished. This state machine makes "uploading", "ready" and
/// "failed" distinct and makes waiters share the first writer's result.
actor ObjectRegistry {
    enum Acquire: Sendable {
        case ready(StoredObjectLocation)
        /// The caller owns the upload and must call `complete` or `fail`.
        case upload
    }

    private enum State {
        case idle
        case uploading([CheckedContinuation<StoredObjectLocation, Error>])
        case ready(StoredObjectLocation)
        case failed(String)
    }

    private var states: [String: State] = [:]
    private let storage: ProjectScanStaging?
    var diskBytes: Int64 { storage?.diskBytes ?? 0 }
    var databaseURL: URL? { storage?.databaseURL }

    init(known: [String: ChunkRecordV3]) {
        self.storage = nil
        for (id, record) in known {
            guard record.storedSize > 0 || record.packID != nil else { continue }
            if let packID = record.packID {
                states[id] = .ready(StoredObjectLocation(
                    storedSize: record.storedSize,
                    packID: packID,
                    packOffset: record.packOffset
                ))
            } else {
                states[id] = .ready(StoredObjectLocation(storedSize: record.storedSize))
            }
        }
    }

    init(excluding sourceRoot: URL) throws {
        self.storage = try ProjectScanStaging(excluding: sourceRoot)
    }

    func seedConfirmed(_ records: [String: ChunkRecordV3], readyIDs: Set<String>) throws {
        let locations = records.compactMapValues { record -> StoredObjectLocation? in
            guard readyIDs.contains(record.objectID) else { return nil }
            return StoredObjectLocation(storedSize: record.storedSize, packID: record.packID, packOffset: record.packOffset)
        }
        try recordReady(locations, newlyPacked: false)
    }

    /// All build tasks and pack flushes have joined before metadata publication.
    func discardFinishedRun() {
        states.removeAll(keepingCapacity: false)
    }

    /// Non-blocking lookup used by the pack path. Only confirmed locations are
    /// returned; pending pack members are intentionally absent until flush.
    func readyLocation(_ id: String) throws -> StoredObjectLocation? {
        if case .ready(let location) = states[id] { return location }
        return try storage?.confirmedChunk(id)
    }

    func hasConfirmedLocations(for chunks: [ChunkRef]) throws -> Bool {
        try chunks.allSatisfy { chunk in
            guard let location = try readyLocation(chunk.objectID) else { return false }
            return location.packID == chunk.packID && location.packOffset == chunk.packOffset
        }
    }

    func newPackLocations(for files: [FileNode]) throws -> [String: PackLocation] {
        guard let storage else { return [:] }
        var result: [String: PackLocation] = [:]
        for file in files {
            for chunk in file.chunks where result[chunk.objectID] == nil {
                guard let location = try storage.confirmedChunk(chunk.objectID, newlyPackedOnly: true),
                      let packID = location.packID, let offset = location.packOffset else { continue }
                result[chunk.objectID] = PackLocation(packID: packID, offset: offset)
            }
        }
        return result
    }

    func isUploading(_ id: String) -> Bool {
        if case .uploading = states[id] { return true }
        return false
    }

    /// Returns a confirmed location, waits for the current writer, or claims the
    /// object for this caller. A failed object throws; a new backup run starts a
    /// fresh registry, which is the explicit retry boundary.
    func acquireStandalone(_ id: String) async throws -> Acquire {
        switch states[id] ?? .idle {
        case .ready(let location):
            return .ready(location)
        case .failed(let detail):
            throw CloudObjectLifecycleError.writerFailed(objectID: id, detail: detail)
        case .uploading(let waiters):
            let location = try await withCheckedThrowingContinuation { continuation in
                states[id] = .uploading(waiters + [continuation])
            }
            return .ready(location)
        case .idle:
            if let location = try storage?.confirmedChunk(id) { return .ready(location) }
            states[id] = .uploading([])
            return .upload
        }
    }

    /// Waits for a standalone writer without claiming the object (used by the
    /// small-object path before it decides to pack).
    func waitForReady(_ id: String) async throws -> StoredObjectLocation? {
        switch states[id] ?? .idle {
        case .ready(let location):
            return location
        case .failed(let detail):
            throw CloudObjectLifecycleError.writerFailed(objectID: id, detail: detail)
        case .uploading(let waiters):
            return try await withCheckedThrowingContinuation { continuation in
                states[id] = .uploading(waiters + [continuation])
            }
        case .idle:
            return try storage?.confirmedChunk(id)
        }
    }

    func complete(_ id: String, location: StoredObjectLocation) throws {
        try recordReady([id: location], newlyPacked: false)
    }

    func fail(_ id: String, error: Error) {
        // `states[id]` was overwritten by `.ready` above only in complete(); here
        // capture the waiters before replacing the state.
        let waiters: [CheckedContinuation<StoredObjectLocation, Error>]
        if case .uploading(let current) = states[id] {
            waiters = current
        } else {
            waiters = []
        }
        states[id] = .failed(String(describing: error))
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    /// Called by PackBuffer only after the whole pack containing the object has
    /// been confirmed uploaded. This is the point where a pack member becomes
    /// referenceable by other files.
    func rememberPacked(_ locations: [String: StoredObjectLocation]) throws {
        try recordReady(locations, newlyPacked: true)
    }

    private func recordReady(_ locations: [String: StoredObjectLocation], newlyPacked: Bool) throws {
        guard !locations.isEmpty else { return }
        if let storage {
            try storage.transaction {
                for (id, location) in locations {
                    try storage.saveConfirmedChunk(id, location: location, newlyPacked: newlyPacked)
                }
            }
        }
        for (id, location) in locations {
            let previous = states[id]
            states[id] = storage == nil ? .ready(location) : nil
            if case .uploading(let waiters) = previous {
                for waiter in waiters { waiter.resume(returning: location) }
            }
        }
    }
}

struct PackLocation: Sendable, Equatable {
    var packID: String
    var offset: Int64
}

/// Accumulates small encrypted objects and flushes them into immutable packs.
///
/// Flush uses an immutable batch: new appends go to a fresh pending buffer while
/// the batch uploads. A failed batch is retained and retried; it is never
/// cleared by a concurrent `flush()` or by `finalize()`.
actor PackBuffer {
    struct FlushBatch: Sendable {
        let id: UUID
        let entries: [(objectID: String, payload: Data)]
        let createdAt: Date
    }

    private let threshold: Int
    private let sink: CloudObjectSink
    private let deferredSink: DeferredCloudPublishSink?
    private let builder: ObjectPackBuilder
    private let registry: ObjectRegistry
    private let keepUploadedLocations: Bool
    private var pending: [(objectID: String, payload: Data)] = []
    private var pendingBytes = 0
    private var inFlight: FlushBatch?
    private var inFlightTask: Task<[String: PackLocation], Error>?
    private var failedBatches: [FlushBatch] = []
    private var uploadedLocations: [String: PackLocation] = [:]
    private var stagedIDs: Set<String> = []
    private var uploadedPacks = 0
    private var inFlightBytes = 0
    private(set) var peakPayloadBytes = 0
    private let payloadObserver: (@Sendable (Int) -> Void)?

    init(
        threshold: Int,
        sink: CloudObjectSink,
        deferredSink: DeferredCloudPublishSink? = nil,
        builder: ObjectPackBuilder,
        registry: ObjectRegistry,
        keepUploadedLocations: Bool = true,
        payloadObserver: (@Sendable (Int) -> Void)? = nil
    ) {
        self.threshold = threshold
        self.sink = sink
        self.deferredSink = deferredSink
        self.builder = builder
        self.registry = registry
        self.keepUploadedLocations = keepUploadedLocations
        self.payloadObserver = payloadObserver
    }

    /// Only confirmed pack locations are exposed. Pending/failed batch members
    /// are not referenceable until `finalize()` succeeds.
    var locations: [String: PackLocation] {
        uploadedLocations
    }

    var uploadedPackCount: Int {
        uploadedPacks
    }

    /// Returns true when this call staged the object, false when it was already
    /// uploaded or is pending in the same batch. The caller uses this for dedup
    /// accounting without treating a pending placeholder as uploaded.
    @discardableResult
    func append(objectID: String, payload: Data) async throws -> Bool {
        guard uploadedLocations[objectID] == nil else { return false }
        guard stagedIDs.insert(objectID).inserted else { return false }
        if !keepUploadedLocations {
            do {
                if try await registry.readyLocation(objectID) != nil {
                    stagedIDs.remove(objectID)
                    return false
                }
            } catch {
                stagedIDs.remove(objectID)
                throw error
            }
        }
        // Backpressure: a pack batch must not grow without bound while an upload
        // is slow. Waiting here applies the pressure to the file reader instead
        // of letting `pending` (and therefore the spool) grow.
        if pendingBytes >= builder.options.targetBytes, inFlightTask != nil {
            try await flush()
        }
        pending.append((objectID, payload))
        pendingBytes += payload.count
        peakPayloadBytes = max(peakPayloadBytes, pendingBytes + inFlightBytes)
        payloadObserver?(pendingBytes + inFlightBytes)
        if pendingBytes >= builder.options.targetBytes {
            try await flush()
        }
        return true
    }

    /// Starts (or joins) a flush. Multiple callers share one in-flight batch; a
    /// new append during the upload lands in the next batch, not in a discarded
    /// one.
    ///
    /// Joining a batch is not enough on its own: while that upload runs, other
    /// files keep appending, so `pending` can grow without bound and every byte
    /// of it eventually lands in the spool. After the joined batch finishes this
    /// loops back and flushes whatever accumulated, which is what makes the
    /// buffer a bounded batch rather than an ever-growing queue.
    func flush() async throws {
        while true {
            if let inFlightTask {
                _ = try await inFlightTask.value
                // The batch we waited on is done; fall through and flush what
                // arrived meanwhile instead of returning with pending non-empty.
                if pending.isEmpty && failedBatches.isEmpty { return }
                continue
            }
            // Retry failed batches before accepting a newer one, so a transient
            // failure cannot be starved by a continuous stream of small objects.
            if !failedBatches.isEmpty {
                let batch = failedBatches.removeFirst()
                // `start` records the failed batch itself; do not insert it twice.
                _ = try await start(batch)
                continue
            }
            guard !pending.isEmpty else { return }
            let batch = FlushBatch(id: UUID(), entries: pending, createdAt: Date())
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
            // `start` records the failed batch itself; do not append it twice.
            _ = try await start(batch)
            // Only keep going when more work actually piled up during the upload.
            guard pendingBytes >= builder.options.targetBytes || !failedBatches.isEmpty else {
                return
            }
        }
    }

    private func start(_ batch: FlushBatch) async throws -> [String: PackLocation] {
        inFlight = batch
        inFlightBytes = batch.entries.reduce(0) { $0 + $1.payload.count }
        peakPayloadBytes = max(peakPayloadBytes, inFlightBytes + pendingBytes)
        payloadObserver?(pendingBytes + inFlightBytes)
        let task = Task { [self] in
            do {
                let locations = try await perform(batch)
                await finish(batch, locations: locations)
                return locations
            } catch {
                await recordFailure(batch)
                throw error
            }
        }
        inFlightTask = task
        defer {
            inFlight = nil
            inFlightTask = nil
            inFlightBytes = 0
            payloadObserver?(pendingBytes)
        }
        return try await task.value
    }

    private func perform(_ batch: FlushBatch) async throws -> [String: PackLocation] {
        let packs = try builder.build(batch.entries)
        var result: [String: PackLocation] = [:]
        for pack in packs {
            if let deferredSink {
                _ = try await deferredSink.stagePackForPublish(
                    pack.payload,
                    packID: pack.packID
                )
            } else {
                _ = try await sink.putPack(pack.payload, packID: pack.packID)
            }
            uploadedPacks += 1
            var confirmed: [String: StoredObjectLocation] = [:]
            for entry in pack.entries {
                let location = PackLocation(packID: pack.packID, offset: Int64(entry.offset))
                result[entry.objectID] = location
                if keepUploadedLocations { uploadedLocations[entry.objectID] = location }
                confirmed[entry.objectID] = StoredObjectLocation(
                    storedSize: entry.length, packID: pack.packID, packOffset: Int64(entry.offset)
                )
            }
            // Deferred publication makes the immutable pack referenceable as soon
            // as the complete encrypted pack is durable in the local journal.
            // Provider confirmation before Commit is enforced by the publisher.
            try await registry.rememberPacked(confirmed)
        }
        return result
    }

    private func finish(_ batch: FlushBatch, locations: [String: PackLocation]) {
        for entry in batch.entries {
            stagedIDs.remove(entry.objectID)
        }
        inFlight = nil
    }

    private func recordFailure(_ batch: FlushBatch) {
        // Keep every entry staged and retain the immutable payload. A later flush
        // (or the next backup run, via the durable spool) retries the same batch.
        if !failedBatches.contains(where: { $0.id == batch.id }) {
            failedBatches.append(batch)
        }
        inFlight = nil
    }

    /// Waits for in-flight, failed and pending batches. Any failure is propagated
    /// to the engine, which then refuses to publish a manifest/commit.
    func finalize() async throws -> [String: PackLocation] {
        while true {
            if let inFlightTask {
                _ = try await inFlightTask.value
                continue
            }
            if !failedBatches.isEmpty {
                try await flush()
                continue
            }
            if !pending.isEmpty {
                try await flush()
                continue
            }
            return uploadedLocations
        }
    }
}
