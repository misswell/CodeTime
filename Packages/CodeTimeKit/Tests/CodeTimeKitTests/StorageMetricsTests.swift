import XCTest
@testable import SharedModels

/// The dashboard's byte figures must be available on BOTH storage engines.
///
/// Regression: the cards read `V3StorageStatus` alone, and that status is nil on
/// the legacy Kopia engine by design, so every figure rendered as "—" even
/// though the numbers existed. A missing figure must mean "not measured yet".
final class StorageMetricsTests: XCTestCase {
    // MARK: - Legacy engine (the reported bug)

    func testLegacyEngineReportsRepositoryBytesInsteadOfADash() {
        let metric = StorageMetrics.local(cloudFirstTotal: nil, legacyRepositoryBytes: 7_000)
        XCTAssertEqual(metric.bytes, 7_000)
        XCTAssertEqual(metric.source, .legacyRepository)
        XCTAssertEqual(metric.caption, "本机仓库")
    }

    func testLegacyEngineReportsPublishedCloudBytes() {
        let metric = StorageMetrics.cloud(
            cloudFirstChunkBytes: nil, publishedBytes: 9_790_000_000, cloudConfigured: true
        )
        XCTAssertEqual(metric.bytes, 9_790_000_000)
        XCTAssertEqual(metric.source, .cloudGenerations)
    }

    func testLegacyEngineReportsNewestSnapshotContent() {
        let metric = StorageMetrics.content(
            cloudFirstBytes: nil, cloudFirstFiles: nil,
            newestSnapshotFiles: 25, newestSnapshotBytes: 11_490_000_000
        )
        XCTAssertEqual(metric.bytes, 11_490_000_000)
        XCTAssertEqual(metric.files, 25)
        XCTAssertEqual(metric.caption, "去重前 · 25 个文件")
    }

    func testNewestSnapshotTotalsPicksOneSnapshotPerProject() {
        let first = UUID()
        let second = UUID()
        let totals = StorageMetrics.newestSnapshotTotals(from: [
            (first, Date(timeIntervalSince1970: 100), 3, 300),
            (first, Date(timeIntervalSince1970: 200), 5, 500),   // newest for `first`
            (second, Date(timeIntervalSince1970: 150), 2, 200),
        ])
        XCTAssertEqual(totals?.files, 7)
        XCTAssertEqual(totals?.bytes, 700)
    }

    func testNewestSnapshotTotalsIsNilWithoutSnapshots() {
        XCTAssertNil(StorageMetrics.newestSnapshotTotals(from: []))
    }

    // MARK: - Cloud-first engine still wins when present

    func testCloudFirstEngineUsesItsOwnNumbers() {
        let local = StorageMetrics.local(cloudFirstTotal: 126, legacyRepositoryBytes: 999_999)
        XCTAssertEqual(local.source, .cloudFirst)
        XCTAssertEqual(local.bytes, 126)

        let cloud = StorageMetrics.cloud(
            cloudFirstChunkBytes: 900, publishedBytes: 999_999, cloudConfigured: true
        )
        XCTAssertEqual(cloud.source, .cloudFirst)
        XCTAssertEqual(cloud.bytes, 900)

        let content = StorageMetrics.content(
            cloudFirstBytes: 5_000, cloudFirstFiles: 12,
            newestSnapshotFiles: 1, newestSnapshotBytes: 1
        )
        XCTAssertEqual(content.source, .cloudFirst)
        XCTAssertEqual(content.bytes, 5_000)
        XCTAssertEqual(content.files, 12)
    }

    // MARK: - Honest "not measured yet"

    func testNoSourceMeansUnavailableNotZero() {
        XCTAssertNil(StorageMetrics.local(cloudFirstTotal: nil, legacyRepositoryBytes: nil).bytes)
        XCTAssertEqual(
            StorageMetrics.local(cloudFirstTotal: nil, legacyRepositoryBytes: nil).source,
            .unavailable
        )
        XCTAssertNil(
            StorageMetrics.content(
                cloudFirstBytes: nil, cloudFirstFiles: nil,
                newestSnapshotFiles: nil, newestSnapshotBytes: nil
            ).bytes
        )
    }

    func testCloudDisabledExplainsItInsteadOfLookingEmpty() {
        let metric = StorageMetrics.cloud(cloudFirstChunkBytes: nil, publishedBytes: nil, cloudConfigured: false)
        XCTAssertNil(metric.bytes)
        XCTAssertEqual(metric.caption, "仅本机备份")
    }

    func testCloudConfiguredButNothingPublishedSaysSo() {
        let metric = StorageMetrics.cloud(cloudFirstChunkBytes: nil, publishedBytes: 0, cloudConfigured: true)
        XCTAssertNil(metric.bytes)
        XCTAssertEqual(metric.caption, "等待首次云端发布")
    }
}
