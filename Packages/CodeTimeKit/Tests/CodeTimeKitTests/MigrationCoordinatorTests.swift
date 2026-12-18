import XCTest
import Foundation
@testable import BackupEngine
@testable import SharedModels
@testable import CodeTimeCore

/// CT-158: v2 → v3 migration state machine. The tests pin the ordering that
/// matters: nothing local is released before both the old cloud copy and the new
/// baseline are verified, cleanup needs explicit consent, and a crash resumes
/// without re-uploading or deleting early.
final class MigrationCoordinatorTests: XCTestCase {

    final class FakeProbe: MigrationProbing, @unchecked Sendable {
        var state = LegacyRepositoryState(
            localPresent: true, localBytes: 4_000_000_000, cloudV2Present: false, cloudV2Verified: false
        )
        var calls: [String] = []
        var failPublish = false
        var failVerifyLegacy = false
        var failBaseline = false
        var failBaselineVerify = false
        var failCleanup = false

        func inspectLegacy() async throws -> LegacyRepositoryState {
            calls.append("inspect")
            return state
        }

        func publishLegacyToCloud() async throws {
            calls.append("publish")
            if failPublish { throw NSError(domain: "probe", code: 1) }
            state.cloudV2Present = true
        }

        func verifyLegacyCloud() async throws -> Bool {
            calls.append("verifyLegacy")
            if failVerifyLegacy { return false }
            state.cloudV2Verified = true
            return true
        }

        func createNativeBaseline() async throws -> Bool {
            calls.append("baseline")
            if failBaseline { return false }
            return true
        }

        func verifyNativeBaseline() async throws -> Bool {
            calls.append("verifyBaseline")
            if failBaselineVerify { return false }
            return true
        }

        func cleanupLegacyLocal() async throws {
            calls.append("cleanup")
            if failCleanup { throw NSError(domain: "probe", code: 2) }
            state.localPresent = false
            state.localBytes = 0
        }
    }

    final class FakeJournal: MigrationJournaling, @unchecked Sendable {
        var phases: [String] = []
        var records: [UUID: MigrationRecordV3] = [:]
        var failWriting: MigrationPhase?
        var failWritingRecord = false
        private let lock = NSLock()

        func appendMigrationEvent(_ entry: MigrationJournalEntryV3) async throws {
            lock.lock(); defer { lock.unlock() }
            if entry.phase == failWriting?.rawValue { throw CocoaError(.fileWriteOutOfSpace) }
            phases.append(entry.phase)
        }

        func latestMigrationPhase() async throws -> String? {
            lock.lock(); defer { lock.unlock() }
            return phases.last
        }

        func upsertMigrationRecord(_ record: MigrationRecordV3) async throws {
            lock.lock(); defer { lock.unlock() }
            if failWritingRecord { throw CocoaError(.fileWriteOutOfSpace) }
            records[record.projectID] = record
        }

        func migrationRecord(projectID: UUID) async throws -> MigrationRecordV3? {
            lock.lock(); defer { lock.unlock() }
            return records[projectID]
        }

        func migrationRecords(limit: Int) async throws -> [MigrationRecordV3] {
            lock.lock(); defer { lock.unlock() }
            return Array(records.values).sorted { $0.updatedAt > $1.updatedAt }
        }

        func contains(_ phase: MigrationPhase) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return phases.contains(phase.rawValue)
        }
    }

    private func coordinator(_ probe: FakeProbe, _ journal: FakeJournal) -> BackupMigrationCoordinator {
        BackupMigrationCoordinator(probe: probe, journal: journal)
    }

    func testCT178_BaselineRegistryPersistsProjectIDAndSnapshotAcrossRuns() async throws {
        let journal = FakeJournal()
        let projectID = UUID()
        let sourceID = "kopia-repo-1"
        let first = MigrationBaselineRegistry(journal: journal)
        try await first.ensurePending(projectID: projectID, sourceRepositoryID: sourceID)
        var stored = try await journal.migrationRecord(projectID: projectID)
        XCTAssertEqual(stored?.state, .pending)
        XCTAssertNil(stored?.baselineSnapshotID)

        try await first.record("snap-baseline", projectID: projectID, sourceRepositoryID: sourceID)
        stored = try await journal.migrationRecord(projectID: projectID)
        XCTAssertEqual(stored?.state, .baselineCreated)
        XCTAssertEqual(stored?.baselineSnapshotID, "snap-baseline")
        XCTAssertEqual(
            stored?.migrationID,
            MigrationRecordV3.identifier(projectID: projectID, sourceRepositoryID: sourceID)
        )

        // A new process must reuse the persisted baseline, not invent a second
        // migration identity.
        let second = MigrationBaselineRegistry(journal: journal)
        try await second.ensurePending(projectID: projectID, sourceRepositoryID: sourceID)
        let resumed = await second.record(projectID: projectID)
        XCTAssertEqual(resumed?.baselineSnapshotID, "snap-baseline")
        XCTAssertEqual(resumed?.state, .baselineCreated)

        try await second.markVerified(projectID: projectID, sourceRepositoryID: sourceID)
        stored = try await journal.migrationRecord(projectID: projectID)
        XCTAssertEqual(stored?.state, .baselineVerified)
        try await second.markCompleted(projectID: projectID, sourceRepositoryID: sourceID)
        stored = try await journal.migrationRecord(projectID: projectID)
        XCTAssertEqual(stored?.state, .completed)
    }

    func testCT158_NoLegacyMeansNothingToDo() async throws {
        let probe = FakeProbe()
        probe.state = LegacyRepositoryState(localPresent: false, localBytes: 0, cloudV2Present: false, cloudV2Verified: false)
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(consent: MigrationConsent(releaseLegacyLocalSpace: true))

        XCTAssertEqual(status.phase, .complete)
        XCTAssertEqual(probe.calls, ["inspect"], "没有旧数据时不得触发任何云操作")
        XCTAssertFalse(journal.contains(.legacyCloudPublishing))
    }

    func testCT158_HappyPathWithConsentReleasesLegacyLast() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            consent: MigrationConsent(releaseLegacyLocalSpace: true)
        )

        XCTAssertEqual(status.phase, .complete)
        XCTAssertEqual(probe.calls, ["inspect", "publish", "verifyLegacy", "baseline", "verifyBaseline", "cleanup"])
        XCTAssertEqual(journal.phases.last, MigrationPhase.complete.rawValue)
        XCTAssertFalse(probe.state.localPresent)
    }

    /// The default consent now finishes the job. Backups live in the cloud and
    /// this Mac keeps only an index, so stopping to ask "release the old repo?"
    /// a second time would leave the disk full and the migration pointless.
    func testCT158_DefaultConsentReleasesLegacyLocalSpace() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(consent: .default)

        XCTAssertEqual(status.phase, .complete)
        XCTAssertFalse(status.requiresUserAction)
        XCTAssertTrue(probe.calls.contains("cleanup"))
        XCTAssertFalse(probe.state.localPresent)
        XCTAssertTrue(probe.state.cloudV2Verified, "旧备份必须先完成云端校验")
    }

    /// Callers that must inspect the migration without changing local storage can
    /// still opt out explicitly, but that is no longer the default and no longer
    /// asks the user to decide later.
    func testCT158_ExplicitKeepLegacyLeavesTheRepositoryAndNeedsNoUserAction() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(consent: .keepLegacyLocal)

        XCTAssertEqual(status.phase, .legacyLocalCleanupPending)
        XCTAssertFalse(status.requiresUserAction, "不再要求用户二次确认")
        XCTAssertEqual(status.legacyLocalBytes, 4_000_000_000)
        XCTAssertFalse(probe.calls.contains("cleanup"), "明确要求保留时不得删除")
        XCTAssertTrue(probe.state.localPresent)
    }

    func testCT158_PublishFailureBlocksBeforeTouchingAnythingLocal() async throws {
        let probe = FakeProbe()
        probe.failPublish = true
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            consent: MigrationConsent(releaseLegacyLocalSpace: true)
        )

        XCTAssertEqual(status.phase, .blocked)
        XCTAssertTrue(status.requiresUserAction)
        XCTAssertFalse(probe.calls.contains("cleanup"))
        XCTAssertFalse(probe.calls.contains("baseline"), "旧备份未上云前不得迁移")
        XCTAssertTrue(probe.state.localPresent, "失败路径必须保留旧仓库")
        XCTAssertTrue(journal.contains(.blocked))
    }

    func testCT158_ResumesAfterCrashInsteadOfReuploading() async throws {
        let probe = FakeProbe()
        probe.state.cloudV2Present = true
        probe.state.cloudV2Verified = true
        let journal = FakeJournal()
        // Simulate a crash right after the legacy copy was verified.
        try await journal.appendMigrationEvent(
            MigrationJournalEntryV3(phase: MigrationPhase.legacyCloudVerified.rawValue)
        )

        let status = await coordinator(probe, journal).run(
            consent: MigrationConsent(releaseLegacyLocalSpace: true)
        )

        XCTAssertEqual(status.phase, .complete)
        XCTAssertFalse(probe.calls.contains("publish"), "已完成的步骤不得重复执行")
        XCTAssertTrue(probe.calls.contains("verifyLegacy"), "恢复执行前必须重新验证云端覆盖")
        XCTAssertTrue(probe.calls.contains("baseline"))
    }

    func testCT158_BaselineFailureBlocksAndKeepsLegacy() async throws {
        let probe = FakeProbe()
        probe.failBaselineVerify = true
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            consent: MigrationConsent(releaseLegacyLocalSpace: true)
        )

        XCTAssertEqual(status.phase, .blocked)
        XCTAssertFalse(probe.calls.contains("cleanup"), "新基线未验证前不得释放旧仓库")
        XCTAssertTrue(probe.state.localPresent)
    }

    func testCT158_CleanupFailureKeepsCleanupPending() async throws {
        let probe = FakeProbe()
        probe.failCleanup = true
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            consent: MigrationConsent(releaseLegacyLocalSpace: true)
        )

        XCTAssertEqual(status.phase, .legacyLocalCleanupPending)
        XCTAssertTrue(status.detail.contains("释放旧本地仓库失败"))
        XCTAssertTrue(probe.state.localPresent)
    }

    func testCleanupCheckpointWriteFailurePreservesLegacy() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        journal.failWriting = .legacyLocalCleanupPending
        let status = await coordinator(probe, journal).run()
        XCTAssertEqual(status.phase, .blocked)
        XCTAssertTrue(probe.state.localPresent)
        XCTAssertFalse(probe.calls.contains("cleanup"))
    }

    func testBaselineRecordWriteFailureDoesNotCreateAnInMemoryRecord() async throws {
        let journal = FakeJournal()
        journal.failWritingRecord = true
        let registry = MigrationBaselineRegistry(journal: journal)
        let projectID = UUID()
        do {
            try await registry.ensurePending(projectID: projectID, sourceRepositoryID: "source")
            XCTFail("无法持久化基线时必须返回错误")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteOutOfSpace)
        }
        let record = await registry.record(projectID: projectID)
        XCTAssertNil(record)
    }

    func testCancelledAfterBaselineVerificationPreservesLegacy() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            isCancelled: { journal.contains(.nativeBaselineVerified) }
        )
        XCTAssertEqual(status.resumeAfterPhase, .nativeBaselineVerified)
        XCTAssertTrue(probe.state.localPresent)
        XCTAssertFalse(probe.calls.contains("cleanup"))
    }

    func testEngineSwitchFailurePreservesLegacy() async throws {
        let probe = FakeProbe()
        let journal = FakeJournal()
        let status = await coordinator(probe, journal).run(
            activateNativeEngine: { throw CocoaError(.fileWriteOutOfSpace) }
        )
        XCTAssertEqual(status.phase, .blocked)
        XCTAssertTrue(probe.state.localPresent)
        XCTAssertFalse(probe.calls.contains("cleanup"))
    }

    func testCT158_StatusReflectsPendingCleanupWithoutRunningWork() async throws {
        let probe = FakeProbe()
        probe.state.cloudV2Present = true
        probe.state.cloudV2Verified = true
        let journal = FakeJournal()
        try await journal.appendMigrationEvent(
            MigrationJournalEntryV3(phase: MigrationPhase.legacyLocalCleanupPending.rawValue)
        )

        let status = await coordinator(probe, journal).status()
        XCTAssertEqual(status.phase, .legacyLocalCleanupPending)
        XCTAssertFalse(status.requiresUserAction, "清理是迁移的一部分，不再要求二次确认")
        XCTAssertEqual(probe.calls, ["inspect"], "status 不得执行任何迁移步骤")
    }

    /// A recorded `blocked` is a past outcome, not a current stage.
    ///
    /// Replaying it made the migration card report a transient failure forever:
    /// one "backup is running" collision left the UI saying that hours later, with
    /// no way to tell whether it was still true, and "重新尝试" looked like it did
    /// nothing because the card never left that state.
    func testBlockedJournalEntryDoesNotStickAsCurrentStatus() async throws {
        let probe = FakeProbe()
        probe.state.cloudV2Present = true
        probe.state.cloudV2Verified = true
        let journal = FakeJournal()
        try await journal.appendMigrationEvent(
            MigrationJournalEntryV3(phase: MigrationPhase.blocked.rawValue, detail: "备份/恢复任务正在运行")
        )

        let status = await coordinator(probe, journal).status()

        XCTAssertNotEqual(status.phase, .blocked, "历史阻塞记录不得作为当前状态回放")
        XCTAssertEqual(status.phase, .legacyCloudVerified, "应回到最后一个真实完成的阶段")
        XCTAssertFalse(status.requiresUserAction)
        XCTAssertEqual(probe.calls, ["inspect"], "status 不得执行任何迁移步骤")
    }
}
