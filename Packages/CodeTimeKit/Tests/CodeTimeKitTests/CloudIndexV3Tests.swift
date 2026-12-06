import XCTest
import Foundation
@testable import Persistence
@testable import SharedModels
@testable import BackupEngine

/// CT-152: the v3 local index. It is a rebuildable cache of knowledge — the
/// tests pin the semantics that matter: replaced scans leave no ghosts, retries
/// are durable, and pinned cache entries survive budget enforcement.
final class CloudIndexV3Tests: XCTestCase {
    private var directory: URL!
    private var store: SQLiteStore!
    private let projectID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("v3-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try SQLiteStore(path: directory.appendingPathComponent("codetime.sqlite").path)
    }

    override func tearDown() async throws {
        await store?.close()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    private func node(_ path: String, size: Int64, hash: String) -> FileNode {
        FileNode(
            path: path,
            kind: .file,
            size: size,
            contentHash: hash,
            chunks: [
                ChunkRef(objectID: hash, plaintextSize: Int(size), storedSize: Int(size), compression: 0)
            ]
        ).withComputedID()
    }

    func testLatestCommittedSnapshotTotalsCountsNewestPerProject() async throws {
        let otherProject = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func record(
            _ id: String,
            project: UUID,
            offset: TimeInterval,
            files: Int,
            bytes: Int64,
            state: SnapshotCommitState
        ) -> SnapshotRecordV3 {
            SnapshotRecordV3(
                snapshotID: id,
                projectID: project,
                createdAt: base.addingTimeInterval(offset),
                rootNodeID: "root-\(id)",
                fileCount: files,
                totalBytes: bytes,
                uploadState: .uploaded,
                commitState: state
            )
        }
        try await store.upsertSnapshotRecord(record("a-old", project: projectID, offset: 0, files: 2, bytes: 200, state: .committed))
        try await store.upsertSnapshotRecord(record("a-new", project: projectID, offset: 60, files: 3, bytes: 300, state: .committed))
        try await store.upsertSnapshotRecord(record("a-pending", project: projectID, offset: 120, files: 9, bytes: 900, state: .pending))
        try await store.upsertSnapshotRecord(record("b-only", project: otherProject, offset: 30, files: 1, bytes: 50, state: .committed))

        let totals = try await store.latestCommittedSnapshotTotals()

        XCTAssertEqual(totals.files, 4, "未提交的快照和旧快照都不计入")
        XCTAssertEqual(totals.bytes, 350)
    }

    func testCT152_FileIndexReplacementLeavesNoGhosts() async throws {
        try await store.replaceFileIndex(
            projectID: projectID,
            files: [node("a.txt", size: 1, hash: "h1"), node("b.txt", size: 2, hash: "h2")],
            snapshotID: "snap-1"
        )
        var files = try await store.fileIndex(projectID: projectID)
        XCTAssertEqual(files.map(\.path), ["a.txt", "b.txt"])
        let count = try await store.fileIndexCount(projectID: projectID)
        XCTAssertEqual(count, 2)

        // Second scan: b.txt disappeared, a.txt changed.
        try await store.replaceFileIndex(
            projectID: projectID,
            files: [node("a.txt", size: 9, hash: "h1-new")],
            snapshotID: "snap-2"
        )
        files = try await store.fileIndex(projectID: projectID)
        XCTAssertEqual(files.map(\.path), ["a.txt"], "消失的文件不得残留在索引里")
        XCTAssertEqual(files.first?.size, 9)
        let single = try await store.fileNode(projectID: projectID, path: "a.txt")
        XCTAssertEqual(single?.contentHash, "h1-new")
        let missing = try await store.fileNode(projectID: projectID, path: "b.txt")
        XCTAssertNil(missing)
    }

    func testFullSQLiteImportPreservesPriorIndexAndPendingRecord() async throws {
        let previous = node("old.txt", size: 1, hash: "old")
        try await store.replaceFileIndex(projectID: projectID, files: [previous], snapshotID: "old")
        var pending = SnapshotRecordV3(
            snapshotID: "new", projectID: projectID, createdAt: Date(), rootNodeID: "root",
            fileCount: 3_000, totalBytes: 3_000, uploadState: .uploaded, manifestPayloadHash: "confirmed-manifest"
        )
        try await store.upsertSnapshotRecord(pending)
        let staging = try ProjectScanStaging(excluding: directory)
        for batch in 0..<6 {
            let files = (0..<500).map { offset in
                let value = "\(batch)-\(offset)"
                return node("folder/\(value).txt", size: 1, hash: value)
            }
            try staging.stageCommittedFiles(files, keyVersion: 1)
        }

        // SQLite returns SQLITE_FULL without filling the test Mac's volume.
        let pages = try await store.scalarInt("PRAGMA page_count")
        _ = try await store.scalarInt("PRAGMA max_page_count=\(pages)")
        pending.commitState = .committed
        do {
            try await store.importCommittedIndex(pending, from: staging.databaseURL)
            XCTFail("The write exceeded the isolated SQLite page allowance")
        } catch let error as PersistenceError {
            guard case .statementFailed(let detail) = error else { return XCTFail("unexpected error \(error)") }
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("full"), detail)
        }
        let files = try await store.fileIndex(projectID: projectID)
        let record = try await store.snapshotRecord(pending.snapshotID)
        XCTAssertEqual(files, [previous])
        XCTAssertEqual(record?.commitState, .pending)
    }

    func testInitialBulkIndexImportRollsBackAndRestoresWAL() async throws {
        let staging = try ProjectScanStaging(excluding: directory)
        for batch in 0..<100 {
            let files = (0..<500).map { offset in
                FileNode(path: "file-\(batch * 500 + offset)", kind: .file, size: 0)
            }
            try staging.stageCommittedFiles(files, keyVersion: 1)
        }
        var record = SnapshotRecordV3(
            snapshotID: "first", projectID: projectID, createdAt: Date(), rootNodeID: "root",
            fileCount: 50_000, totalBytes: 0, uploadState: .uploaded, manifestPayloadHash: "confirmed"
        )
        try await store.upsertSnapshotRecord(record)
        record.commitState = .committed
        try await store.exec("""
            CREATE TEMP TRIGGER first_import_injected_failure BEFORE INSERT ON v3_file_index
            WHEN NEW.relative_path = 'file-25000'
            BEGIN
                SELECT CASE (SELECT journal_mode FROM pragma_journal_mode)
                    WHEN 'delete' THEN RAISE(ABORT, 'first import interrupted')
                    ELSE RAISE(ABORT, 'first import used unexpected journal mode') END;
            END
            """)
        do {
            try await store.importCommittedIndex(record, from: staging.databaseURL)
            XCTFail("injected initial import failure did not abort")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("first import interrupted"), "\(error)")
        }
        let afterFailure = try await store.fileIndexCount(projectID: projectID)
        let pending = try await store.snapshotRecord(record.snapshotID)
        XCTAssertEqual(afterFailure, 0)
        XCTAssertEqual(pending?.commitState, .pending)
        let walRestored = try await store.scalarInt("SELECT COUNT(*) FROM pragma_journal_mode WHERE journal_mode = 'wal'")
        XCTAssertEqual(walRestored, 1)

        try await store.exec("DROP TRIGGER first_import_injected_failure")
        try await store.importCommittedIndex(record, from: staging.databaseURL)
        let count = try await store.fileIndexCount(projectID: projectID)
        let committed = try await store.snapshotRecord(record.snapshotID)
        XCTAssertEqual(count, 50_000)
        XCTAssertEqual(committed?.commitState, .committed)
    }

    func testFileIndexUpgradeRetainsLegacyPayloads() async throws {
        let expected = node("legacy.txt", size: 16, hash: "legacy-hash")
        try await store.replaceFileIndex(projectID: projectID, files: [expected], snapshotID: "legacy-snap")
        try await store.upsert(
            "UPDATE v3_file_index SET file_identity = ?, file_hash = ? WHERE project_id = ?",
            [.text("legacy-hash"), .text("legacy-hash"), .text(projectID.uuidString)]
        )
        try await store.exec("""
            CREATE INDEX idx_v3_file_snapshot ON v3_file_index(project_id, last_snapshot_id);
            PRAGMA user_version=5;
            """)
        await store.close()
        store = try SQLiteStore(path: directory.appendingPathComponent("codetime.sqlite").path)

        let upgraded = try await store.fileIndex(projectID: projectID)
        XCTAssertEqual(upgraded, [expected])
        let retiredIndexes = try await store.query(
            "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_v3_file_snapshot'", []
        )
        XCTAssertTrue(retiredIndexes.isEmpty)
    }

    func testOpeningCurrentFileIndexDoesNotRequireWriteLock() async throws {
        try await store.exec("BEGIN IMMEDIATE;")
        let reader = try SQLiteStore(path: directory.appendingPathComponent("codetime.sqlite").path)
        await reader.close()
        try await store.exec("ROLLBACK;")
    }

    func testFileIndexPagesUseAnExclusiveProjectPathCursor() async throws {
        let paths = ["a.txt", "src/Z.swift", "src/é.swift", "界.txt"]
        try await store.replaceFileIndex(
            projectID: projectID,
            files: paths.reversed().map { node($0, size: 1, hash: "hash") },
            snapshotID: "current"
        )
        try await store.replaceFileIndex(
            projectID: UUID(), files: [node("b.txt", size: 1, hash: "hash")], snapshotID: "other"
        )

        let first = try await store.fileNodes(projectID: projectID, after: nil, limit: 2)
        let second = try await store.fileNodes(projectID: projectID, after: first.last?.path, limit: 2)
        let end = try await store.fileNodes(projectID: projectID, after: second.last?.path, limit: 2)
        XCTAssertEqual(first.map(\.path), Array(paths.prefix(2)))
        XCTAssertEqual(second.map(\.path), Array(paths.suffix(2)))
        XCTAssertTrue(end.isEmpty)
    }

    func testCompactFileIndexReadsLegacyAndCompactRowsTogether() async throws {
        let legacy = node("a-legacy.txt", size: 1, hash: "legacy")
        let current = node("b-current.txt", size: 2, hash: String(repeating: "A", count: 64))
        try await store.replaceFileIndex(projectID: projectID, files: [current, legacy], snapshotID: "current")
        let json = try JSONEncoder().encode(current)
        let payload = LocalIndexPayload.compact(json)
        XCTAssertLessThan(payload.count, json.count)
        XCTAssertEqual(try LocalIndexPayload.json(payload), json)
        XCTAssertThrowsError(try LocalIndexPayload.json(payload.prefix(8)))
        try await store.upsert("UPDATE v3_file_index SET payload = ? WHERE project_id = ? AND relative_path = ?", [
            .blob(payload), .text(projectID.uuidString), .text(current.path),
        ])

        let full = try await store.fileIndex(projectID: projectID)
        let page = try await store.fileNodes(projectID: projectID, after: legacy.path, limit: 1)
        let file = try await store.fileNode(projectID: projectID, path: current.path)
        XCTAssertEqual(full, [legacy, current])
        XCTAssertEqual(page, [current])
        XCTAssertEqual(file, current)
    }

    func testChunkIndexReadsLegacyPayloadAndColumnBackedRecord() async throws {
        let legacy = ChunkRecordV3(objectID: "legacy", plaintextSize: 30, storedSize: 41, keyVersion: 1)
        let current = ChunkRecordV3(
            objectID: "current", plaintextSize: 50, storedSize: 70, keyVersion: 2,
            packID: "pack", packOffset: 128, verifiedAt: Date(timeIntervalSince1970: 1234)
        )
        try await store.upsertChunks([legacy, current])
        try await store.upsert("UPDATE v3_chunk_index SET payload = ? WHERE object_id = ?", [
            .blob(LocalIndexPayload.columnBackedChunk), .text(current.objectID),
        ])

        let records = try await store.chunkRecords([legacy.objectID, current.objectID])
        let single = try await store.chunkRecord(current.objectID)
        XCTAssertEqual(records, [legacy.objectID: legacy, current.objectID: current])
        XCTAssertEqual(single, current)
    }

    func testCT152_ChunkIndexAnswersWhatIsAlreadyKnown() async throws {
        let chunks = [
            ChunkRecordV3(objectID: "obj-1", plaintextSize: 100, storedSize: 80, keyVersion: 1),
            ChunkRecordV3(objectID: "obj-2", plaintextSize: 200, storedSize: 150, keyVersion: 1),
        ]
        try await store.upsertChunks(chunks)

        let known = try await store.knownObjectIDs(["obj-1", "obj-2", "obj-3"])
        XCTAssertEqual(known, ["obj-1", "obj-2"])

        // Upsert keeps the record and can upgrade it to verified.
        try await store.markChunkVerified("obj-1")
        let record = try await store.chunkRecord("obj-1")
        XCTAssertNotNil(record?.verifiedAt)
        XCTAssertEqual(record?.plaintextSize, 100)

        let total = try await store.chunkBytes()
        XCTAssertEqual(total, 230)
        let count = try await store.chunkCount()
        XCTAssertEqual(count, 2)

        try await store.removeChunkRecord("obj-2")
        let after = try await store.knownObjectIDs(["obj-2"])
        XCTAssertTrue(after.isEmpty)
    }

    func testCT152_SnapshotRecordsAreOrderedAndMutable() async throws {
        var older = SnapshotRecordV3(
            snapshotID: "s1", projectID: projectID,
            createdAt: Date(timeIntervalSince1970: 100),
            rootNodeID: "root1", fileCount: 1, totalBytes: 10
        )
        let newer = SnapshotRecordV3(
            snapshotID: "s2", projectID: projectID, parentSnapshotID: "s1",
            createdAt: Date(timeIntervalSince1970: 200),
            rootNodeID: "root2", fileCount: 2, totalBytes: 20
        )
        try await store.upsertSnapshotRecord(older)
        try await store.upsertSnapshotRecord(newer)

        let records = try await store.snapshotRecords(projectID: projectID)
        XCTAssertEqual(records.map(\.snapshotID), ["s2", "s1"], "按时间倒序")
        let latest = try await store.latestSnapshotRecord(projectID: projectID)
        XCTAssertEqual(latest?.snapshotID, "s2")
        XCTAssertEqual(latest?.parentSnapshotID, "s1")

        try await store.updateSnapshotRecord(
            "s1", uploadState: .uploaded, commitState: .committed, manifestPayloadHash: "abc"
        )
        let reloaded = try await store.snapshotRecord("s1")
        older = try XCTUnwrap(reloaded)
        XCTAssertEqual(older.uploadState, .uploaded)
        XCTAssertEqual(older.commitState, .committed)
        XCTAssertEqual(older.manifestPayloadHash, "abc")
        XCTAssertTrue(older.isCommitted)
    }

    func testCT152_PendingUploadsAreDurableAndCounted() async throws {
        let tasks = (1...3).map { index in
            PendingUploadV3(
                taskID: "task-\(index)",
                objectID: "obj-\(index)",
                localPath: "/spool/pending/obj-\(index)",
                remotePath: "/cloud/obj-\(index)",
                fileSize: Int64(index) * 100
            )
        }
        try await store.enqueueUploads(tasks)
        let pending = try await store.pendingUploads(state: .pending)
        XCTAssertEqual(pending.count, 3)
        let bytes = try await store.pendingUploadBytes()
        XCTAssertEqual(bytes, 600)
        let count = try await store.pendingUploadCount()
        XCTAssertEqual(count, 3)

        try await store.updateUploadState("task-1", state: .failed, bumpRetry: true)
        let retried = try await store.pendingUploads().first { $0.taskID == "task-1" }
        XCTAssertEqual(retried?.state, .failed)
        XCTAssertEqual(retried?.retryCount, 1, "重试次数必须持久化")

        try await store.removeUpload("task-2")
        let remaining = try await store.pendingUploadCount()
        XCTAssertEqual(remaining, 2)
    }

    func testCT152_CacheIndexTracksPinnedAndSizes() async throws {
        try await store.upsertCacheEntry(
            CacheEntryV3(key: "pack-a", localPath: "/cache/a", size: 100, pinned: true)
        )
        try await store.upsertCacheEntry(
            CacheEntryV3(key: "pack-b", localPath: "/cache/b", size: 250, pinned: false)
        )
        let all = try await store.cacheEntries()
        XCTAssertEqual(all.count, 2)
        let pinned = try await store.cacheEntries(pinned: true)
        XCTAssertEqual(pinned.map(\.key), ["pack-a"])
        let unpinned = try await store.cacheEntries(pinned: false)
        XCTAssertEqual(unpinned.map(\.key), ["pack-b"])
        let bytes = try await store.cacheBytes()
        XCTAssertEqual(bytes, 350)

        try await store.removeCacheEntry("pack-b")
        let remaining = try await store.cacheBytes()
        XCTAssertEqual(remaining, 100)
    }

    func testCT152_MigrationJournalKeepsLatestPhase() async throws {
        try await store.appendMigrationEvent(MigrationJournalEntryV3(phase: "legacyDetected"))
        try await store.appendMigrationEvent(
            MigrationJournalEntryV3(phase: "nativeBaselineUploading", updatedAt: Date().addingTimeInterval(10))
        )
        let latest = try await store.latestMigrationPhase()
        XCTAssertEqual(latest, "nativeBaselineUploading")
        let events = try await store.migrationEvents()
        XCTAssertEqual(events.count, 2)

        // Same id is an update, not a duplicate row.
        var entry = MigrationJournalEntryV3(phase: "nativeBaselineVerified")
        try await store.appendMigrationEvent(entry)
        entry.phase = "complete"
        try await store.appendMigrationEvent(entry)
        let after = try await store.migrationEvents()
        XCTAssertEqual(after.count, 3)
        let latestAfter = try await store.latestMigrationPhase()
        XCTAssertEqual(latestAfter ?? "", after.first?.phase ?? "")
    }
}
