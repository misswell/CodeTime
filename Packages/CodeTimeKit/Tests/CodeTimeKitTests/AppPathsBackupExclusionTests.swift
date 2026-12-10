import XCTest
import Foundation
@testable import CodeTimeCore

/// Time Machine must not back up the app's own data. Temvra keeps its encrypted
/// backup in iCloud; a second local copy pins the blocks iCloud just released,
/// which is how the startup disk filled even though the product evicted what it
/// could.
final class AppPathsBackupExclusionTests: XCTestCase {

    private func isExcluded(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup ?? false
    }

    func testAppDataDirectoryIsExcludedFromSystemBackup() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apppaths-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths(root: root)
        try paths.createDirectories()

        XCTAssertTrue(
            try isExcluded(paths.root),
            "应用数据目录必须排除在系统备份之外，否则快照会钉住 iCloud 已释放的空间"
        )
        XCTAssertTrue(
            try isExcluded(paths.lifecycleDir),
            "生命周期锁目录同样不得进入系统备份"
        )
    }

    /// Stamping the same directory twice must stay a no-op, because every
    /// launch re-applies the exclusion.
    func testExclusionIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("apppaths-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths(root: root)
        try paths.createDirectories()
        paths.excludeFromSystemBackup()

        XCTAssertTrue(try isExcluded(paths.root), "重复打标记不得清除排除")
    }
}
