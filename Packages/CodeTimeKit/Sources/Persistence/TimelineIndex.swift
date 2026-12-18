import Foundation
import SharedModels

extension SQLiteStore: TimelineDirectoryIndex {
    public func cachedDirectory(projectID: UUID, nodeID: String) throws -> TimelineDirectory? {
        guard let row = try query("""
            SELECT checksum, payload FROM timeline_directories WHERE project_id=? AND node_id=?
            """, [.text(projectID.uuidString), .text(nodeID)]).first,
              case .text(let checksum) = row[0], case .blob(let data) = row[1],
              CanonicalHashing.sha256Hex(data) == checksum,
              let page = try? decode(TimelineDirectory.self, from: data),
              page.nodeID == nodeID else { return nil }
        return page
    }

    public func cacheDirectory(_ page: TimelineDirectory, projectID: UUID) async throws {
        guard !page.nodeID.isEmpty, page.entries.count <= 4096 else { return }
        let data = try encode(page)
        guard data.count <= 1024 * 1024 else { return }
        try transaction {
            try upsert("""
                INSERT OR REPLACE INTO timeline_directories(project_id,node_id,checksum,bytes,payload)
                VALUES (?,?,?,?,?)
                """, [.text(projectID.uuidString), .text(page.nodeID),
                      .text(CanonicalHashing.sha256Hex(data)), .int(Int64(data.count)), .blob(data)])
            // Trim only on overflow. The covering index keeps the count independent of BLOB size.
            if try scalarInt("""
                SELECT count(*) > 2048 OR sum(bytes) > 16777216 FROM timeline_directories
                """) != 0 {
                try exec("""
                    DELETE FROM timeline_directories WHERE rowid IN (
                        SELECT id FROM (
                            SELECT rowid AS id, row_number() OVER (ORDER BY rowid DESC) AS position,
                                   sum(bytes) OVER (ORDER BY rowid DESC) AS total
                            FROM timeline_directories
                        ) WHERE position > 1900 OR total > 15728640
                    );
                    """)
            }
        }
    }
}
