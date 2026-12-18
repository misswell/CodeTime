import XCTest
import Foundation
@testable import CodeTimeCore
@testable import BackupEngine
@testable import SharedModels

/// The v2 → v3 migration decides "is there anything to migrate?" from the list
/// of ENABLED projects. An install whose only project is disabled used to look
/// identical to a fresh install with no projects at all, so the baseline step
/// returned success without creating anything:
///
///   * `createNativeBaseline()` hit `guard !projects.isEmpty else { return true }`
///   * `verifyNativeBaseline()` passed for the same reason
///   * the journal was then written to `complete`
///
/// The result was a repository with 2962 uploaded objects and 26 packs but zero
/// nodes and zero project commits — a half-migrated state that reported itself
/// finished, with an empty retry queue so nothing ever repaired it. The local
/// legacy copy had already been released at that point.
final class NativeBaselineEmptyProjectSetTests: XCTestCase {

    /// The engine is never exercised on this path: `createNativeBaseline` only
    /// reads the project lists and writes baseline records.
    private func unusedEngine() -> KopiaBackupEngine {
        KopiaBackupEngine(configuration: .init(
            repositoryID: UUID(),
            repositoriesRoot: URL(fileURLWithPath: "/nonexistent/repositories"),
            cacheURL: URL(fileURLWithPath: "/nonexistent/cache"),
            logsURL: URL(fileURLWithPath: "/nonexistent/logs"),
            binaryURL: URL(fileURLWithPath: "/nonexistent/kopia"),
            passwordProvider: StaticPassword("unused")
        ))
    }

    private func coordinator(
        active: [Project],
        all: [Project],
        store: NoopCloudStore = NoopCloudStore(),
        indexed: @escaping @Sendable () async throws -> [String] = { [] },
        actual: @escaping @Sendable () async throws -> Set<String> = { [] },
        rebuilt: @escaping @Sendable (UUID) async throws -> Set<String> = { _ in [] },
        projects: (@Sendable () async throws -> [Project])? = nil,
        made: @escaping @Sendable (Project) async throws -> String? = { _ in "snapshot" }
    ) -> LegacyKopiaCoordinator {
        LegacyKopiaCoordinator(
            engine: unusedEngine(),
            store: store,
            repositoryID: UUID(),
            deviceID: UUID(),
            legacyRoot: URL(fileURLWithPath: "/nonexistent/legacy"),
            snapshotIDs: indexed,
            activeProjects: { active },
            allProjects: projects ?? { all },
            makeNativeBaseline: made,
            verifyNativeSnapshot: { _ in true },
            makeEngineAtRoot: { _ in self.unusedEngine() },
            repositorySnapshotIDs: actual,
            cloudSnapshotIDs: rebuilt
        )
    }

    private func project(enabled: Bool) -> Project {
        Project(
            id: UUID(),
            name: "Only Project",
            rootPath: "/tmp/only-project",
            bookmark: nil,
            enabled: enabled,
            groupName: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    /// No projects at all: nothing to back up, so success is correct.
    func testNoProjectsAtAllIsSuccess() async throws {
        let subject = coordinator(active: [], all: [])
        let ok = try await subject.createNativeBaseline()
        XCTAssertTrue(ok, "全新安装没有项目时，基线步骤应当成功且不做任何事")
    }

    /// Projects exist but every one is disabled: the baseline was NOT created,
    /// so this must fail loudly instead of reporting completion.
    func testProjectsExistButNoneEnabledFailsInsteadOfReportingSuccess() async throws {
        let disabled = project(enabled: false)
        let subject = coordinator(active: [], all: [disabled])

        do {
            let ok = try await subject.createNativeBaseline()
            XCTFail("项目全部未启用时必须报错，实际返回 \(ok) 并把迁移误标为完成")
        } catch let error as CodeTimeError {
            XCTAssertTrue(
                "\(error)".contains("未启用"),
                "错误信息应说明项目未启用，实际：\(error)"
            )
        }
    }

    func testMigrationSnapshotIndexReadFailurePropagates() async throws {
        let subject = coordinator(active: [], all: [], indexed: { throw CocoaError(.fileReadCorruptFile) })
        do {
            _ = try await subject.verifyLegacyCloud()
            XCTFail("快照索引读取错误必须阻断迁移")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
    }

    func testMigrationProjectIndexReadFailurePropagates() async throws {
        let subject = coordinator(
            active: [], all: [], projects: { throw CocoaError(.fileReadCorruptFile) }
        )
        do {
            _ = try await subject.createNativeBaseline()
            XCTFail("项目索引读取错误必须阻断迁移")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
    }

    func testCloudCoverageChecksUnindexedKopiaSnapshotsAndRebuiltContents() async throws {
        for (declared, restored, expected) in [
            ([], [], false),
            (["indexed"], ["indexed"], false),
            (["indexed", "unindexed"], ["indexed"], false),
            (["indexed", "unindexed"], ["indexed", "unindexed"], true),
        ] {
            let generation = CloudGeneration(
                repositoryID: UUID(), deviceID: UUID(), state: .published, snapshotIDs: declared
            )
            let subject = coordinator(
                active: [], all: [],
                store: NoopCloudStore(generations: [generation]),
                indexed: { ["indexed"] },
                actual: { ["indexed", "unindexed"] },
                rebuilt: { _ in Set(restored) }
            )
            let verified = try await subject.verifyLegacyCloud()
            XCTAssertEqual(verified, expected, "声明 \(declared)，实际 \(restored)")
        }
    }

    func testCleanupRechecksPreviouslyVerifiedGeneration() async throws {
        let coverage = CloudCoverageFixture()
        let generation = CloudGeneration(
            repositoryID: UUID(), deviceID: UUID(), state: .published, snapshotIDs: ["old"]
        )
        let subject = coordinator(
            active: [], all: [], store: NoopCloudStore(generations: [generation]),
            actual: { ["old"] }, rebuilt: { _ in await coverage.snapshotIDs }
        )
        let initiallyVerified = try await subject.verifyLegacyCloud()
        XCTAssertTrue(initiallyVerified)
        await coverage.loseCloudObject()
        do {
            try await subject.cleanupLegacyLocal()
            XCTFail("旧云端副本变化后必须阻止清理")
        } catch let error as CodeTimeError {
            guard case .restoreVerificationFailed = error else {
                return XCTFail("应在检查文件系统之前识别云端校验失败，实际：\(error)")
            }
        }
    }

    /// Verification must not pass just because the work list was empty.
    func testVerificationFailsWhenProjectsExistButNoneEnabled() async throws {
        let disabled = project(enabled: false)
        let subject = coordinator(active: [], all: [disabled])
        let verified = try await subject.verifyNativeBaseline()
        XCTAssertFalse(verified, "没有建立任何基线时，校验不得通过")
    }
}

private actor CloudCoverageFixture {
    private(set) var snapshotIDs: Set<String> = ["old"]

    func loseCloudObject() {
        snapshotIDs = []
    }
}

/// Minimal `CloudStore` — the baseline path never publishes.
private struct NoopCloudStore: CloudStore {
    func publish(repositoryId: UUID, generation: CloudGeneration) async throws {}
    var generations: [CloudGeneration] = []
    func listGenerations(repositoryId: UUID) async throws -> [CloudGeneration] { generations }
    func restoreRepository(generationId: UUID, destination: URL) async throws {}
    func verifyGeneration(_ generationId: UUID) async throws -> VerificationResult {
        VerificationResult(
            id: UUID(),
            level: .cloudIntegrity,
            outcome: .failed,
            checkedAt: Date(),
            details: "noop"
        )
    }
    func storageSummary(repositoryId: UUID) async throws -> CloudStorageSummary {
        CloudStorageSummary()
    }
    func cleanup(
        repositoryId: UUID,
        gracePeriod: TimeInterval,
        minimumGenerations: Int
    ) async throws -> CloudCleanupReport {
        CloudCleanupReport(
            deletedObjects: 0,
            freedBytes: 0,
            retainedGenerations: 0,
            skippedReason: "noop",
            plannedDeletes: 0,
            plannedGenerationDeletes: 0
        )
    }
}

private struct StaticPassword: RepositoryPasswordProviding {
    let value: String
    init(_ value: String) { self.value = value }
    func repositoryPassword() throws -> String { value }
}
