import Foundation
import SharedModels

/// Persistent, rebuildable lookup from directory node ID to the pack that holds
/// it. Without this every cold preview re-downloaded node packs until it found
/// the requested node.
extension SQLiteStore: CloudNodePackInventory {
    public func cachedNodePackLocation(
        for nodeID: String,
        deviceID: String
    ) async throws -> CloudNodePackLocation? {
        let rows = try query("""
            SELECT pack_id, byte_offset, byte_length
            FROM v3_node_pack_index WHERE node_id = ? AND device_id = ?
            """, [.text(nodeID), .text(deviceID)])
        guard let row = rows.first,
              case .text(let packID) = row[0],
              case .int(let offset) = row[1],
              case .int(let length) = row[2],
              length > 0, length <= Int64(Int32.max) else { return nil }
        return CloudNodePackLocation(packID: packID, offset: offset, length: Int(length))
    }

    public func cacheNodePackLocations(
        deviceID: String,
        packID: String,
        entries: [ObjectPackFormat.Entry]
    ) async throws {
        guard !deviceID.isEmpty, !packID.isEmpty, !entries.isEmpty, entries.count <= 20_000 else {
            return
        }
        try transaction {
            for entry in entries where entry.offset >= 0 && entry.length >= 0 {
                try upsert("""
                    INSERT OR IGNORE INTO v3_node_pack_index
                        (node_id, device_id, pack_id, byte_offset, byte_length)
                    VALUES (?,?,?,?,?)
                    """, [
                        .text(entry.objectID),
                        .text(deviceID),
                        .text(packID),
                        .int(Int64(entry.offset)),
                        .int(Int64(entry.length)),
                    ])
            }
        }
    }

    public func removeNodePackLocations(deviceID: String, packID: String) async throws {
        try upsert(
            "DELETE FROM v3_node_pack_index WHERE device_id = ? AND pack_id = ?",
            [.text(deviceID), .text(packID)]
        )
    }
}
