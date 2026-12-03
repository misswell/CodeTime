import CSQLite
import Darwin
import Foundation
import SharedModels

/// Disk-backed scan records for a single backup. They can be rebuilt from the
/// source, so the database is private to the run and never enters the upload spool.
final class ProjectScanStaging {
    static let directoryEntryLimit = 32_768
    static let directoryByteLimit: Int64 = 16 * 1024 * 1024
    private static let reservedHash = String(repeating: "0", count: 64)
    private let directory: URL
    private let database: OpaquePointer
    private let lease: Int32
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var indexEncoder = LocalIndexPayload.Encoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private(set) var fileCount = 0
    var databaseURL: URL { directory.appendingPathComponent("scan.sqlite") }
    var diskBytes: Int64 {
        [databaseURL.path, databaseURL.path + "-journal", databaseURL.path + "-wal"].reduce(0) { sum, path in
            var info = stat()
            return sum + (lstat(path, &info) == 0 ? Int64(info.st_blocks) * 512 : 0)
        }
    }

    init(excluding sourceRoot: URL) throws {
        let temporaryRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        let directory = temporaryRoot
            .appendingPathComponent("codetime-scan-\(UUID().uuidString)", isDirectory: true)
        let sourcePath = sourceRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePrefix = sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/"
        var relationship: FileManager.URLRelationship = .other
        try? FileManager.default.getRelationship(&relationship, ofDirectoryAt: sourceRoot, toItemAt: temporaryRoot)
        guard relationship == .other, !directory.path.hasPrefix(sourcePrefix) else {
            throw CloudFirstEngineError.scanIncomplete(reason: "扫描临时目录位于源项目内", paths: [])
        }
        Self.removeAbandonedRuns(in: temporaryRoot)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let lock = directory.appendingPathComponent("lease").path
        let lease = open(lock, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0 else {
            let reason = POSIXErrorCode(rawValue: errno) ?? .EIO
            if lease >= 0 { close(lease) }
            try? FileManager.default.removeItem(at: directory)
            throw POSIXError(reason)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let path = directory.appendingPathComponent("scan.sqlite").path
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            try? FileManager.default.removeItem(at: directory)
            close(lease)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        let schema = """
        CREATE TABLE entries (path TEXT PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE directory_budgets (
            parent TEXT PRIMARY KEY, entry_count INTEGER NOT NULL, estimated_bytes INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE files (
            key TEXT PRIMARY KEY, path TEXT NOT NULL, parent TEXT NOT NULL,
            size INTEGER NOT NULL, modified_at REAL, payload BLOB NOT NULL
        ) WITHOUT ROWID;
        CREATE INDEX files_parent ON files(parent, key);
        CREATE UNIQUE INDEX files_path ON files(path);
        CREATE TABLE directories (
            key TEXT PRIMARY KEY, path TEXT NOT NULL, parent TEXT, depth INTEGER NOT NULL,
            metadata BLOB, summary BLOB
        ) WITHOUT ROWID;
        CREATE INDEX directories_order ON directories(depth, key);
        CREATE INDEX directories_parent ON directories(parent);
        CREATE TABLE final_chunks (
            id TEXT PRIMARY KEY, plaintext_size INTEGER NOT NULL, stored_size INTEGER NOT NULL,
            key_version INTEGER NOT NULL, pack_id TEXT, pack_offset INTEGER
        ) WITHOUT ROWID;
        CREATE TABLE final_locations (
            key TEXT PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE requested_chunks (id TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE preflight_locations (key TEXT PRIMARY KEY, ready INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE ready_chunks (
            id TEXT PRIMARY KEY, size INTEGER NOT NULL, pack TEXT, offset INTEGER, new_pack INTEGER NOT NULL
        ) WITHOUT ROWID;
        """
        let status = sqlite3_exec(handle, schema, nil, nil, nil)
        guard status == SQLITE_OK else {
            let error = NSError(domain: "CodeTime.ProjectScanSQLite", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))
            ])
            sqlite3_close(handle)
            try? FileManager.default.removeItem(at: directory)
            close(lease)
            throw error
        }
        self.directory = directory
        self.database = handle
        self.lease = lease
        encoder.outputFormatting = [.sortedKeys]
    }

    deinit {
        sqlite3_close(database)
        try? FileManager.default.removeItem(at: directory)
        close(lease)
    }

    private static func removeAbandonedRuns(in temporaryRoot: URL) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: temporaryRoot, includingPropertiesForKeys: Array(keys)
        ) else { return }

        let prefix = "codetime-scan-"
        // A grace period avoids racing a process between creating its directory
        // and acquiring its lease. A held lease protects arbitrarily long backups.
        let grace = Date().addingTimeInterval(-300)
        for directory in children {
            let name = directory.lastPathComponent
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let values = try? directory.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let created = values.creationDate, created < grace else { continue }

            let lock = directory.appendingPathComponent("lease").path
            let descriptor = open(lock, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            var info = stat()
            if fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
               (info.st_mode & S_IFMT) == S_IFREG, flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                try? FileManager.default.removeItem(at: directory)
            }
            close(descriptor)
        }
    }

    func scan(
        with scanner: ProjectScanner,
        root: URL,
        minimumChunkSize: Int = ChunkerConfig.default.minSize,
        isCancelled: @Sendable () -> Bool
    ) throws -> ScanResult {
        let insert = try prepare("INSERT OR IGNORE INTO entries (path, payload) VALUES (?, ?);")
        defer { sqlite3_finalize(insert) }
        let reserve = try prepare("""
            INSERT INTO directory_budgets VALUES (?, 1, ?)
            ON CONFLICT(parent) DO UPDATE SET entry_count = entry_count + 1,
                estimated_bytes = estimated_bytes + excluded.estimated_bytes
            """)
        defer { sqlite3_finalize(reserve) }
        let maximumChunkJSONBytes = Int64(try encoder.encode(ChunkRef(
            objectID: Self.reservedHash, plaintextSize: Int(Int32.max), storedSize: Int(Int32.max),
            compression: UInt8.max, packID: Self.reservedHash, packOffset: Int64.max
        )).count) + 1

        return try transaction {
            try scanner.scanEntries(root: root, isCancelled: isCancelled, maxReportedErrors: 20) { entry in
                try check(sqlite3_bind_text(insert, 1, entry.path, -1, transient), expected: SQLITE_OK)
                let payload = indexEncoder.compact(try encoder.encode(entry))
                try payload.withUnsafeBytes { bytes in
                    try check(sqlite3_bind_blob(insert, 2, bytes.baseAddress, Int32(bytes.count), transient), expected: SQLITE_OK)
                }
                try check(sqlite3_step(insert), expected: SQLITE_DONE)
                if sqlite3_changes(database) > 0 {
                    if entry.kind != .directory { fileCount += 1 }
                    if !entry.path.isEmpty {
                        let parent = treeKey(MerkleTreeBuilder.parentPath(of: entry.path))
                        let estimate = try estimatedNodeBytes(
                            for: entry, minimumChunkSize: minimumChunkSize, maximumChunkJSONBytes: maximumChunkJSONBytes
                        )
                        try check(sqlite3_bind_text(reserve, 1, parent, -1, transient), expected: SQLITE_OK)
                        try check(sqlite3_bind_int64(reserve, 2, estimate), expected: SQLITE_OK)
                        try check(sqlite3_step(reserve), expected: SQLITE_DONE)
                        try check(sqlite3_reset(reserve), expected: SQLITE_OK)
                    }
                }
                try check(sqlite3_reset(insert), expected: SQLITE_OK)
            }
        }
    }

    /// Budget V3's inline metadata before opening file contents or using the
    /// sink. FastCDC can emit at most one chunk per minimum-sized span, plus
    /// a short tail. Reserve packed references even when packing is disabled
    /// because incremental reuse can still refer to older packs.
    private func estimatedNodeBytes(for entry: ScannedEntry, minimumChunkSize: Int, maximumChunkJSONBytes: Int64) throws -> Int64 {
        if entry.kind == .directory {
            return Int64(try encoder.encode(DirectoryEntry(
                name: MerkleTreeBuilder.lastComponent(of: entry.path), nodeID: Self.reservedHash,
                fileCount: Int.max, totalBytes: Int64.max
            )).count)
        }
        let base = Int64(try encoder.encode(FileNode(
            path: entry.path, kind: entry.kind, size: entry.size, modifiedAt: entry.modifiedAt,
            mode: entry.mode, linkTarget: entry.linkTarget, contentHash: Self.reservedHash,
            identity: entry.identity, nodeID: Self.reservedHash
        )).count)
        guard entry.kind == .file, entry.size > 0 else { return base }
        let chunks = 1 + (entry.size - 1) / Int64(minimumChunkSize)
        let cappedChunks = min(chunks, Self.directoryByteLimit / maximumChunkJSONBytes + 1)
        return base + cappedChunks * maximumChunkJSONBytes
    }

    func checkScannedDirectoryBudgets(maxEntries: Int = directoryEntryLimit, maxBytes: Int64 = directoryByteLimit) throws {
        try query("""
            SELECT parent, entry_count, estimated_bytes FROM directory_budgets
            WHERE entry_count > ? OR estimated_bytes > ? ORDER BY parent LIMIT 1
            """, [.integer(Int64(maxEntries)), .integer(maxBytes)]) {
            throw CloudFirstEngineError.directoryMetadataLimit(
                path: String(cString: sqlite3_column_text($0, 0)),
                entries: Int(sqlite3_column_int64($0, 1)), bytes: sqlite3_column_int64($0, 2)
            )
        }
    }

    func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        try execute("BEGIN;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    /// Uses SQLite's binary UTF-8 path order and retains only one page of records.
    func entries(after path: String?, limit: Int) throws -> [ScannedEntry] {
        let statement = try prepare("""
            SELECT payload FROM entries WHERE path > ? ORDER BY path LIMIT ?;
            """)
        defer { sqlite3_finalize(statement) }
        try check(sqlite3_bind_text(statement, 1, path ?? "", -1, transient), expected: SQLITE_OK)
        try check(sqlite3_bind_int64(statement, 2, Int64(limit)), expected: SQLITE_OK)
        var entries: [ScannedEntry] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            guard let blob = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))
            entries.append(try decoder.decode(ScannedEntry.self, from: LocalIndexPayload.json(data)))
            status = sqlite3_step(statement)
        }
        try check(status, expected: SQLITE_DONE)
        return entries
    }

    func discardProcessedEntries(through path: String) throws {
        try query("DELETE FROM entries WHERE path <= ?", [.text(path)])
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(database, sql, nil, nil, nil), expected: SQLITE_OK)
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(database, sql, -1, &statement, nil), expected: SQLITE_OK)
        guard let statement else { throw CocoaError(.fileReadCorruptFile) }
        return statement
    }

    private func check(_ status: Int32, expected: Int32) throws {
        guard status == expected else {
            throw NSError(
                domain: "CodeTime.ProjectScanSQLite", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(database))]
            )
        }
    }
}

extension ProjectScanStaging {
    struct Directory {
        let key: String
        let path: String
        let depth: Int64
        let metadata: DirectoryMetadata?
    }

    private enum Value {
        case text(String)
        case integer(Int64)
        case real(Double)
        case blob(Data)
        case null
    }

    private func query(_ sql: String, _ values: [Value], visit: (OpaquePointer) throws -> Void = { _ in }) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let slot = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let scalar): result = sqlite3_bind_text(statement, slot, scalar, -1, transient)
            case .integer(let scalar): result = sqlite3_bind_int64(statement, slot, scalar)
            case .real(let scalar): result = sqlite3_bind_double(statement, slot, scalar)
            case .blob(let data):
                result = data.withUnsafeBytes { sqlite3_bind_blob(statement, slot, $0.baseAddress, Int32($0.count), transient) }
            case .null: result = sqlite3_bind_null(statement, slot)
            }
            try check(result, expected: SQLITE_OK)
        }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try visit(statement)
            status = sqlite3_step(statement)
        }
        try check(status, expected: SQLITE_DONE)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ statement: OpaquePointer, column: Int32) throws -> T {
        guard let blob = sqlite3_column_blob(statement, column) else { throw CocoaError(.fileReadCorruptFile) }
        let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, column)))
        return try decoder.decode(type, from: data)
    }

    /// Swift paths compare canonically equivalent spellings as equal. Keep the
    /// original spelling in the payload and use NFC only for tree grouping.
    private func treeKey(_ path: String) -> String { path.precomposedStringWithCanonicalMapping }

    func stageDirectory(_ path: String, metadata: DirectoryMetadata? = nil) throws {
        let parent = MerkleTreeBuilder.parentPath(of: path)
        let depth = -Int64(path.split(separator: "/").count)
        try query(
            "INSERT OR IGNORE INTO directories (key, path, parent, depth, metadata) VALUES (?, ?, ?, ?, ?)",
            [.text(treeKey(path)), .text(path), path.isEmpty ? .null : .text(treeKey(parent)), .integer(depth),
             try metadata.map { .blob(try encoder.encode($0)) } ?? .null]
        )
        let inserted = sqlite3_changes(database) > 0
        if !inserted, let metadata {
            try query("UPDATE directories SET path = ?, metadata = ? WHERE key = ? AND metadata IS NULL", [
                .text(path), .blob(try encoder.encode(metadata)), .text(treeKey(path)),
            ])
        }
        if inserted, !path.isEmpty { try stageDirectory(parent) }
    }

    func stageFile(_ file: FileNode) throws {
        let parent = MerkleTreeBuilder.parentPath(of: file.path)
        try stageDirectory(parent)
        try query("INSERT OR IGNORE INTO files (key, path, parent, size, modified_at, payload) VALUES (?, ?, ?, ?, ?, ?)", [
            .text(treeKey(file.path)), .text(file.path), .text(treeKey(parent)), .integer(file.size),
            file.modifiedAt.map { .real($0.timeIntervalSince1970) } ?? .null, .blob(try encoder.encode(file)),
        ])
    }

    func nextDirectory(after cursor: Directory?) throws -> Directory? {
        let predicate = cursor == nil ? "" : "WHERE (depth, key) > (?, ?)"
        let values: [Value] = cursor.map { [.integer($0.depth), .text($0.key)] } ?? []
        var result: Directory?
        try query("SELECT key, path, depth, metadata FROM directories \(predicate) ORDER BY depth, key LIMIT 1", values) {
            let metadata = sqlite3_column_type($0, 3) == SQLITE_NULL ? nil : try decode(DirectoryMetadata.self, $0, column: 3)
            result = Directory(
                key: String(cString: sqlite3_column_text($0, 0)), path: String(cString: sqlite3_column_text($0, 1)),
                depth: sqlite3_column_int64($0, 2), metadata: metadata
            )
        }
        return result
    }

    func files(in directory: Directory) throws -> [FileNode] {
        var result: [FileNode] = []
        try query("SELECT payload FROM files WHERE parent = ?", [.text(directory.key)]) {
            result.append(try decode(FileNode.self, $0, column: 0))
        }
        result.sort { $0.path < $1.path }
        return result
    }

    func childEntries(in directory: Directory) throws -> [DirectoryEntry] {
        var result: [DirectoryEntry] = []
        try query("SELECT summary FROM directories WHERE parent = ?", [.text(directory.key)]) {
            result.append(try decode(DirectoryEntry.self, $0, column: 0))
        }
        result.sort { $0.name < $1.name }
        return result
    }

    /// V3 embeds all direct files and child summaries in a single node. Bound
    /// both the decoded entry count and serialized bytes before materializing it.
    func checkDirectoryBudget(_ directory: Directory, maxEntries: Int = directoryEntryLimit,
                              maxBytes: Int64 = directoryByteLimit) throws {
        var entries = 0
        var bytes: Int64 = 0
        try query("""
            SELECT COUNT(*), COALESCE(SUM(length(payload)), 0) FROM files WHERE parent = ?
            UNION ALL
            SELECT COUNT(*), COALESCE(SUM(length(summary)), 0) FROM directories WHERE parent = ?
            """, [.text(directory.key), .text(directory.key)]) {
            entries += Int(sqlite3_column_int64($0, 0))
            bytes += sqlite3_column_int64($0, 1)
        }
        guard entries <= maxEntries, bytes <= maxBytes else {
            throw CloudFirstEngineError.directoryMetadataLimit(path: directory.path, entries: entries, bytes: bytes)
        }
    }

    func finishDirectory(_ directory: Directory, node: DirectoryNode, keyVersion: UInt16) throws {
        let summary = DirectoryEntry(
            name: MerkleTreeBuilder.lastComponent(of: directory.path), nodeID: node.nodeID,
            fileCount: node.fileCount, totalBytes: node.totalBytes
        )
        try transaction {
            for file in node.files { try finalizeFile(file, keyVersion: keyVersion) }
            try query("UPDATE directories SET summary = ? WHERE key = ?", [
                .blob(try encoder.encode(summary)), .text(directory.key),
            ])
        }
    }

    func stageCommittedFiles(_ files: [FileNode], keyVersion: UInt16) throws {
        try transaction {
            for file in files {
                try stageFile(file)
                guard sqlite3_changes(database) == 1 else { throw CloudRestoreError.invalidPath(file.path) }
                try finalizeFile(file, keyVersion: keyVersion)
            }
        }
    }

    private func finalizeFile(_ file: FileNode, keyVersion: UInt16) throws {
        try query("UPDATE files SET payload = ? WHERE key = ?", [
            .blob(indexEncoder.compact(try encoder.encode(file))), .text(treeKey(file.path)),
        ])
        for reference in file.chunks {
            guard reference.storedSize > 0 || reference.packID != nil else {
                throw CloudFirstEngineError.referenceNotDurable(
                    objectID: reference.objectID, detail: "对象引用缺少有效大小或 Pack"
                )
            }
            try query("""
                INSERT OR IGNORE INTO final_chunks (id, plaintext_size, stored_size, key_version, pack_id, pack_offset)
                VALUES (?, ?, ?, ?, ?, ?)
                """, [
                    .text(reference.objectID), .integer(Int64(reference.plaintextSize)), .integer(Int64(reference.storedSize)),
                    .integer(Int64(keyVersion)), reference.packID.map(Value.text) ?? .null,
                    reference.packOffset.map(Value.integer) ?? .null,
                ])
            let kind = reference.packID == nil ? "object" : "pack"
            let id = reference.packID ?? reference.objectID
            try query("INSERT OR IGNORE INTO final_locations (key, kind, id) VALUES (?, ?, ?)", [
                .text(kind + ":" + id), .text(kind), .text(id),
            ])
        }
    }

    func locationPage(after key: String, limit: Int) throws -> [(key: String, kind: String, id: String)] {
        var result: [(key: String, kind: String, id: String)] = []
        try query("SELECT key, kind, id FROM final_locations WHERE key > ? ORDER BY key LIMIT ?", [
            .text(key), .integer(Int64(limit)),
        ]) {
            result.append((String(cString: sqlite3_column_text($0, 0)), String(cString: sqlite3_column_text($0, 1)),
                           String(cString: sqlite3_column_text($0, 2))))
        }
        return result
    }

    func finalChunkCount() throws -> Int {
        var count = 0
        try query("SELECT COUNT(*) FROM final_chunks", []) { count = Int(sqlite3_column_int64($0, 0)) }
        return count
    }

    func filesForSmallIndex() throws -> [FileNode] {
        var files: [FileNode] = []
        try query("SELECT payload FROM files ORDER BY key", []) { files.append(try decodeIndexPayload(FileNode.self, $0)) }
        return files
    }

    func chunksForSmallIndex() throws -> [ChunkRecordV3] {
        var chunks: [ChunkRecordV3] = []
        try query("SELECT id, plaintext_size, stored_size, key_version, pack_id, pack_offset FROM final_chunks", []) { row in
            guard let version = UInt16(exactly: sqlite3_column_int64(row, 3)) else { throw CocoaError(.fileReadCorruptFile) }
            chunks.append(ChunkRecordV3(
                objectID: String(cString: sqlite3_column_text(row, 0)),
                plaintextSize: Int(sqlite3_column_int64(row, 1)), storedSize: Int(sqlite3_column_int64(row, 2)),
                keyVersion: version, packID: sqlite3_column_text(row, 4).map { String(cString: $0) },
                packOffset: sqlite3_column_type(row, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 5)
            ))
        }
        return chunks
    }

    private func decodeIndexPayload<T: Decodable>(_ type: T.Type, _ statement: OpaquePointer) throws -> T {
        guard let blob = sqlite3_column_blob(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
        let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))
        return try decoder.decode(type, from: LocalIndexPayload.json(data))
    }

    func requestChunks(in files: [FileNode]) throws {
        try transaction {
            let statement = try prepare("INSERT OR IGNORE INTO requested_chunks (id) VALUES (?)")
            defer { sqlite3_finalize(statement) }
            for file in files {
                for chunk in file.chunks {
                    try check(sqlite3_bind_text(statement, 1, chunk.objectID, -1, transient), expected: SQLITE_OK)
                    try check(sqlite3_step(statement), expected: SQLITE_DONE)
                    try check(sqlite3_reset(statement), expected: SQLITE_OK)
                }
            }
        }
    }

    func requestedChunkPage(after id: String, limit: Int) throws -> [String] {
        var ids: [String] = []
        try query("SELECT id FROM requested_chunks WHERE id > ? ORDER BY id LIMIT ?", [.text(id), .integer(Int64(limit))]) {
            ids.append(String(cString: sqlite3_column_text($0, 0)))
        }
        return ids
    }

    func preflightResult(for key: String) throws -> Bool? {
        var result: Bool?
        try query("SELECT ready FROM preflight_locations WHERE key = ?", [.text(key)]) {
            result = sqlite3_column_int64($0, 0) != 0
        }
        return result
    }

    func savePreflightResults(_ results: [String: Bool]) throws {
        guard !results.isEmpty else { return }
        try transaction {
            for (key, ready) in results {
                try query("INSERT OR REPLACE INTO preflight_locations (key, ready) VALUES (?, ?)", [
                    .text(key), .integer(ready ? 1 : 0),
                ])
            }
        }
    }

    func confirmedChunk(_ id: String, newlyPackedOnly: Bool = false) throws -> StoredObjectLocation? {
        var location: StoredObjectLocation?
        let predicate = newlyPackedOnly ? " AND new_pack = 1" : ""
        try query("SELECT size, pack, offset FROM ready_chunks WHERE id = ?\(predicate)", [.text(id)]) {
            location = StoredObjectLocation(
                storedSize: Int(sqlite3_column_int64($0, 0)),
                packID: sqlite3_column_text($0, 1).map { String(cString: $0) },
                packOffset: sqlite3_column_type($0, 2) == SQLITE_NULL ? nil : sqlite3_column_int64($0, 2)
            )
        }
        return location
    }

    func saveConfirmedChunk(_ id: String, location: StoredObjectLocation, newlyPacked: Bool) throws {
        try query("INSERT OR REPLACE INTO ready_chunks (id, size, pack, offset, new_pack) VALUES (?, ?, ?, ?, ?)", [
            .text(id), .integer(Int64(location.storedSize)), location.packID.map(Value.text) ?? .null,
            location.packOffset.map(Value.integer) ?? .null, .integer(newlyPacked ? 1 : 0),
        ])
    }
}
