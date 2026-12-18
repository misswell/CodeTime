import Foundation
import CSQLite
import SharedModels

/// Cloud Format v3 local index.
///
/// Everything here is rebuildable from iCloud (commits → manifest → nodes), so it
/// is a cache of knowledge, never the only copy of a backup. What it must not do
/// is claim more than it knows: a chunk is `verified` only after it was actually
/// downloaded and decrypted, and a snapshot is `committed` only after the commit
/// marker was confirmed.
extension SQLiteStore {

    // MARK: - File index

    /// Replaces the index for a project in one transaction: rows for paths that no
    /// longer exist are removed, changed rows are rewritten. Callers pass the
    /// complete scan result, so a file that disappeared cannot stay "known".
    public func replaceFileIndex(projectID: UUID, files: [FileNode], snapshotID: String, at date: Date = Date()) throws {
        let projectKey = projectID.uuidString
        try transaction {
            try upsert("DELETE FROM v3_file_index WHERE project_id = ?", [.text(projectKey)])
            for node in files where node.kind != .directory {
                // File identity and content hash are already in the payload.
                // Keep the legacy nullable columns for older clients' inserts.
                let payload = try encode(node)
                try upsert(
                    """
                    INSERT INTO v3_file_index
                        (project_id, relative_path, size, modified_at, changed_at,
                         last_scanned_at, last_snapshot_id, payload)
                    VALUES (?,?,?,?,?,?,?,?)
                    """,
                    [
                        .text(projectKey),
                        .text(node.path),
                        .int(Int64(node.size)),
                        node.modifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        .double(date.timeIntervalSince1970),
                        .double(date.timeIntervalSince1970),
                        .text(snapshotID),
                        .blob(payload),
                    ]
                )
            }
        }
    }

    public func fileIndex(projectID: UUID) throws -> [FileNode] {
        var files: [FileNode] = []
        try forEachRow(
            "SELECT payload FROM v3_file_index WHERE project_id = ? ORDER BY relative_path",
            [.text(projectID.uuidString)]
        ) { row in
            guard case .blob(let data) = row[0] else { return }
            files.append(try decode(FileNode.self, from: LocalIndexPayload.json(data)))
        }
        return files
    }

    public func fileNode(projectID: UUID, path: String) throws -> FileNode? {
        let rows = try query(
            "SELECT payload FROM v3_file_index WHERE project_id = ? AND relative_path = ?",
            [.text(projectID.uuidString), .text(path)]
        )
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(FileNode.self, from: LocalIndexPayload.json(data))
    }

    public func fileIndexCount(projectID: UUID) throws -> Int {
        try scalarInt(
            "SELECT COUNT(*) FROM v3_file_index WHERE project_id = '\(projectID.uuidString.replacingOccurrences(of: "'", with: "''"))';"
        )
    }

    // MARK: - Chunk index

    public func upsertChunks(_ chunks: [ChunkRecordV3]) throws {
        guard !chunks.isEmpty else { return }
        try transaction {
            for chunk in chunks {
                let payload = try encode(chunk)
                try upsert(
                    """
                    INSERT INTO v3_chunk_index
                        (object_id, plaintext_size, stored_size, key_version, pack_id, pack_offset, verified_at, payload)
                    VALUES (?,?,?,?,?,?,?,?)
                    ON CONFLICT(object_id) DO UPDATE SET
                        plaintext_size=excluded.plaintext_size,
                        stored_size=excluded.stored_size,
                        verified_at=COALESCE(excluded.verified_at, v3_chunk_index.verified_at),
                        payload=excluded.payload
                    """,
                    [
                        .text(chunk.objectID),
                        .int(Int64(chunk.plaintextSize)),
                        .int(Int64(chunk.storedSize)),
                        .int(Int64(chunk.keyVersion)),
                        chunk.packID.map { .text($0) } ?? .null,
                        chunk.packOffset.map { .int($0) } ?? .null,
                        chunk.verifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        .blob(payload),
                    ]
                )
            }
        }
    }

    /// Which of these objects does the local index already know? Used to avoid
    /// re-encoding and re-uploading unchanged chunks.
    public func knownObjectIDs(_ objectIDs: [String]) throws -> Set<String> {
        guard !objectIDs.isEmpty else { return [] }
        var found: Set<String> = []
        // Chunked to stay well below SQLite's variable limit.
        for slice in stride(from: 0, to: objectIDs.count, by: 400) {
            let batch = Array(objectIDs[slice..<min(slice + 400, objectIDs.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try query(
                "SELECT object_id FROM v3_chunk_index WHERE object_id IN (\(placeholders))",
                batch.map { .text($0) }
            )
            for row in rows {
                if case .text(let id) = row[0] { found.insert(id) }
            }
        }
        return found
    }

    public func chunkRecord(_ objectID: String) throws -> ChunkRecordV3? {
        let rows = try query("SELECT \(Self.chunkColumns) FROM v3_chunk_index WHERE object_id = ?", [.text(objectID)])
        guard let row = rows.first else { return nil }
        return try decodeChunkRow(row)
    }

    public func chunkRecords(_ objectIDs: [String]) throws -> [String: ChunkRecordV3] {
        guard !objectIDs.isEmpty else { return [:] }
        var found: [String: ChunkRecordV3] = [:]
        for slice in stride(from: 0, to: objectIDs.count, by: 400) {
            let batch = Array(objectIDs[slice..<min(slice + 400, objectIDs.count)])
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try query(
                "SELECT \(Self.chunkColumns) FROM v3_chunk_index WHERE object_id IN (\(placeholders))",
                batch.map { .text($0) }
            )
            for row in rows {
                let record = try decodeChunkRow(row)
                found[record.objectID] = record
            }
        }
        return found
    }

    private static let chunkColumns = "payload, object_id, plaintext_size, stored_size, key_version, pack_id, pack_offset, verified_at"

    private func decodeChunkRow(_ row: [SQLValue]) throws -> ChunkRecordV3 {
        guard case .blob(let payload) = row[0] else { throw CocoaError(.fileReadCorruptFile) }
        if payload != LocalIndexPayload.columnBackedChunk {
            return try decode(ChunkRecordV3.self, from: LocalIndexPayload.json(payload))
        }
        guard case .text(let id) = row[1], case .int(let plaintextSize) = row[2],
              case .int(let storedSize) = row[3], case .int(let version) = row[4],
              let keyVersion = UInt16(exactly: version) else { throw CocoaError(.fileReadCorruptFile) }
        let packID: String?
        if case .text(let value) = row[5] { packID = value } else { packID = nil }
        let packOffset: Int64?
        if case .int(let value) = row[6] { packOffset = value } else { packOffset = nil }
        let verifiedAt: Date?
        if case .double(let value) = row[7] { verifiedAt = Date(timeIntervalSince1970: value) } else { verifiedAt = nil }
        return ChunkRecordV3(
            objectID: id, plaintextSize: Int(plaintextSize), storedSize: Int(storedSize), keyVersion: keyVersion,
            packID: packID, packOffset: packOffset, verifiedAt: verifiedAt
        )
    }

    public func recordChunkVerified(_ objectID: String, at date: Date = Date()) throws {
        // Rewrite the whole record: the column and the JSON payload must agree,
        // otherwise a decode of the payload reports the chunk as unverified.
        guard var record = try chunkRecord(objectID) else { return }
        record.verifiedAt = date
        try upsertChunks([record])
    }

    public func removeChunkRecord(_ objectID: String) throws {
        try upsert("DELETE FROM v3_chunk_index WHERE object_id = ?", [.text(objectID)])
    }

    public func chunkCount() throws -> Int {
        try scalarInt("SELECT COUNT(*) FROM v3_chunk_index;")
    }

    public func chunkBytes() throws -> Int64 {
        let rows = try query("SELECT COALESCE(SUM(stored_size),0) FROM v3_chunk_index;", [])
        if case .int(let value)? = rows.first?.first { return value }
        if case .double(let value)? = rows.first?.first { return Int64(value) }
        return 0
    }

    // MARK: - Snapshot index

    public func upsertSnapshotRecord(_ record: SnapshotRecordV3) throws {
        let payload = try encode(record)
        try upsert(
            """
            INSERT INTO v3_snapshot_index
                (snapshot_id, project_id, parent_snapshot_id, created_at, root_node_id,
                 total_files, total_bytes, upload_state, commit_state, payload)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(snapshot_id) DO UPDATE SET
                parent_snapshot_id=excluded.parent_snapshot_id,
                total_files=excluded.total_files,
                total_bytes=excluded.total_bytes,
                upload_state=excluded.upload_state,
                commit_state=excluded.commit_state,
                payload=excluded.payload
            """,
            [
                .text(record.snapshotID),
                .text(record.projectID.uuidString),
                record.parentSnapshotID.map { .text($0) } ?? .null,
                .double(record.createdAt.timeIntervalSince1970),
                .text(record.rootNodeID),
                .int(Int64(record.fileCount)),
                .int(record.totalBytes),
                .text(record.uploadState.rawValue),
                .text(record.commitState.rawValue),
                .blob(payload),
            ]
        )
    }

    public func snapshotRecord(_ snapshotID: String) throws -> SnapshotRecordV3? {
        let rows = try query("SELECT payload FROM v3_snapshot_index WHERE snapshot_id = ?", [.text(snapshotID)])
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(SnapshotRecordV3.self, from: data)
    }

    public func snapshotRecords(projectID: UUID, limit: Int = 100) throws -> [SnapshotRecordV3] {
        let rows = try query(
            "SELECT payload FROM v3_snapshot_index WHERE project_id = ? ORDER BY created_at DESC LIMIT ?",
            [.text(projectID.uuidString), .int(Int64(limit))]
        )
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(SnapshotRecordV3.self, from: data)
        }
    }

    /// Sum of the newest committed snapshot per project: the data the backup
    /// currently protects, before deduplication and compression.
    public func latestCommittedSnapshotTotals() throws -> (files: Int, bytes: Int64) {
        let rows = try query("""
            SELECT COALESCE(SUM(total_files), 0), COALESCE(SUM(total_bytes), 0)
            FROM v3_snapshot_index s
            WHERE s.commit_state = 'committed'
              AND s.created_at = (
                SELECT MAX(x.created_at) FROM v3_snapshot_index x
                WHERE x.project_id = s.project_id AND x.commit_state = 'committed'
              );
            """, [])
        var files = 0
        var bytes: Int64 = 0
        if let row = rows.first {
            if let first = row.first, case .int(let value) = first { files = Int(value) }
            if row.count > 1 {
                switch row[1] {
                case .int(let value): bytes = value
                case .double(let value): bytes = Int64(value)
                default: break
                }
            }
        }
        return (files, bytes)
    }

    public func latestPublishedSnapshotAt() throws -> Date? {
        let rows = try query(
            """
            SELECT MAX(created_at) FROM v3_snapshot_index
            WHERE commit_state = 'committed';
            """, []
        )
        guard case .double(let timestamp)? = rows.first?.first else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    public func committedSnapshotCount() throws -> Int {
        try scalarInt(
            "SELECT COUNT(*) FROM v3_snapshot_index WHERE commit_state = 'committed';"
        )
    }

    public func latestVerifiedSnapshotAt() throws -> Date? {
        let rows = try query(
            """
            SELECT MAX(last_verified_at) FROM v3_remote_snapshot_index
            WHERE last_verified_at IS NOT NULL;
            """, []
        )
        guard case .double(let timestamp)? = rows.first?.first else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    public func latestSnapshotRecord(projectID: UUID) throws -> SnapshotRecordV3? {
        try snapshotRecords(projectID: projectID, limit: 1).first
    }

    /// The manifest and its hash were persisted before attempting the marker.
    /// The remote marker must still be confirmed before any row is repaired.
    public func pendingCommitIndexRecords(after snapshotID: String, limit: Int = 64) throws -> [SnapshotRecordV3] {
        try query("""
            SELECT payload FROM v3_snapshot_index
            WHERE snapshot_id > ? AND upload_state = 'uploaded' AND commit_state = 'pending'
            ORDER BY snapshot_id LIMIT ?
            """, [.text(snapshotID), .int(Int64(limit))]).map { row in
                guard case .blob(let payload) = row[0] else { throw CocoaError(.fileReadCorruptFile) }
                return try decode(SnapshotRecordV3.self, from: payload)
            }
    }

    public func updateSnapshotRecord(
        _ snapshotID: String,
        uploadState: SnapshotUploadState? = nil,
        commitState: SnapshotCommitState? = nil,
        manifestPayloadHash: String? = nil
    ) throws {
        guard let existing = try snapshotRecord(snapshotID) else { return }
        var updated = existing
        if let uploadState { updated.uploadState = uploadState }
        if let commitState { updated.commitState = commitState }
        if let manifestPayloadHash { updated.manifestPayloadHash = manifestPayloadHash }
        try upsertSnapshotRecord(updated)
    }

    // MARK: - Pending uploads

    public func enqueueUploads(_ uploads: [PendingUploadV3]) throws {
        guard !uploads.isEmpty else { return }
        try transaction {
            for upload in uploads {
                let payload = try encode(upload)
                try upsert(
                    """
                    INSERT INTO v3_pending_uploads
                        (task_id, object_id, file_size, upload_state, retry_count, created_at, payload)
                    VALUES (?,?,?,?,?,?,?)
                    ON CONFLICT(task_id) DO UPDATE SET
                        object_id=excluded.object_id,
                        file_size=excluded.file_size,
                        upload_state=excluded.upload_state,
                        retry_count=excluded.retry_count,
                        created_at=excluded.created_at,
                        payload=excluded.payload
                    """,
                    [
                        .text(upload.taskID),
                        .text(upload.objectID),
                        .int(upload.fileSize),
                        .text(upload.state.rawValue),
                        .int(Int64(upload.retryCount)),
                        .double(upload.createdAt.timeIntervalSince1970),
                        .blob(payload),
                    ]
                )
            }
        }
    }

    public func uploadTaskRecord(_ taskID: String) throws -> PendingUploadV3? {
        let rows = try query(
            "SELECT payload FROM v3_pending_uploads WHERE task_id = ?",
            [.text(taskID)]
        )
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(PendingUploadV3.self, from: data)
    }

    public func uploadTasks(state: UploadTaskState? = nil, limit: Int = 500) throws -> [PendingUploadV3] {
        let sql: String
        let params: [SQLValue]
        if let state {
            sql = """
            SELECT payload FROM v3_pending_uploads WHERE upload_state = ?
            ORDER BY created_at ASC LIMIT ?
            """
            params = [.text(state.rawValue), .int(Int64(limit))]
        } else {
            sql = "SELECT payload FROM v3_pending_uploads ORDER BY created_at ASC LIMIT ?"
            params = [.int(Int64(limit))]
        }
        let rows = try query(sql, params)
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(PendingUploadV3.self, from: data)
        }
    }

    /// Marks a task failed and bumps its retry counter in one statement, so a
    /// crash cannot lose the count and turn a poison task into an infinite retry.
    public func setUploadTaskState(_ taskID: String, state: UploadTaskState, bumpRetry: Bool = false) throws {
        if bumpRetry {
            try upsert(
                """
                UPDATE v3_pending_uploads
                SET upload_state = ?, retry_count = retry_count + 1
                WHERE task_id = ?
                """,
                [.text(state.rawValue), .text(taskID)]
            )
            if let record = try uploadTaskRecord(taskID) {
                var updated = record
                updated.state = state
                updated.retryCount += 1
                if let payload = try? encode(updated) {
                    try? upsert("UPDATE v3_pending_uploads SET payload = ? WHERE task_id = ?", [.blob(payload), .text(taskID)])
                }
            }
        } else {
            try upsert(
                "UPDATE v3_pending_uploads SET upload_state = ? WHERE task_id = ?",
                [.text(state.rawValue), .text(taskID)]
            )
            if var record = try uploadTaskRecord(taskID) {
                record.state = state
                if let payload = try? encode(record) {
                    try? upsert("UPDATE v3_pending_uploads SET payload = ? WHERE task_id = ?", [.blob(payload), .text(taskID)])
                }
            }
        }
    }

    public func removeUpload(_ taskID: String) throws {
        try upsert("DELETE FROM v3_pending_uploads WHERE task_id = ?", [.text(taskID)])
    }

    /// Persists the next retry time in the journal payload. No schema change is
    /// needed: the payload is the durable record.
    public func setUploadBackoff(
        _ taskID: String,
        state: UploadTaskState,
        bumpRetry: Bool,
        nextAttemptAt: Date?
    ) throws {
        try setUploadTaskState(taskID, state: state, bumpRetry: bumpRetry)
        guard var record = try uploadTaskRecord(taskID) else {
            return
        }
        record.nextAttemptAt = nextAttemptAt
        record.state = state
        if let payload = try? encode(record) {
            try upsert(
                "UPDATE v3_pending_uploads SET payload = ? WHERE task_id = ?",
                [.blob(payload), .text(taskID)]
            )
        }
    }

    public func pendingUploadCount() throws -> Int {
        try scalarInt("SELECT COUNT(*) FROM v3_pending_uploads;")
    }

    public func uploadTaskBytes() throws -> Int64 {
        let rows = try query("SELECT COALESCE(SUM(file_size),0) FROM v3_pending_uploads;", [])
        if case .int(let value)? = rows.first?.first { return value }
        if case .double(let value)? = rows.first?.first { return Int64(value) }
        return 0
    }

    /// A non-committed snapshot younger than a day is treated as publishing; an
    /// older one was abandoned by a crash and must not block GC forever.
    public func inFlightSnapshotCount(now: Date = Date()) throws -> Int {
        let cutoff = now.addingTimeInterval(-24 * 3600).timeIntervalSince1970
        return try scalarInt(
            """
            SELECT COUNT(*) FROM v3_snapshot_index
            WHERE commit_state != 'committed' AND created_at >= \(cutoff);
            """
        )
    }

    // MARK: - Cache index

    public func upsertCacheEntry(_ entry: CacheEntryV3) throws {
        let payload = try encode(entry)
        try upsert(
            """
            INSERT INTO v3_cache_index
                (cache_key, local_path, cache_size, last_accessed_at, pinned, payload)
            VALUES (?,?,?,?,?,?)
            ON CONFLICT(cache_key) DO UPDATE SET
                local_path=excluded.local_path,
                cache_size=excluded.cache_size,
                last_accessed_at=excluded.last_accessed_at,
                pinned=excluded.pinned,
                payload=excluded.payload
            """,
            [
                .text(entry.key),
                .text(entry.localPath),
                .int(entry.size),
                .double(entry.lastAccessedAt.timeIntervalSince1970),
                .int(entry.pinned ? 1 : 0),
                .blob(payload),
            ]
        )
    }

    public func cacheEntry(_ key: String) throws -> CacheEntryV3? {
        let rows = try query("SELECT payload FROM v3_cache_index WHERE cache_key = ?", [.text(key)])
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(CacheEntryV3.self, from: data)
    }

    public func cacheEntries(
        pinned: Bool? = nil, after cursor: CacheEntryV3? = nil, limit: Int = 1000
    ) throws -> [CacheEntryV3] {
        var clauses: [String] = []
        var params: [SQLValue] = []
        if let pinned {
            clauses.append("pinned = ?")
            params.append(.int(pinned ? 1 : 0))
        }
        if let cursor {
            clauses.append("(last_accessed_at, cache_key) > (?, ?)")
            params += [.double(cursor.lastAccessedAt.timeIntervalSince1970), .text(cursor.key)]
        }
        let predicate = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        params.append(.int(Int64(limit)))
        let rows = try query(
            "SELECT payload FROM v3_cache_index \(predicate) ORDER BY last_accessed_at, cache_key LIMIT ?",
            params
        )
        return try rows.map { row in
            guard case .blob(let data) = row[0] else {
                throw CodeTimeError.repositoryUnavailable("下载缓存索引记录无效")
            }
            return try decode(CacheEntryV3.self, from: data)
        }
    }

    public func pinnedCacheEntryCount() throws -> Int {
        try scalarInt("SELECT COUNT(*) FROM v3_cache_index WHERE pinned = 1")
    }

    public func removeCacheEntry(_ key: String) throws {
        try upsert("DELETE FROM v3_cache_index WHERE cache_key = ?", [.text(key)])
    }

    public func cacheBytes() throws -> Int64 {
        let rows = try query("SELECT bytes FROM v3_cache_usage WHERE id = 1", [])
        guard case .int(let value)? = rows.first?.first else {
            throw CodeTimeError.repositoryUnavailable("无法读取下载缓存空间统计")
        }
        return value
    }

    // MARK: - Migration journal

    public func appendMigrationEvent(_ entry: MigrationJournalEntryV3) throws {
        let payload = try encode(entry)
        try upsert(
            """
            INSERT INTO v3_migration_journal (id, phase, updated_at, payload)
            VALUES (?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
                phase=excluded.phase, updated_at=excluded.updated_at, payload=excluded.payload
            """,
            [
                .text(entry.id),
                .text(entry.phase),
                .double(entry.updatedAt.timeIntervalSince1970),
                .blob(payload),
            ]
        )
    }

    public func migrationEvents(limit: Int = 50) throws -> [MigrationJournalEntryV3] {
        let rows = try query(
            "SELECT payload FROM v3_migration_journal ORDER BY updated_at DESC LIMIT ?",
            [.int(Int64(limit))]
        )
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(MigrationJournalEntryV3.self, from: data)
        }
    }

    public func latestMigrationPhase() throws -> String? {
        try migrationEvents(limit: 1).first?.phase
    }

    // MARK: - Remote snapshot discovery cache

    public func storeRemoteSnapshotRecords(_ records: [RemoteSnapshotRecord]) throws {
        guard !records.isEmpty else { return }
        try transaction {
            for record in records {
                let payload = try encode(record)
                try upsert(
                    """
                    INSERT INTO v3_remote_snapshot_index
                        (snapshot_id, project_id, device_id, format_version, commit_hash,
                         manifest_hash, root_node_id, created_at, discovery_status,
                         last_verified_at, payload)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(snapshot_id) DO UPDATE SET
                        device_id=excluded.device_id,
                        format_version=excluded.format_version,
                        commit_hash=excluded.commit_hash,
                        manifest_hash=excluded.manifest_hash,
                        root_node_id=excluded.root_node_id,
                        created_at=excluded.created_at,
                        discovery_status=excluded.discovery_status,
                        last_verified_at=excluded.last_verified_at,
                        payload=excluded.payload
                    """,
                    [
                        .text(record.snapshotID),
                        .text(record.projectID.uuidString),
                        .text(record.deviceID),
                        .int(Int64(record.formatVersion)),
                        .text(record.commitHash),
                        .text(record.manifestHash),
                        .text(record.rootNodeID),
                        .double(record.createdAt.timeIntervalSince1970),
                        .text(record.discoveryStatus.rawValue),
                        record.lastVerifiedAt.map { .double($0.timeIntervalSince1970) } ?? .null,
                        .blob(payload),
                    ]
                )
            }
        }
    }

    public func loadRemoteSnapshots(projectID: UUID, limit: Int = 1000) throws -> [RemoteSnapshotRecord] {
        let rows = try query(
            """
            SELECT payload FROM v3_remote_snapshot_index
            WHERE project_id = ? ORDER BY created_at DESC LIMIT ?
            """,
            [.text(projectID.uuidString), .int(Int64(limit))]
        )
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(RemoteSnapshotRecord.self, from: data)
        }
    }

    public func markRemoteSnapshot(_ snapshotID: String, status: RemoteSnapshotDiscoveryStatus) throws {
        guard var record = try storedRemoteSnapshot(snapshotID) else { return }
        record.discoveryStatus = status
        try storeRemoteSnapshotRecords([record])
    }

    public func storedRemoteSnapshot(_ snapshotID: String) throws -> RemoteSnapshotRecord? {
        let rows = try query(
            "SELECT payload FROM v3_remote_snapshot_index WHERE snapshot_id = ?",
            [.text(snapshotID)]
        )
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(RemoteSnapshotRecord.self, from: data)
    }

    public func deleteRemoteSnapshot(_ snapshotID: String) throws {
        try upsert(
            "DELETE FROM v3_remote_snapshot_index WHERE snapshot_id = ?",
            [.text(snapshotID)]
        )
    }

    // MARK: - Per-project migration records

    public func upsertMigrationRecord(_ record: MigrationRecordV3) throws {
        let payload = try encode(record)
        try upsert(
            """
            INSERT INTO v3_migration_records
                (migration_id, project_id, source_repository_id, baseline_snapshot_id,
                 state, updated_at, payload)
            VALUES (?,?,?,?,?,?,?)
            ON CONFLICT(migration_id) DO UPDATE SET
                baseline_snapshot_id=excluded.baseline_snapshot_id,
                state=excluded.state,
                updated_at=excluded.updated_at,
                payload=excluded.payload
            """,
            [
                .text(record.migrationID),
                .text(record.projectID.uuidString),
                .text(record.sourceRepositoryID),
                record.baselineSnapshotID.map { .text($0) } ?? .null,
                .text(record.state.rawValue),
                .double(record.updatedAt.timeIntervalSince1970),
                .blob(payload),
            ]
        )
    }

    public func migrationRecord(projectID: UUID) throws -> MigrationRecordV3? {
        let rows = try query(
            """
            SELECT payload FROM v3_migration_records
            WHERE project_id = ? ORDER BY updated_at DESC LIMIT 1
            """,
            [.text(projectID.uuidString)]
        )
        guard case .blob(let data)? = rows.first?.first else { return nil }
        return try decode(MigrationRecordV3.self, from: data)
    }

    public func migrationRecords(limit: Int = 100) throws -> [MigrationRecordV3] {
        let rows = try query(
            "SELECT payload FROM v3_migration_records ORDER BY updated_at DESC LIMIT ?",
            [.int(Int64(limit))]
        )
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(MigrationRecordV3.self, from: data)
        }
    }
}

// MARK: - Engine seam

extension SQLiteStore: StagedSnapshotIndex, CloudPublishIntentIndex {
    /// A first bulk import mostly appends pages. A rollback journal stores the
    /// original pages only, avoiding a second copy of all new pages during WAL
    /// checkpoint. If another connection holds the database in WAL mode, keep
    /// the existing journal and the same atomic import.
    private func beginInitialBulkJournal() throws -> Bool {
        guard try query("SELECT 1 FROM backup_staging.files LIMIT 1 OFFSET 49999", []).first != nil,
              try query("SELECT 1 FROM v3_file_index LIMIT 1", []).isEmpty,
              try query("SELECT 1 FROM v3_chunk_index LIMIT 1", []).isEmpty,
              try query("SELECT 1 FROM pragma_page_count(), pragma_page_size() WHERE page_count * page_size <= 67108864", []).first != nil,
              case .text("wal")? = try query("PRAGMA main.journal_mode", []).first?.first else { return false }
        // No waiting for readers to leave WAL. Preserve the normal timeout for
        // the import itself, even when switching mode is refused.
        try exec("PRAGMA busy_timeout=0")
        defer { try? exec("PRAGMA busy_timeout=5000") }
        guard case .text("delete")? = try? query("PRAGMA main.journal_mode=DELETE", []).first?.first else { return false }
        do {
            try exec("PRAGMA main.synchronous=FULL")
            return true
        } catch {
            endInitialBulkJournal()
            throw error
        }
    }

    private func endInitialBulkJournal() {
        // If another process already opened a read transaction, SQLite can
        // leave DELETE in place. Keep FULL sync in that case. The normal
        // connection initializer will request WAL again at the next open.
        if case .text("wal")? = try? query("PRAGMA main.journal_mode=WAL", []).first?.first {
            try? exec("PRAGMA main.synchronous=NORMAL")
        }
    }

    public func importCommittedIndex(_ record: SnapshotRecordV3, from stagingDatabase: URL) async throws {
        guard record.isCommitted, record.uploadState == .uploaded, record.manifestPayloadHash != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try importSnapshotIndex(record, from: stagingDatabase)
    }

    public func importPreparedIndex(_ record: SnapshotRecordV3, from stagingDatabase: URL) async throws {
        guard record.commitState == .pending else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try importSnapshotIndex(record, from: stagingDatabase)
    }

    private func importSnapshotIndex(
        _ record: SnapshotRecordV3,
        from stagingDatabase: URL
    ) throws {
        try upsert("ATTACH DATABASE ? AS backup_staging", [.text(stagingDatabase.path)])
        defer { try? exec("DETACH DATABASE backup_staging;") }
        let usingInitialBulkJournal = try beginInitialBulkJournal()
        defer { if usingInitialBulkJournal { endInitialBulkJournal() } }
        let projectKey = record.projectID.uuidString
        let timestamp = SQLValue.double(Date().timeIntervalSince1970)
        try transaction {
            let newerCommit = try query("""
                SELECT 1 FROM v3_snapshot_index
                WHERE project_id = ? AND commit_state = 'committed' AND snapshot_id != ?
                AND (created_at > ? OR (created_at = ? AND snapshot_id > ?)) LIMIT 1
                """, [
                    .text(projectKey), .text(record.snapshotID), .double(record.createdAt.timeIntervalSince1970),
                    .double(record.createdAt.timeIntervalSince1970), .text(record.snapshotID),
                ]).first != nil
            try upsertSnapshotRecord(record)
            // Recover the history record even if an intervening backup has
            // already installed a newer file index for this same project.
            guard !newerCommit else { return }
            try upsert("""
                DELETE FROM v3_file_index WHERE project_id = ? AND NOT EXISTS (
                    SELECT 1 FROM backup_staging.files WHERE path = v3_file_index.relative_path
                )
                """, [.text(projectKey)])
            try upsert("""
                INSERT INTO v3_file_index
                    (project_id, relative_path, size, changed_at, last_scanned_at, payload)
                SELECT ?, path, size, ?, ?, payload FROM backup_staging.files WHERE true ORDER BY path
                ON CONFLICT(project_id, relative_path) DO UPDATE SET
                    file_identity=NULL, file_hash=NULL, size=excluded.size, modified_at=NULL,
                    changed_at=excluded.changed_at, last_scanned_at=excluded.last_scanned_at,
                    last_snapshot_id=NULL, payload=excluded.payload
                WHERE v3_file_index.payload != excluded.payload
                """, [.text(projectKey), timestamp, timestamp])
            try upsert("""
                INSERT INTO v3_chunk_index (object_id, plaintext_size, stored_size, key_version, pack_id, pack_offset, payload)
                SELECT id, plaintext_size, stored_size, key_version, pack_id, pack_offset, ?
                FROM backup_staging.final_chunks WHERE true
                ON CONFLICT(object_id) DO UPDATE SET
                    verified_at=CASE WHEN v3_chunk_index.key_version=excluded.key_version
                        AND v3_chunk_index.stored_size=excluded.stored_size
                        AND v3_chunk_index.pack_id IS excluded.pack_id AND v3_chunk_index.pack_offset IS excluded.pack_offset
                        THEN v3_chunk_index.verified_at ELSE NULL END,
                    plaintext_size=excluded.plaintext_size, stored_size=excluded.stored_size,
                    key_version=excluded.key_version, pack_id=excluded.pack_id,
                    pack_offset=excluded.pack_offset, payload=excluded.payload
                WHERE v3_chunk_index.payload != excluded.payload OR v3_chunk_index.plaintext_size != excluded.plaintext_size
                    OR v3_chunk_index.stored_size != excluded.stored_size OR v3_chunk_index.key_version != excluded.key_version
                    OR v3_chunk_index.pack_id IS NOT excluded.pack_id OR v3_chunk_index.pack_offset IS NOT excluded.pack_offset;
                """, [.blob(LocalIndexPayload.columnBackedChunk)])
        }
    }

    // MARK: - Deferred cloud publication

    public func enqueueCloudPublish(_ intent: CloudPublishIntentV3) async throws {
        let payload = try encode(intent)
        let now = Date().timeIntervalSince1970
        try upsert(
            """
            INSERT INTO v3_pending_snapshot_publish
                (snapshot_id, project_id, created_at, updated_at, payload)
            VALUES (?,?,?,?,?)
            ON CONFLICT(snapshot_id) DO UPDATE SET
                updated_at=excluded.updated_at,
                payload=excluded.payload
            """,
            [
                .text(intent.snapshotID),
                .text(intent.projectID.uuidString),
                .double(intent.createdAt.timeIntervalSince1970),
                .double(now),
                .blob(payload),
            ]
        )
    }

    public func pendingCloudPublishes(limit: Int = 32) async throws -> [CloudPublishIntentV3] {
        let rows = try query(
            """
            SELECT payload FROM v3_pending_snapshot_publish
            ORDER BY created_at ASC, snapshot_id ASC LIMIT ?
            """,
            [.int(Int64(max(1, limit)))]
        )
        return try rows.compactMap { row in
            guard case .blob(let payload) = row[0] else { return nil }
            return try decode(CloudPublishIntentV3.self, from: payload)
        }
    }

    public func hasPendingCloudPublish(snapshotID: String) throws -> Bool {
        try !query(
            "SELECT 1 FROM v3_pending_snapshot_publish WHERE snapshot_id = ?", [.text(snapshotID)]
        ).isEmpty
    }

    public func pendingCloudPublishCount() throws -> Int {
        try scalarInt("SELECT COUNT(*) FROM v3_pending_snapshot_publish;")
    }

    public func removeCloudPublish(_ snapshotID: String) async throws {
        try upsert(
            "DELETE FROM v3_pending_snapshot_publish WHERE snapshot_id = ?",
            [.text(snapshotID)]
        )
    }

    public func fileNodes(projectID: UUID) async throws -> [FileNode] {
        try fileIndex(projectID: projectID)
    }

    public func fileNodes(projectID: UUID, after path: String?, limit: Int) async throws -> [FileNode] {
        guard limit > 0 else { return [] }
        let predicate = path == nil ? "" : " AND relative_path > ?"
        var parameters: [SQLValue] = [.text(projectID.uuidString)]
        if let path { parameters.append(.text(path)) }
        parameters.append(.int(Int64(limit)))
        var files: [FileNode] = []
        try forEachRow(
            "SELECT payload FROM v3_file_index WHERE project_id = ?\(predicate) ORDER BY relative_path LIMIT ?",
            parameters
        ) { row in
            guard case .blob(let data) = row[0] else { return }
            files.append(try decode(FileNode.self, from: LocalIndexPayload.json(data)))
        }
        return files
    }

    public func replaceFileIndex(projectID: UUID, files: [FileNode], snapshotID: String) async throws {
        try replaceFileIndex(projectID: projectID, files: files, snapshotID: snapshotID, at: Date())
    }

    public func upsertSnapshot(_ record: SnapshotRecordV3) async throws {
        try upsertSnapshotRecord(record)
    }

    public func updateSnapshot(
        _ snapshotID: String,
        uploadState: SnapshotUploadState?,
        commitState: SnapshotCommitState?,
        manifestPayloadHash: String?
    ) async throws {
        try updateSnapshotRecord(
            snapshotID,
            uploadState: uploadState,
            commitState: commitState,
            manifestPayloadHash: manifestPayloadHash
        )
    }

    public func pendingUploads(
        state: UploadTaskState? = nil,
        limit: Int = 500
    ) async throws -> [PendingUploadV3] {
        try uploadTasks(state: state, limit: limit)
    }

    public func pendingUploads(
        after cursor: UploadTaskCursor?,
        state: UploadTaskState?,
        limit: Int
    ) async throws -> [PendingUploadV3] {
        var clauses: [String] = []
        var params: [SQLValue] = []
        if let state {
            clauses.append("upload_state = ?")
            params.append(.text(state.rawValue))
        }
        if let cursor {
            clauses.append("(created_at > ? OR (created_at = ? AND task_id > ?))")
            params.append(.double(cursor.createdAt.timeIntervalSince1970))
            params.append(.double(cursor.createdAt.timeIntervalSince1970))
            params.append(.text(cursor.taskID))
        }
        let whereClause = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT payload FROM v3_pending_uploads\(whereClause)
        ORDER BY created_at ASC, task_id ASC LIMIT ?
        """
        params.append(.int(Int64(limit)))
        let rows = try query(sql, params)
        return try rows.compactMap { row in
            guard case .blob(let data) = row[0] else { return nil }
            return try decode(PendingUploadV3.self, from: data)
        }
    }

    public func uploadTask(_ taskID: String) async throws -> PendingUploadV3? {
        try uploadTaskRecord(taskID)
    }

    public func updateUploadState(
        _ taskID: String,
        state: UploadTaskState,
        bumpRetry: Bool
    ) async throws {
        try setUploadTaskState(taskID, state: state, bumpRetry: bumpRetry)
    }

    public func pendingUploadBytes() async throws -> Int64 {
        try uploadTaskBytes()
    }

    public func knownChunks(_ objectIDs: [String]) async throws -> [String: ChunkRecordV3] {
        try chunkRecords(objectIDs)
    }

    public func markChunkVerified(_ objectID: String, at date: Date = Date()) async throws {
        try recordChunkVerified(objectID, at: date)
    }

    public func inFlightSnapshotCount() async throws -> Int {
        try inFlightSnapshotCount(now: Date())
    }
}

extension SQLiteStore: RemoteSnapshotIndexing {
    public func upsertRemoteSnapshots(_ records: [RemoteSnapshotRecord]) async throws {
        try storeRemoteSnapshotRecords(records)
    }

    public func remoteSnapshots(projectID: UUID, limit: Int = 1000) async throws -> [RemoteSnapshotRecord] {
        try loadRemoteSnapshots(projectID: projectID, limit: limit)
    }

    public func markRemoteSnapshotVerified(_ snapshotID: String, at date: Date = Date()) async throws {
        guard var record = try storedRemoteSnapshot(snapshotID) else { return }
        record.discoveryStatus = .verified
        record.lastVerifiedAt = date
        try storeRemoteSnapshotRecords([record])
    }

    public func removeRemoteSnapshot(_ snapshotID: String) async throws {
        try deleteRemoteSnapshot(snapshotID)
    }
}

extension SQLiteStore: UploadBackoffIndexing {
    public func updateUploadBackoff(
        _ taskID: String,
        state: UploadTaskState,
        bumpRetry: Bool,
        nextAttemptAt: Date?
    ) async throws {
        try setUploadBackoff(
            taskID,
            state: state,
            bumpRetry: bumpRetry,
            nextAttemptAt: nextAttemptAt
        )
    }
}

extension SQLiteStore: ChunkCacheIndex {}

extension SQLiteStore: MigrationJournaling {}

/// The rebuildable local metadata index (Cloud Format v3). SQLiteStore is the
/// concrete implementation; the alias names the architectural role.
public typealias LocalMetadataStore = SQLiteStore

extension SQLiteStore: RemoteReuseVerificationIndex {
    public func lastReuseVerification(_ revision: String) throws -> Date? {
        guard let row = try query(
            "SELECT verified_at FROM v3_reuse_verifications WHERE revision = ?", [.text(revision)]
        ).first, case .double(let seconds) = row[0] else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public func recordReuseVerification(_ revision: String, at date: Date) throws {
        try upsert(
            """
            INSERT INTO v3_reuse_verifications (revision, verified_at) VALUES (?,?)
            ON CONFLICT(revision) DO UPDATE SET verified_at = excluded.verified_at
            WHERE excluded.verified_at > verified_at
            """,
            [.text(revision), .double(date.timeIntervalSince1970)]
        )
    }

    public func removeReuseVerification(_ revision: String) throws {
        try upsert("DELETE FROM v3_reuse_verifications WHERE revision = ?", [.text(revision)])
    }

    public func pruneReuseVerifications(before date: Date) throws {
        try upsert(
            "DELETE FROM v3_reuse_verifications WHERE verified_at < ?",
            [.double(date.timeIntervalSince1970)]
        )
    }
}
