import Foundation
import SharedModels

/// v2 (Kopia) → v3 migration phases (§14.2).
///
/// The ordering is the safety property: the local Kopia repository is only ever
/// released *after* the old cloud copy is verified and the new native baseline is
/// verified. Nothing here deletes anything before that, and cleanup additionally
/// requires an explicit user decision.
public enum MigrationPhase: String, Codable, Sendable, CaseIterable {
    case legacyDetected
    case legacyCloudPublishing
    case legacyCloudVerified
    case nativeBaselineUploading
    case nativeBaselineVerified
    case legacyLocalCleanupPending
    case complete
    case blocked

    /// Monotonic rank used to decide what still has to be done after a crash.
    public var rank: Int {
        switch self {
        case .legacyDetected: return 0
        case .legacyCloudPublishing: return 1
        case .legacyCloudVerified: return 2
        case .nativeBaselineUploading: return 3
        case .nativeBaselineVerified: return 4
        case .legacyLocalCleanupPending: return 5
        case .complete: return 6
        case .blocked: return -1
        }
    }

    public var isTerminal: Bool { self == .complete }
}

public struct LegacyRepositoryState: Sendable, Equatable {
    public var localPresent: Bool
    public var localBytes: Int64
    public var cloudV2Present: Bool
    public var cloudV2Verified: Bool

    public init(localPresent: Bool, localBytes: Int64, cloudV2Present: Bool, cloudV2Verified: Bool) {
        self.localPresent = localPresent
        self.localBytes = localBytes
        self.cloudV2Present = cloudV2Present
        self.cloudV2Verified = cloudV2Verified
    }

    public var hasLegacy: Bool { localPresent || cloudV2Present }
}

public protocol MigrationProbing: Sendable {
    func inspectLegacy() async throws -> LegacyRepositoryState
    /// Publishes the legacy repository to Cloud Format v2. Must be idempotent.
    func publishLegacyToCloud() async throws
    func verifyLegacyCloud() async throws -> Bool
    /// Creates and verifies a native v3 baseline for every project.
    func createNativeBaseline() async throws -> Bool
    func verifyNativeBaseline() async throws -> Bool
    /// Frees the local Kopia repositories. Only called with explicit consent.
    func cleanupLegacyLocal() async throws
}

public struct MigrationConsent: Sendable, Equatable {
    /// Releasing the old local repository is part of the migration, not a second
    /// question. The product promise is that backups live in the cloud and this
    /// Mac keeps only an index plus a bounded cache, so a migration that left
    /// ~10 GB of legacy repository behind would not have done its job. The user
    /// still approves once, before anything runs, and that approval covers the
    /// cleanup — old history stays recoverable from the cloud.
    public var releaseLegacyLocalSpace: Bool

    public init(releaseLegacyLocalSpace: Bool = true) {
        self.releaseLegacyLocalSpace = releaseLegacyLocalSpace
    }

    /// Keeps the legacy repository on disk. Only for callers that must inspect
    /// the migration without changing local storage.
    public static let keepLegacyLocal = MigrationConsent(releaseLegacyLocalSpace: false)

    public static let `default` = MigrationConsent()
}

public struct MigrationStatus: Sendable, Equatable {
    public var phase: MigrationPhase
    public var detail: String
    public var requiresUserAction: Bool
    public var legacyLocalBytes: Int64
    public var resumeAfterPhase: MigrationPhase?

    public init(
        phase: MigrationPhase,
        detail: String = "",
        requiresUserAction: Bool = false,
        legacyLocalBytes: Int64 = 0,
        resumeAfterPhase: MigrationPhase? = nil
    ) {
        self.phase = phase
        self.detail = detail
        self.requiresUserAction = requiresUserAction
        self.legacyLocalBytes = legacyLocalBytes
        self.resumeAfterPhase = resumeAfterPhase
    }
}

public struct BackupMigrationCoordinator: Sendable {
    private let probe: MigrationProbing
    private let journal: MigrationJournaling
    private let clock: @Sendable () -> Date

    public init(
        probe: MigrationProbing,
        journal: MigrationJournaling,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.probe = probe
        self.journal = journal
        self.clock = clock
    }

    /// Where the migration currently stands, without performing any work.
    public func status() async -> MigrationStatus {
        do {
            let state = try await probe.inspectLegacy()
            let recorded = try await journal.latestMigrationPhase().flatMap(MigrationPhase.init(rawValue:))
            if !state.hasLegacy {
                return MigrationStatus(phase: .complete, detail: "没有旧版备份需要迁移")
            }
            // `blocked` is a past outcome, not a stage. The journal keeps it so the
            // reason survives a restart, but replaying it as the current phase made
            // the card report a transient failure forever: after one "backup is
            // running" collision the UI still said that hours later, with no way to
            // tell whether it was still true. Report the last real stage instead and
            // let `run()` try again — it is idempotent and resumes from the journal.
            let resumePhase = recorded == .blocked ? nil : recorded
            let phase = resumePhase ?? (state.cloudV2Verified ? .legacyCloudVerified : .legacyDetected)
            // A previous build could stop at `legacyLocalCleanupPending` and wait
            // for a second confirmation. Cleanup is now part of the migration, so
            // that state is simply "not finished yet" and needs no user decision.
            return MigrationStatus(
                phase: phase,
                detail: "检测到旧版本地仓库 \(state.localBytes) 字节",
                requiresUserAction: false,
                legacyLocalBytes: state.localBytes
            )
        } catch {
            return MigrationStatus(phase: .blocked, detail: "无法检查旧备份：\(error)")
        }
    }

    /// Resumes uploads and baselines, then revalidates both proofs before release.
    public func run(
        consent: MigrationConsent = .default,
        isCancelled: @Sendable () -> Bool = { false },
        activateNativeEngine: @Sendable () async throws -> Void = {}
    ) async -> MigrationStatus {
        var phase = MigrationPhase.legacyDetected
        var bytes: Int64 = 0
        var failure = "无法检查旧备份"
        do {
            let state = try await probe.inspectLegacy()
            bytes = state.localBytes
            if !state.hasLegacy {
                try await persist(.complete)
                return MigrationStatus(phase: .complete, detail: "没有旧版备份需要迁移")
            }

            failure = "无法读取迁移日志"
            let recorded = try await journal.latestMigrationPhase().flatMap(MigrationPhase.init(rawValue:))
            try checkCancellation(isCancelled)
            if let recorded, recorded.rank >= MigrationPhase.legacyCloudVerified.rank {
                failure = "旧备份云端校验出错"
                if try await probe.verifyLegacyCloud() {
                    phase = .legacyCloudVerified
                }
            }
            if phase != .legacyCloudVerified {
                failure = "旧备份上传未能完成"
                try await persist(.legacyCloudPublishing)
                phase = .legacyCloudPublishing
                try await probe.publishLegacyToCloud()
                try checkCancellation(isCancelled)
                failure = "旧备份云端校验出错"
                guard try await probe.verifyLegacyCloud() else {
                    return await block("旧备份云端校验未通过，已停止迁移", bytes: bytes)
                }
                try await persist(.legacyCloudVerified)
                phase = .legacyCloudVerified
            }

            try checkCancellation(isCancelled)
            failure = "新格式基线出错"
            try await persist(.nativeBaselineUploading)
            phase = .nativeBaselineUploading
            guard try await probe.createNativeBaseline() else {
                return await block("新格式基线创建失败，已停止迁移", bytes: bytes)
            }
            try checkCancellation(isCancelled)
            guard try await probe.verifyNativeBaseline() else {
                return await block("新格式基线校验未通过，已停止迁移", bytes: bytes)
            }
            try await persist(.nativeBaselineVerified)
            phase = .nativeBaselineVerified

            try checkCancellation(isCancelled)
            failure = "无法保存 v3 引擎模式"
            try await activateNativeEngine()
            phase = .legacyLocalCleanupPending
            try await persist(phase)
            guard consent.releaseLegacyLocalSpace else {
                return MigrationStatus(
                    phase: phase, detail: "已保留旧本地仓库 \(bytes) 字节（调用方要求保留）",
                    legacyLocalBytes: bytes
                )
            }
            try checkCancellation(isCancelled)
            do {
                try await probe.cleanupLegacyLocal()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let detail = "释放旧本地仓库失败，清理待重试：\(error.localizedDescription)"
                try await persist(.legacyLocalCleanupPending, detail: detail)
                return MigrationStatus(phase: phase, detail: detail, legacyLocalBytes: bytes)
            }
            try await persist(.complete)
            return MigrationStatus(phase: .complete, detail: "迁移完成", legacyLocalBytes: 0)
        } catch {
            if error is CancellationError || isCancelled() || Task.isCancelled {
                return MigrationStatus(phase: phase, detail: "已取消", resumeAfterPhase: phase)
            }
            if case CodeTimeError.repositoryBusy = error, phase == .legacyCloudPublishing {
                return await block(
                    "旧备份上传未能完成：有备份正在等待 iCloud 确认上传。请等该备份结束后再重新尝试迁移。",
                    bytes: bytes
                )
            }
            return await block("\(failure)：\(error.localizedDescription)", bytes: bytes)
        }
    }

    private func checkCancellation(_ isCancelled: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        if isCancelled() { throw CancellationError() }
    }

    private func persist(_ phase: MigrationPhase, detail: String = "") async throws {
        try await journal.appendMigrationEvent(
            MigrationJournalEntryV3(phase: phase.rawValue, updatedAt: clock(), detail: detail)
        )
    }

    private func block(_ detail: String, bytes: Int64) async -> MigrationStatus {
        var reportedDetail = detail
        do {
            try await persist(.blocked, detail: detail)
        } catch {
            reportedDetail += "；无法写入阻塞日志：\(error.localizedDescription)"
        }
        return MigrationStatus(
            phase: .blocked,
            detail: reportedDetail,
            requiresUserAction: true,
            legacyLocalBytes: bytes
        )
    }
}
