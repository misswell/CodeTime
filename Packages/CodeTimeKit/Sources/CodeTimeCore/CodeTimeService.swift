import Foundation
import Darwin
import SharedModels
import Persistence
import CodeTimeSecurity
import BackupEngine
import CloudMirrorStore
import GitIntegration
import Diagnostics

public struct SnapshotPublicationPending: LocalizedError, Sendable {
    public var errorDescription: String? {
        "快照正在发布到 iCloud，请在发布完成后再校验。"
    }
}

public struct BootstrapReport: Sendable {
    public var recoveryKeyText: String?
    public var secretsWereCreated: Bool
    public var device: DeviceIdentity
    public var repository: RepositoryRecord
    public var kopiaVersion: String?
    public var recoveredInterruptedJobs: Int
    public var settings: AppSettings

    public init(
        recoveryKeyText: String?,
        secretsWereCreated: Bool,
        device: DeviceIdentity,
        repository: RepositoryRecord,
        kopiaVersion: String?,
        recoveredInterruptedJobs: Int,
        settings: AppSettings
    ) {
        self.recoveryKeyText = recoveryKeyText
        self.secretsWereCreated = secretsWereCreated
        self.device = device
        self.repository = repository
        self.kopiaVersion = kopiaVersion
        self.recoveredInterruptedJobs = recoveredInterruptedJobs
        self.settings = settings
    }
}

public struct BackupOutcome: Sendable {
    public var snapshot: Snapshot
    public var cloudError: String?

    public init(snapshot: Snapshot, cloudError: String? = nil) {
        self.snapshot = snapshot
        self.cloudError = cloudError
    }

    public var cloudPublishPending: Bool {
        cloudError == nil && snapshot.cloudState == .pending
    }
}

/// What the v2→v3 baseline would cost before anything is uploaded. Shown to the
/// user before migration starts; the v3 baseline is an additional cloud copy
/// while the old v2 history is retained.
public struct MigrationCapacityEstimate: Sendable, Equatable {
    public var projectCount: Int
    public var estimatedUploadBytes: Int64
    public var legacyLocalBytes: Int64
    public var legacyCloudBytes: Int64
    public var detail: String

    public init(
        projectCount: Int = 0,
        estimatedUploadBytes: Int64 = 0,
        legacyLocalBytes: Int64 = 0,
        legacyCloudBytes: Int64 = 0,
        detail: String = ""
    ) {
        self.projectCount = projectCount
        self.estimatedUploadBytes = estimatedUploadBytes
        self.legacyLocalBytes = legacyLocalBytes
        self.legacyCloudBytes = legacyCloudBytes
        self.detail = detail
    }
}

/// Local-space accounting for the v3 engine (§13.1). Spool and cache are kept
/// separate: only the download cache is ever safe to clear.
public struct V3StorageStatus: Sendable, Equatable {
    public var pendingTasks: Int
    public var pendingBytes: Int64
    public var pendingSnapshotPublishes: Int
    public var spoolFileBytes: Int64
    public var spoolSoftLimitBytes: Int64
    public var oldestPendingAt: Date?
    public var cacheBytes: Int64
    public var metadataBytes: Int64
    public var indexedChunkBytes: Int64
    public var cacheBudgetBytes: Int64
    public var isSpoolOversized: Bool
    /// Bytes this Mac currently holds for cloud backup packs (materialized
    /// iCloud copies). Released copies are not counted.
    public var localCloudBytes: Int64
    /// Files whose local copies are still materialized.
    public var localCloudFiles: Int
    /// Bytes of the newest committed snapshot per project, before deduplication.
    public var backupContentBytes: Int64
    public var backupContentFiles: Int

    /// Everything this app occupies on the local disk.
    public var localTotalBytes: Int64 {
        localCloudBytes + cacheBytes + spoolFileBytes + metadataBytes
    }

    public init(
        pendingTasks: Int = 0,
        pendingBytes: Int64 = 0,
        pendingSnapshotPublishes: Int = 0,
        spoolFileBytes: Int64 = 0,
        spoolSoftLimitBytes: Int64 = 0,
        oldestPendingAt: Date? = nil,
        cacheBytes: Int64 = 0,
        metadataBytes: Int64 = 0,
        indexedChunkBytes: Int64 = 0,
        cacheBudgetBytes: Int64 = 0,
        isSpoolOversized: Bool = false,
        localCloudBytes: Int64 = 0,
        localCloudFiles: Int = 0,
        backupContentBytes: Int64 = 0,
        backupContentFiles: Int = 0
    ) {
        self.pendingTasks = pendingTasks
        self.pendingBytes = pendingBytes
        self.pendingSnapshotPublishes = pendingSnapshotPublishes
        self.spoolFileBytes = spoolFileBytes
        self.spoolSoftLimitBytes = spoolSoftLimitBytes
        self.oldestPendingAt = oldestPendingAt
        self.cacheBytes = cacheBytes
        self.metadataBytes = metadataBytes
        self.indexedChunkBytes = indexedChunkBytes
        self.cacheBudgetBytes = cacheBudgetBytes
        self.isSpoolOversized = isSpoolOversized
        self.localCloudBytes = localCloudBytes
        self.localCloudFiles = localCloudFiles
        self.backupContentBytes = backupContentBytes
        self.backupContentFiles = backupContentFiles
    }
}

public struct RestoreRequest: Sendable {
    public var projectID: UUID
    public var snapshotID: String
    public var relativePath: String?
    public var mode: RestoreMode
    public var destination: URL

    public init(projectID: UUID, snapshotID: String, relativePath: String?, mode: RestoreMode, destination: URL) {
        self.projectID = projectID
        self.snapshotID = snapshotID
        self.relativePath = relativePath
        self.mode = mode
        self.destination = destination
    }
}

public struct CloudRecoveryResult: Sendable {
    public var repositoryID: UUID
    public var generationID: UUID
    public var sourcePaths: [String]
    public var repositoryURL: URL
    public var restoreJobID: UUID?
    public var report: RestoreReport?

    public init(
        repositoryID: UUID,
        generationID: UUID,
        sourcePaths: [String],
        repositoryURL: URL,
        restoreJobID: UUID? = nil,
        report: RestoreReport? = nil
    ) {
        self.repositoryID = repositoryID
        self.generationID = generationID
        self.sourcePaths = sourcePaths
        self.repositoryURL = repositoryURL
        self.restoreJobID = restoreJobID
        self.report = report
    }
}

public struct DashboardState: Sendable {    public var projects: [Project]
    public var snapshots: [Snapshot]
    public var snapshotCount: Int
    public var activity: [ActivityEvent]
    public var cloudSummary: CloudStorageSummary?
    public var settings: AppSettings
    public var lastBackupAt: Date?
    public var diagnostics: DiagnosticsReport
}

private struct StaticMasterKey: MasterKeyProviding {
    let key: Data
    func masterKey() throws -> Data { key }
}

private struct StaticPassword: RepositoryPasswordProviding {
    let password: String
    func repositoryPassword() throws -> String { password }
}

public enum CloudLocation {
    /// CT-129: the ONE container identifier used by the app. It must match
    /// `Apps/CodeTime/CodeTime.entitlements`; the identifier is never taken from
    /// the default container, so a misconfigured profile fails loudly instead of
    /// silently writing to another app's container.
    public static var containerIdentifier: String { CloudSetupService.containerIdentifier }

    public static func iCloudDocuments() async -> URL? {
        do {
            return try await CloudProviderIO.run(
                lane: .providerMetadata,
                timeout: CloudProviderIO.defaultMetadataTimeout
            ) {
                FileManager.default
                    .url(forUbiquityContainerIdentifier: containerIdentifier)?
                    .appendingPathComponent("Documents", isDirectory: true)
            }
        } catch {
            return nil
        }
    }

    public static func iCloudStorageRoot() async -> URL? {
        await iCloudDocuments()?.appendingPathComponent(CloudSetupService.storageFolderName, isDirectory: true)
    }
}

public actor CodeTimeService {
    public nonisolated let paths: AppPaths
    public nonisolated let database: SQLiteStore
    public nonisolated let keychain: KeychainStore
    public nonisolated let logger: FileLogger
    public nonisolated let gitInspector: GitInspector
    /// Cross-process backup/restore vs maintenance exclusion.
    public nonisolated let operationLeases: OperationLeaseManager

    private let kopiaBinaryURL: URL?
    private var device: DeviceIdentity?
    private var repository: RepositoryRecord?
    private var engineCache: KopiaBackupEngine?
    /// Cloud Format v3 stack. It shares the same Keychain master key and device
    /// ID, but has no local repository: objects live in iCloud only.
    private var v3StoreCache: CloudObjectStoreV3?
    private var v3SourceCache: CloudMultiDeviceStoreV3?
    private var v3QueueCache: UploadQueue?
    private var v3AdapterCache: CloudFirstEngineAdapter?
    private var v3StoreRootCache: URL?
    private var v3StoreCoordinatedCache: Bool?
    private var localCopyUsageCache: (root: URL, at: Date, snapshot: LocalCopyUsage.Snapshot)?
    private var excludedV3StorageRoots: Set<String> = []
    private var v3RestoreCache: DiskChunkCache?
    private var v3RuntimeFingerprint: RuntimeConfigurationFingerprint?
    private var v3IndexRecovery: Task<Bool, Never>?
    private var v3IndexRetryTimer: Task<Void, Never>?
    private var v3PublishTask: Task<CloudSnapshotPublishReport?, Never>?
    private var v3PublishTaskID: UUID?
    private var v3PublishRescheduleRequested = false
    /// One lease table for every store that reads/writes the same iCloud
    /// namespace. Separate instances cannot see each other's readers/writers.
    private let v3LeaseManager = LocalCopyLeaseManager()
    /// A downloaded legacy repository used to browse/restore old versions after
    /// the local Kopia repository was released (§14.4). Released when idle.
    private var legacyRecoveryEngine: KopiaBackupEngine?
    private var legacyRecoveryRoot: URL?
    private var legacyRecoveryLastUsedAt: Date?
    private var legacyRecoverySnapshotIDs: Set<String> = []
    private var legacyRecoveryConfirmedGenerationID: UUID?
    /// FSEvents monitors (optimization only; periodic scans remain the fallback).
    private var activityMonitors: [UUID: ProjectChangeMonitor] = [:]
    private var activityAccesses: [UUID: SecurityScopedAccess] = [:]
    /// CT-124: injectable hardware-identity anchor (IOPlatformUUID in
    /// production) so tests can simulate a database moving between Macs.
    private let hardwareUUIDProvider: @Sendable () -> String?
    private var activeProjects: Set<UUID> = []
    private var backupGateClosed = false
    private var bootstrapReport: BootstrapReport?
    private var cachedSettings: AppSettings?
    private var repositoryStateCache: RepositoryState = .missing
    private var repositoryWasRegistered = false
    private var mirrorAccess: SecurityScopedAccess?

    enum Keys {
        static let device = "device.identity"
        static let repository = "repository.record"
        static let settings = "app.settings"
        static let lastVerification = "verification.lastRun"
        static let lastCleanup = "cleanup.lastRun"
        static let cloudRecoveryAttempted = "cloud.recovery.attempted"
    }

    public init(
        paths: AppPaths? = nil,
        keychain: KeychainStore = .shared,
        kopiaBinaryURL: URL? = nil,
        hardwareUUIDProvider: (@Sendable () -> String?)? = nil
    ) throws {
        let paths = try paths ?? AppPaths.standard()
        try paths.createDirectories()
        self.paths = paths
        self.database = try SQLiteStore(path: paths.database.path)
        self.keychain = keychain
        self.logger = FileLogger(fileURL: paths.logs.appendingPathComponent("codetime.log"))
        self.gitInspector = GitInspector()
        self.operationLeases = OperationLeaseManager(path: paths.runtimeLease.path)
        self.kopiaBinaryURL = kopiaBinaryURL ?? KopiaBinary.locate()
        self.hardwareUUIDProvider = hardwareUUIDProvider ?? { PlatformIdentity.currentHardwareUUID() }
    }

    deinit {
        for monitor in activityMonitors.values { monitor.stop() }
        for access in activityAccesses.values { access.stop() }
    }

    // MARK: - Bootstrap

    @discardableResult
    public func bootstrap() async throws -> BootstrapReport {
        if let bootstrapReport { return bootstrapReport }

        var settings = try await currentSettings()
        let device = try await loadOrCreateDevice()
        let hadRepository = (try await database.codable(RepositoryRecord.self, forKey: Keys.repository)) != nil
        repositoryWasRegistered = hadRepository
        let repository = try await loadOrCreateRepository()
        self.device = device
        self.repository = repository
        // Never replace credentials when a repository already exists: an unreadable
        // Keychain item must send the user to recovery, not silently mint new keys.
        // Discovery of an existing repository also means secrets must not be
        // minted for it; only a genuinely first-run repository may create keys.
        let secrets = try keychain.ensureSecrets(allowCreation: !repositoryWasRegistered)
        if secrets.isNew {
            await logger.info("已创建新的应用密钥与恢复密钥")
        }

        let usesCloudFirst = settings.engineMode == .cloudFirst
        if usesCloudFirst {
            let cache = v3RestoreCache(settings: settings)
            do {
                let reconciliation = try await cache.reconcile()
                let eviction = try await cache.enforceBudget()
                for reason in [reconciliation.skippedReason, eviction.skippedReason].compactMap({ $0 }) {
                    await logger.warning(reason)
                }
            } catch {
                await logger.warning("无法核对下载缓存：\(error.localizedDescription)")
            }
            // v3 has no local repository; only the cloud namespace is prepared.
            // A legacy repository that still exists is untouched here and stays
            // available until the migration coordinator releases it with consent.
            do {
                let store = try await currentV3Store()
                try await store.prepare(deviceName: Host.current().localizedName ?? "Mac")
                repositoryStateCache = .ready
            } catch {
                repositoryStateCache = .missing
                await logger.error("v3 云端结构不可用：\(error.localizedDescription)")
            }
            _ = await reconcileV3Uploads()
            // Cloud publication can wait on the provider for a long time. Startup
            // starts it independently so the app remains usable while iCloud
            // confirms or retries the encrypted queue.
            await scheduleV3CloudPublish()
            await reconcileV3CommittedIndexes()
            _ = await processV3GCEpochs()
        } else {
        let engine = try await currentEngine()
        // Only an uninitialized repository may be created. Missing, corrupted or
        // half-recovered repositories stay visible as an explicit state; starting the
        // app must not mint a fresh empty repository over unreadable data.
        let state = await engine.repositoryState()
        switch state {
        case .uninitialized:
            if hadRepository {
                // The database says a repository existed, but its directory is gone.
                // Creating a fresh empty one here would silently orphan the old data.
                await logger.error("已登记仓库目录缺失，拒绝自动创建空仓库；请从云端或备份恢复")
            } else {
                do {
                    try await engine.ensureRepository()
                } catch {
                    await logger.error("备份仓库初始化失败：\(error.localizedDescription)")
                }
            }
        case .ready:
            do {
                try await engine.ensureRepository()
            } catch {
                await logger.error("备份仓库初始化失败：\(error.localizedDescription)")
            }
        default:
            await logger.warning("备份仓库状态为 \(state.displayName)，已跳过自动初始化")
        }
        }
        let interrupted = try await database.recoverInterruptedJobs(legacyGrace: 60)
        var requeued = 0
        for id in interrupted {
            guard let job = try await database.job(id: id),
                  job.type == .backup,
                  job.retryCount < RetryPolicy.default.maxAttempts else { continue }
            do {
                try await database.scheduleRetry(
                    job,
                    after: 60,
                    errorClass: job.errorClass ?? .unknown,
                    message: "上次备份被中断，将自动重试"
                )
                requeued += 1
            } catch {
                await logger.error("恢复中断任务失败：\(error.localizedDescription)")
            }
            do {
                try await database.updateProjectRuntime(
                    id: job.projectID,
                    status: .warning,
                    lastError: "上次备份被中断，约 1 分钟后自动重试"
                )
            } catch {
                await logger.warning("更新项目状态失败：\(error.localizedDescription)")
            }
        }
        // Local restore jobs stuck in `running` after a crash are failed here so
        // they never linger as "running" forever.
        do {
            // CT-112: only jobs whose owner is provably gone (or truly legacy
            // unleased rows past the grace window) are reclaimed.
            let reclaimed = try await database.recoverInterruptedRestoreJobs(legacyGrace: 600)
            if !reclaimed.isEmpty {
                await logger.warning("已回收 \(reclaimed.count) 个中断的本地恢复任务")
            }
        } catch {
            await logger.warning("回收中断恢复任务失败：\(error.localizedDescription)")
        }
        // Abandoned cloud-restore staging directories (crash before commit, job
        // already terminal) are reclaimed. Only validated direct children named
        // `restore-*` that no resumable job references are ever touched.
        await reclaimAbandonedRestoreStaging()
        let version = usesCloudFirst ? nil : await KopiaBinary.version(at: engineBinaryURL())
        if !usesCloudFirst {
            let engine = try await currentEngine()
            var bootState = await engine.repositoryState()
            if bootState == .uninitialized, repositoryWasRegistered { bootState = .missing }
            repositoryStateCache = bootState
        }

        if !interrupted.isEmpty {
            do {
                try await recordActivity(ActivityEvent(
                    kind: .agent,
                    level: .warning,
                    message: requeued > 0
                        ? "恢复了 \(requeued) 个中断的备份任务并安排重试"
                        : "恢复了 \(interrupted.count) 个中断的备份任务并标记为未完成"
                ))
            } catch {
                await logger.error("写入活动记录失败：\(error.localizedDescription)")
            }
        }

        // A first run on a machine where the iCloud container is already available
        // gets cloud mirroring by default; the user can turn it off in onboarding.
        if !settings.hasCompletedOnboarding,
           !settings.iCloudEnabled,
           settings.localMirrorPath == nil,
           await CloudLocation.iCloudStorageRoot() != nil {
            settings.iCloudEnabled = true
        }

        settings = try await saveSettings(settings)

        let report = BootstrapReport(
            recoveryKeyText: secrets.isNew ? secrets.recoveryKeyText : nil,
            secretsWereCreated: secrets.isNew,
            device: device,
            repository: repository,
            kopiaVersion: version,
            recoveredInterruptedJobs: interrupted.count,
            settings: settings
        )
        self.cachedSettings = settings
        self.bootstrapReport = report
        try await recordActivity(ActivityEvent(
            kind: .system,
            level: .info,
            message: "Temvra 已启动",
            details: version
        ))
        await syncProjectActivityMonitors()
        return report
    }

    public func bootstrapSummary() -> BootstrapReport? { bootstrapReport }

    public func currentDevice() throws -> DeviceIdentity {
        guard let device else { throw CodeTimeError.repositoryUnavailable("服务尚未初始化") }
        return device
    }

    public func currentRepository() throws -> RepositoryRecord {
        guard let repository else { throw CodeTimeError.repositoryUnavailable("服务尚未初始化") }
        return repository
    }

    private func loadOrCreateDevice() async throws -> DeviceIdentity {
        let currentHardware = hardwareUUIDProvider()
        if let stored = try await database.codable(DeviceIdentity.self, forKey: Keys.device) {
            if let storedUUID = stored.hardwareUUID, let currentHardware, storedUUID != currentHardware {
                // CT-124: Migration Assistant can clone the app data onto a
                // different Mac. The stored identity must never be reused by
                // two machines — mint a fresh one; the previous device's cloud
                // data stays untouched under its own device ID.
                let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                let device = DeviceIdentity(
                    id: UUID(),
                    name: hostName,
                    model: Self.modelIdentifier(),
                    hardwareUUID: currentHardware
                )
                try await database.setCodable(device, forKey: Keys.device)
                await logger.warning(
                    "检测到硬件身份变化：原设备 \(stored.id.uuidString)（\(storedUUID.prefix(8))…）与本机（\(currentHardware.prefix(8))…）不一致，已生成新设备身份 \(device.id.uuidString)；原设备的云端仓库保留"
                )
                return device
            }
            if let currentHardware, stored.hardwareUUID == nil {
                // Adopt the hardware anchor on the first boot after upgrading.
                var adopted = stored
                adopted.hardwareUUID = currentHardware
                try await database.setCodable(adopted, forKey: Keys.device)
                return adopted
            }
            return stored
        }
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let device = DeviceIdentity(
            id: UUID(),
            name: hostName,
            model: Self.modelIdentifier(),
            hardwareUUID: currentHardware
        )
        try await database.setCodable(device, forKey: Keys.device)
        return device
    }

    private func loadOrCreateRepository() async throws -> RepositoryRecord {
        let stored = try await database.codable(RepositoryRecord.self, forKey: Keys.repository)
        let discovered = try RepositoryDiscovery.discover(in: paths.repositories)
        // Single decision point for "which repository do we touch": a registered ID
        // is never silently switched, a matching ID wins even among many, and an
        // unregistered machine adopts exactly one repository or none.
        guard let selected = try RepositoryDiscovery.select(stored: stored, discovered: discovered) else {
            let id = UUID()
            let root = paths.repositories.appendingPathComponent(id.uuidString, isDirectory: true)
            let record = RepositoryRecord(
                id: id,
                path: root.appendingPathComponent("repo", isDirectory: true).path,
                configPath: root.appendingPathComponent("kopia.config").path
            )
            try await persist(repository: record)
            return record
        }

        let root = paths.repositories.appendingPathComponent(selected.id.uuidString, isDirectory: true)
        var normalized = selected
        normalized.path = root.appendingPathComponent("repo", isDirectory: true).path
        normalized.configPath = root.appendingPathComponent("kopia.config").path
        if selected.id == stored?.id {
            // The database already knows this repository; only refresh stale paths.
            if normalized != stored {
                try await persist(repository: normalized)
            }
            return normalized
        }
        // Adopted from disk after the database was lost: secrets must not be minted.
        repositoryWasRegistered = true
        try await persist(repository: normalized)
        return normalized
    }

    private func persist(repository record: RepositoryRecord) async throws {
        try await database.setCodable(record, forKey: Keys.repository)
        try await database.upsertRepository(record)
    }

    private static func modelIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    // MARK: - Engine

    private func engineBinaryURL() -> URL {
        kopiaBinaryURL ?? URL(fileURLWithPath: "/nonexistent/kopia")
    }

    /// Builds a Kopia engine over an arbitrary repository root. The same
    /// credentials apply to a temporary recovery copy (§14.4).
    private func makeKopiaEngine(
        repositoriesRoot: URL,
        cacheURL: URL,
        logsURL: URL
    ) async throws -> KopiaBackupEngine {
        guard let repository else {
            throw CodeTimeError.repositoryUnavailable("服务尚未初始化")
        }
        guard let binary = kopiaBinaryURL else {
            throw CodeTimeError.kopiaNotFound
        }
        let settings = try await currentSettings()
        return KopiaBackupEngine(configuration: .init(
            repositoryID: repository.id,
            repositoriesRoot: repositoriesRoot,
            cacheURL: cacheURL,
            logsURL: logsURL,
            binaryURL: binary,
            passwordProvider: keychain,
            gitProvider: gitInspector,
            defaultParallelism: settings.performance.backupParallelism
        ))
    }

    private func currentEngine() async throws -> KopiaBackupEngine {
        if let engineCache { return engineCache }
        let engine = try await makeKopiaEngine(
            repositoriesRoot: paths.repositories,
            cacheURL: paths.cache,
            logsURL: paths.logs
        )
        engineCache = engine
        return engine
    }

    private func rebuildEngine() {
        v3PublishTask?.cancel()
        v3PublishTask = nil
        v3PublishTaskID = nil
        v3PublishRescheduleRequested = false
        engineCache = nil
        if let root = legacyRecoveryRoot {
            try? FileManager.default.removeItem(at: root)
        }
        clearLegacyRecoveryState()
        v3StoreCache = nil
        v3SourceCache = nil
        v3QueueCache = nil
        v3AdapterCache = nil
        v3StoreRootCache = nil
        v3RuntimeFingerprint = nil
        v3RestoreCache = nil
    }

    /// A cached Store/Queue/Source/Adapter set is only valid for the exact
    /// configuration that produced it. In-flight uploads keep their old queue
    /// alive until they settle (the spool and journal are durable); new work gets
    /// a fresh, internally consistent stack.
    private func ensureV3Runtime(settings: AppSettings) async throws -> RuntimeConfigurationFingerprint {
        let fingerprint = RuntimeConfigurationFingerprint(
            settings: settings,
            deviceID: try currentDevice().id.uuidString
        )
        if let previous = v3RuntimeFingerprint, previous != fingerprint {
            v3PublishTask?.cancel()
            v3PublishTask = nil
            v3PublishTaskID = nil
            v3PublishRescheduleRequested = false
            await logger.info(
                "运行配置已变化（\(previous.storageMode)/\(previous.engineMode) → "
                + "\(fingerprint.storageMode)/\(fingerprint.engineMode)），重建 v3 运行实例"
            )
            v3StoreCache = nil
            v3SourceCache = nil
            v3QueueCache = nil
            v3AdapterCache = nil
            v3StoreRootCache = nil
            v3StoreCoordinatedCache = nil
            v3RestoreCache = nil
        }
        v3RuntimeFingerprint = fingerprint
        return fingerprint
    }

    /// The identity of the runtime that would serve the current settings. Used by
    /// diagnostics and by tests that prove a settings change cannot reuse old
    /// instances.
    public func currentRuntimeFingerprint() async throws -> RuntimeConfigurationFingerprint {
        try await ensureV3Runtime(settings: try await currentSettings())
    }

    // MARK: - Cloud-first (v3) stack

    /// Root of the v3 namespace. v2 data lives directly under the configured
    /// root; v3 is a sibling `v3/` directory so the two formats can coexist.
    private func v3StorageRoot(settings: AppSettings) async throws -> URL {
        guard let location = try await resolveCloudRoot(settings: settings) else {
            throw CodeTimeError.cloudNotConfigured
        }
        let root = location.root.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let lane: CloudProviderIO.Lane = location.coordinated ? .fileCoordination : .localFilesystem
        try await CloudProviderIO.run(
            lane: lane,
            timeout: location.coordinated
                ? CloudProviderIO.defaultFileTimeout
                : CloudProviderIO.defaultLocalFilesystemTimeout
        ) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        if excludedV3StorageRoots.insert(root.path).inserted {
            // The repository lives in iCloud; a second local copy from Time Machine
            // would pin exactly the blocks the provider just released. Stamping the
            // exclusion is an optimisation and must not block backup/dashboard setup.
            let excludedRoot = root
            let exclusionLane: CloudProviderIO.Lane = location.coordinated
                ? .fileCoordination
                : .localFilesystem
            Task.detached(priority: .utility) { [logger] in
                do {
                    try await CloudProviderIO.run(
                        lane: exclusionLane,
                        timeout: 15
                    ) {
                        AppPaths.markExcludedFromSystemBackup(excludedRoot)
                    }
                } catch {
                    await logger.warning(
                        "未能将备份目录排除出系统备份（不影响备份）：\(error.localizedDescription)"
                    )
                }
            }
        }
        return root
    }

    /// The key this repository is opened with. A passphrase repository derives
    /// the key from the passphrase in the Keychain; an unencrypted repository
    /// has no secret at all.
    func repositoryKey(settings: AppSettings) throws -> RepositoryKey {
        switch settings.keyMode {
        case .generated:
            return RepositoryKey(mode: .generated, masterKey: try keychain.masterKey())
        case .passphrase:
            let passphrase = try keychain.passphrase()
            let derivation = keychain.passphraseDerivation()
                ?? PassphraseDerivation(salt: RepositoryKeyDerivation.randomSaltValue())
            return try RepositoryKeyDerivation.key(
                fromPassphrase: passphrase,
                derivation: derivation
            )
        case .none:
            return .unencrypted
        }
    }

    /// The current key plus every key retired by an encryption-mode switch.
    /// Writes only ever use the first entry; reads try all of them so versions
    /// written before a switch stay readable without being re-uploaded.
    func repositoryKeyRing(settings: AppSettings) throws -> RepositoryKeyRing {
        let key = try repositoryKey(settings: settings)
        let current = RepositoryKeyMaterial(mode: key.mode, masterKey: key.masterKey)
        let local = keychain.keyRingHistory().filter { $0 != current }
        return RepositoryKeyRing(current: current, previous: local)
    }

    func currentV3Store() async throws -> CloudObjectStoreV3 {
        let settings = try await currentSettings()
        _ = try await ensureV3Runtime(settings: settings)
        // `ensureV3Runtime` clears every cached instance whenever the storage,
        // engine, container, mirror, bookmark or device fingerprint changes.
        // Resolving and creating the iCloud directory again on every dashboard
        // refresh was a synchronous provider round-trip that bought nothing.
        if let v3StoreCache { return v3StoreCache }
        let root = try await v3StorageRoot(settings: settings)

        let location = try await resolveCloudRoot(settings: settings)
        let access: CloudFileAccess = location?.coordinated == true
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        let keyRing = try repositoryKeyRing(settings: settings)
        let eviction: ICloudEvictionManager? = location?.coordinated == true
            ? ICloudEvictionManager(reuseIndex: database, masterKey: keyRing.current.masterKey)
            : nil
        let objectValidatorEncoder = ObjectEncoder(keyRing: keyRing)
        let store = CloudObjectStoreV3(
            root: root,
            deviceID: try currentDevice().id.uuidString,
            keyRing: keyRing,
            access: access,
            tracker: location?.tracker ?? NoopUploadTracker(),
            eviction: eviction,
            evictionObserver: { [logger] outcome in
                guard !outcome.isComplete else { return }
                Task {
                    await logger.warning(
                        "iCloud 已备份，但本地副本释放未完成："
                        + "\(outcome.failed.count) 个失败，\(outcome.skippedNotUploaded.count) 个等待上传确认，"
                        + "\(outcome.awaitingRelease.count) 个驱逐请求仍待系统释放"
                        + (outcome.failureCodes.isEmpty ? "" : "（\(outcome.failureCodes.joined(separator: ", "))）")
                    )
                }
            },
            objectValidator: { payload, objectID in
                (try? objectValidatorEncoder.decode(payload, objectID: objectID)) != nil
            },
            leaseManager: v3LeaseManager,
            nodePackInventory: database
        )
        v3StoreCache = store
        v3StoreRootCache = root
        v3StoreCoordinatedCache = location?.coordinated == true
        return store
    }

    /// Releases local copies of cloud backup packs whose upload the provider
    /// already confirmed. Nothing that is not confirmed uploaded is touched, so
    /// the cloud copy always remains.
    public func releaseLocalCloudCopies() async throws -> LocalCopyReleaseReport {
        let settings = try await currentSettings()
        guard settings.engineMode == .cloudFirst else {
            return LocalCopyReleaseReport()
        }
        let root = try await v3StorageRoot(settings: settings)
        localCopyUsageCache = nil
        let report = await ICloudEvictionManager().releaseUploadedCopies(
            in: root, leaseManager: v3LeaseManager
        )
        await logger.info(
            "本地云端副本释放：释放 \(report.released) 个文件（\(report.releasedBytes) 字节），"
            + "已释放 \(report.alreadyReleased) 个，待系统释放 \(report.awaitingRelease) 个，"
            + "使用中跳过 \(report.skippedInUse) 个，未确认上传 \(report.skippedNotUploaded) 个，"
            + "失败 \(report.failed) 个"
        )
        return report
    }

    // MARK: - Encryption mode

    /// The encryption mode the repository on disk actually uses. `format.json` is
    /// the authority: settings are a local preference and may lag behind a switch
    /// made on another Mac.
    public func repositoryEncryptionMode() async -> RepositoryKeyMode? {
        guard let settings = try? await currentSettings(),
              let location = try? await resolveCloudRoot(settings: settings) else { return nil }
        let root = location.root.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let access: any CloudFileAccess = location.coordinated
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        return (try? await CloudObjectStoreV3.readFormatFile(root: root, access: access))??.encryption
    }

    /// Changes how this repository encrypts *new* versions.
    ///
    /// Nothing already published is rewritten or re-uploaded. The key that was
    /// current is sealed under the new key and recorded in `format.json`, so this
    /// Mac and every other Mac can still read every earlier version. A version
    /// written before the switch therefore keeps the protection it was written
    /// with; only versions created after the switch use the new mode.
    @discardableResult
    public func setEncryptionMode(
        _ mode: RepositoryKeyMode,
        passphrase: String? = nil
    ) async throws -> AppSettings {
        let settings = try await currentSettings()
        guard settings.engineMode == .cloudFirst else {
            throw CodeTimeError.unsupported("加密方式只适用于云端优先备份")
        }
        let lease = try operationLeases.acquire(.exclusive, timeout: 60)
        defer { lease.release() }

        let root = try await v3StorageRoot(settings: settings)
        let location = try await resolveCloudRoot(settings: settings)
        let access: any CloudFileAccess = location?.coordinated == true
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        // A fresh install has no format file yet: the mode chosen in onboarding
        // is recorded now and written with the first backup, so "no repository"
        // is a valid starting point rather than an error.
        let format = try await CloudObjectStoreV3.readFormatFile(root: root, access: access)
        let existingMode = format?.encryption ?? settings.keyMode
        let oldRing = try repositoryKeyRing(settings: settings)

        // Build the new key. A passphrase switch needs a non-empty passphrase;
        // the strength requirement is deliberately only "not empty", because the
        // user owns this decision and the dialog states the consequence.
        let newKey: RepositoryKey
        switch mode {
        case .generated:
            // Switching back to the app key reuses the key this Mac already has
            // when there is one; minting a fresh key would be a rotation nobody
            // asked for and would add another entry to the history for nothing.
            if let existing = oldRing.materials.first(where: { $0.mode == .generated }) {
                newKey = RepositoryKey(mode: .generated, masterKey: existing.masterKey)
            } else {
                newKey = RepositoryKey(mode: .generated, masterKey: try RecoveryKey.generate())
            }
        case .passphrase:
            let text = (passphrase ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw RepositoryKeyError.emptyPassphrase }
            newKey = try RepositoryKeyDerivation.key(fromPassphrase: text)
        case .none:
            newKey = .unencrypted
        }

        // Seal every retired key under the new key so old versions stay readable
        // from any Mac. A retired `none` mode has no secret to carry.
        var records = format?.previousKeys ?? []
        let newMaterial = RepositoryKeyMaterial(mode: newKey.mode, masterKey: newKey.masterKey)
        let carried = oldRing.materials.filter { $0 != newMaterial }
        for material in carried {
            // A retired key is only publishable when the new key can seal it. A
            // switch to `none` has no key to seal with, so the record names the
            // old mode without carrying its key: this Mac keeps reading those
            // versions from the Keychain, and another Mac must be given the old
            // recovery key. The dialog states this before the switch happens.
            guard material.mode.isEncrypted, newKey.mode.isEncrypted else {
                records.removeAll { $0.mode == material.mode && $0.sealedKey == nil }
                records.insert(
                    CloudObjectStoreV3.PreviousKeyRecord(mode: material.mode, sealedKey: nil),
                    at: 0
                )
                continue
            }
            let sealed = try CryptoBox.seal(
                material.masterKey,
                masterKey: newKey.masterKey,
                context: CloudObjectStoreV3.previousKeyContext
            )
            records.removeAll { $0.mode == material.mode && $0.sealedKey == sealed }
            records.insert(
                CloudObjectStoreV3.PreviousKeyRecord(mode: material.mode, sealedKey: sealed),
                at: 0
            )
        }

        // Install local secrets first: the format rewrite below is the commit
        // point, and it must never be reachable with a key this Mac cannot read.
        switch mode {
        case .generated:
            try keychain.adoptV3RecoveryKey(newKey.masterKey)
            keychain.removePassphrase()
        case .passphrase:
            try keychain.installPassphraseSecrets(
                masterKey: newKey.masterKey, passphrase: passphrase ?? ""
            )
            if let derivation = newKey.derivation {
                try keychain.storePassphraseDerivation(derivation)
            }
        case .none:
            keychain.removePassphrase()
        }
        let history = RepositoryKeyRing(current: newMaterial, previous: carried).previous
        try keychain.storeKeyRingHistory(history)

        let store = CloudObjectStoreV3(
            root: root,
            deviceID: try currentDevice().id.uuidString,
            keyRing: RepositoryKeyRing(current: newMaterial, previous: carried),
            access: access,
            leaseManager: v3LeaseManager
        )
        if format == nil {
            // First mode choice on a fresh install: create the marker now with
            // the chosen key so the first backup writes under it.
            try await store.prepare(
                deviceName: Host.current().localizedName ?? "Mac",
                keyMode: mode,
                keyDerivation: newKey.derivation,
                passphraseVerifier: newKey.verifier
            )
        } else {
            try await store.rewriteFormatForModeSwitch(
                previousKeys: records,
                keyDerivation: newKey.derivation,
                passphraseVerifier: newKey.verifier
            )
        }

        var updated = settings
        updated.keyMode = mode
        let saved = try await saveSettings(updated)
        rebuildEngine()
        await logger.info("备份加密方式已切换为 \(mode.description)，已有版本保持原有保护方式")
        return saved
    }

    /// Cross-device read side. History written by another Mac is still addressable
    /// after recovery; writes always go to this Mac's namespace.
    func currentV3Source() async throws -> CloudMultiDeviceStoreV3 {
        let settings = try await currentSettings()
        _ = try await ensureV3Runtime(settings: settings)
        if let v3SourceCache {
            return v3SourceCache
        }
        let root = try await v3StorageRoot(settings: settings)
        let location = try await resolveCloudRoot(settings: settings)
        let access: CloudFileAccess = location?.coordinated == true
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        let keyRing = try repositoryKeyRing(settings: settings)
        let source = CloudMultiDeviceStoreV3(
            root: root,
            localDeviceID: try currentDevice().id.uuidString,
            keyRing: keyRing,
            access: access,
            tracker: location?.tracker ?? NoopUploadTracker(),
            eviction: location?.coordinated == true ? ICloudEvictionManager() : nil,
            leaseManager: v3LeaseManager,
            nodePackInventory: database
        )
        v3SourceCache = source
        return source
    }

    func currentUploadQueue() async throws -> UploadQueue {
        let settings = try await currentSettings()
        _ = try await ensureV3Runtime(settings: settings)
        let store = try await currentV3Store()
        if let v3QueueCache { return v3QueueCache }
        let queue = UploadQueue.verifyingV3(
            store: store,
            index: database,
            configuration: UploadQueueConfiguration(
                spoolRoot: paths.spoolPending,
                softLimitBytes: settings.spoolSoftLimitBytes,
                uploadConcurrency: max(1, settings.performance.backupParallelism),
                // The spool lives on the user's startup disk. Claiming the full
                // configured ceiling while the disk is nearly full is how a large
                // project used to fail with `spoolFull` on a Mac with no room
                // left. Free space is the stricter bound; the reserve keeps the
                // rest of the system usable.
                respectFreeDiskSpace: true,
                // Re-verifying an already-verified object means downloading it
                // again: that local copy is then what Time Machine pins. An
                // object ID denotes exactly one set of bytes, so a receipt can
                // last until the next periodic deep verification instead of
                // forcing a full repository re-read on every backup.
                maxRetries: 5,
                reuseVerificationTTL: TimeInterval(
                    max(1, settings.scheduler.verificationIntervalDays)
                ) * 86_400,
                deferCloudPublish: settings.iCloudEnabled
            ),
            keyRing: try repositoryKeyRing(settings: settings)
        )
        v3QueueCache = queue
        return queue
    }

    /// Finish local bookkeeping for a commit produced by this Mac before a
    /// failed or interrupted SQLite import. The exclusive operation lease keeps
    /// a running backup from reading a changing file index.
    func reconcileV3CommittedIndexes() async {
        guard !shuttingDown else { return }
        if let v3IndexRecovery {
            _ = await v3IndexRecovery.value
            return
        }
        let task = Task { [weak self] in await self?.recoverPendingV3Indexes() ?? false }
        v3IndexRecovery = task
        let retryNeeded = await task.value
        v3IndexRecovery = nil
        guard retryNeeded, !shuttingDown else {
            v3IndexRetryTimer?.cancel()
            v3IndexRetryTimer = nil
            return
        }
        if v3IndexRetryTimer == nil {
            v3IndexRetryTimer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 60_000_000_000) }
                catch { return }
                await self?.retryPendingV3Indexes()
            }
        }
    }

    /// A new backup must choose its parent only after every committed index row
    /// has been recovered. Otherwise a sibling can commit a valid snapshot with
    /// `parentSnapshotID == nil` while recovery is still repairing the previous
    /// one, producing a broken version chain.
    private func awaitV3IndexRecovery() async {
        while let recovery = v3IndexRecovery {
            _ = await recovery.value
            if v3IndexRecovery == recovery {
                v3IndexRecovery = nil
            }
        }
    }

    private func retryPendingV3Indexes() async {
        v3IndexRetryTimer = nil
        await reconcileV3CommittedIndexes()
    }

    private func recoverPendingV3Indexes() async -> Bool {
        do {
            guard !(try await database.pendingCommitIndexRecords(after: "", limit: 1)).isEmpty else { return false }
            // A preceding service instance may already be retrying the same
            // committed index. Wait for that writer before declaring startup
            // recovery complete; this path only blocks when a pending row
            // actually exists.
            let lease = try operationLeases.acquire(.exclusive, timeout: 30)
            defer { lease.release() }
            let store = try await currentV3Store()
            let settings = try await currentSettings()
            let keyRing = try repositoryKeyRing(settings: settings)
            let deviceID = try currentDevice().id.uuidString
            var cursor = ""
            var retryNeeded = false
            while !Task.isCancelled {
                let records = try await database.pendingCommitIndexRecords(after: cursor)
                guard let last = records.last else { return retryNeeded }
                cursor = last.snapshotID
                for record in records {
                    do {
                        try Task.checkCancellation()
                        guard let commit = try await store.confirmedCommitForIndex(
                            projectID: record.projectID, snapshotID: record.snapshotID
                        ) else {
                            retryNeeded = true
                            continue
                        }
                        try await CommittedSnapshotIndexRecovery.rebuild(
                            record: record, confirmedCommit: commit, deviceID: deviceID,
                            keyRing: keyRing, source: store, index: database, excluding: paths.root
                        )
                    } catch is CancellationError {
                        return false
                    } catch {
                        retryNeeded = true
                        await logger.warning("本地快照索引恢复待重试（\(record.snapshotID)）：\(error.localizedDescription)")
                    }
                }
            }
            return false
        } catch {
            await logger.warning("暂无法恢复已提交的快照索引：\(error.localizedDescription)")
            return !Task.isCancelled
        }
    }

    private func v3RestoreCache(settings: AppSettings) -> DiskChunkCache {
        if let v3RestoreCache {
            return v3RestoreCache
        }
        let cache = DiskChunkCache(
            root: paths.downloadedObjects,
            index: database,
            budget: CacheBudget(bytes: settings.effectiveCacheBytes)
        )
        v3RestoreCache = cache
        return cache
    }

    /// The v3 engine as seen by the shared `BackupEngine` surface.
    func currentV3Engine() async throws -> CloudFirstEngineAdapter {
        let settings = try await currentSettings()
        _ = try await ensureV3Runtime(settings: settings)
        // Startup already prepares the v3 store. Re-running prepare on every
        // preview adds several coordinated iCloud directory/metadata calls on
        // the read path and can stall behind an active upload.
        if let v3AdapterCache { return v3AdapterCache }
        let store = try await currentV3Store()
        let queue = try await currentUploadQueue()
        let source = try await currentV3Source()
        let deviceID = try currentDevice().id.uuidString
        // The format marker is written once, before any object references it.
        try await store.prepare(deviceName: Host.current().localizedName ?? "Mac")
        let keyRing = try repositoryKeyRing(settings: settings)
        let adapter = CloudFirstEngineAdapter(
            keyRing: keyRing,
            deviceID: deviceID,
            index: database,
            sink: queue,
            source: source,
            options: BackupRunOptions(
                uploadConcurrency: max(1, settings.performance.backupParallelism)
            ),
            cache: v3RestoreCache(settings: settings),
            git: gitInspector,
            snapshotProjectProvider: { [database] snapshotID in
                if let snapshot = try? await database.snapshot(id: snapshotID) {
                    return snapshot.projectID
                }
                if let record = try? await database.snapshotRecord(snapshotID) {
                    return record.projectID
                }
                return nil
            },
            // Defense in depth: the service validates all destinations before a
            // job exists, and the adapter refuses source overlaps again so a
            // direct adapter caller cannot stage files inside a project.
            sourceRootsProvider: { [database] in
                try (await database.projects()).compactMap(Self.availableSourceRootURL(for:))
            },
            protectedRoots: [paths.root, paths.lifecycleDir],
            prepareStore: { [store, logger] in
                do {
                    try await store.prepare(deviceName: Host.current().localizedName ?? "Mac")
                } catch {
                    await logger.error("初始化 v3 云端结构失败：\(error.localizedDescription)")
                    throw error
                }
            }
        )
        v3AdapterCache = adapter
        return adapter
    }

    /// Starts/stops FSEvents monitors for projects that are currently schedulable.
    /// Safe to call after any project or settings change; unchanged projects keep
    /// their existing stream.
    public func syncProjectActivityMonitors() async {
        let projects = ((try? await database.projects()) ?? []).filter(\.isSchedulable)
        let desired = Set(projects.map(\.id))
        for id in activityMonitors.keys where !desired.contains(id) {
            activityMonitors[id]?.stop()
            activityMonitors[id] = nil
            activityAccesses[id]?.stop()
            activityAccesses[id] = nil
        }
        for project in projects where activityMonitors[project.id] == nil {
            var access: SecurityScopedAccess?
            var root = URL(fileURLWithPath: project.rootPath, isDirectory: true)
            if let bookmark = project.bookmark,
               let resolved = try? SecurityScopedBookmarks.resolve(bookmark) {
                root = resolved.url
                access = SecurityScopedAccess(url: resolved.url)
            }
            let monitor = ProjectChangeMonitor(root: root) { [weak self] in
                Task { await self?.handleFileActivity(project.id) }
            }
            if monitor.start() {
                activityMonitors[project.id] = monitor
                activityAccesses[project.id] = access
            } else {
                access?.stop()
                await logger.warning("无法监听项目变化（将回退到定时扫描）：\(project.name)")
            }
        }
    }

    public func stopProjectActivityMonitors() {
        for monitor in activityMonitors.values { monitor.stop() }
        for access in activityAccesses.values { access.stop() }
        activityMonitors.removeAll()
        activityAccesses.removeAll()
    }

    /// A file event is only a hint: global pause, project lifecycle and the
    /// per-project minimum interval still decide whether a snapshot may run.
    private func handleFileActivity(_ projectID: UUID) async {
        guard let settings = try? await currentSettings(),
              settings.scheduler.allowsScheduling,
              let project = try? await database.project(id: projectID),
              project.isSchedulable,
              let policy = try? await database.policy(projectID: projectID)
        else { return }
        guard !activeProjects.contains(projectID) else { return }
        // The first backup is an explicit/scheduled decision, not a side effect of
        // files being created while a project is added. After that, events may
        // trigger a snapshot only when the minimum interval has elapsed.
        guard let lastBackupAt = project.lastBackupAt else { return }
        let gate = FileActivityGate(
            minimumInterval: TimeInterval(max(0, policy.minimumChangeIntervalMinutes) * 60)
        )
        guard gate.shouldTrigger(lastBackupAt: lastBackupAt) else { return }
        do {
            _ = try await createSnapshot(projectID: projectID, trigger: .fileActivity)
        } catch {
            await logger.warning("变更触发的备份未执行（\(project.name)）：\(error.localizedDescription)")
        }
    }

    /// The engine backing browse/restore/verify calls. Both implementations
    /// satisfy `BackupEngine`; callers never need to know which format is active.
    func activeBackupEngine() async throws -> any BackupEngine {
        let settings = try await currentSettings()
        if settings.engineMode == .cloudFirst {
            return try await currentV3Engine()
        }
        return try await currentEngine()
    }

    /// Picks the format that actually owns a snapshot. In v3 mode historical
    /// Kopia snapshots stay readable; the reverse is also true.
    private func engine(for snapshotID: String) async throws -> any BackupEngine {
        let resolved = try await resolveSnapshot(snapshotID)
        switch resolved.format {
        case .v3:
            guard resolved.discoveryStatus != .corrupted else {
                throw CodeTimeError.manifestCorrupted(
                    "快照 \(snapshotID) 的提交标记存在，但 Manifest 无法通过校验"
                )
            }
            return try await currentV3Engine()
        case .v2, .kopia:
            let local = try await currentEngine()
            if await local.repositoryState() == .ready,
               (try? await local.snapshotIdentifiers())?.contains(snapshotID) == true {
                return local
            }
            return try await legacyEngineForSnapshot(snapshotID)
        case .unknown:
            throw CodeTimeError.unsupported(
                "快照 \(snapshotID) 的格式版本为 \(resolved.formatVersion)，当前版本不支持"
            )
        }
    }

    /// Remote commit markers are the authority for a snapshot's format. A local
    /// SQLite row is only consulted to detect a half-published v3 snapshot (which
    /// must fail instead of silently becoming a Kopia restore).
    func resolveSnapshot(_ snapshotID: String) async throws -> ResolvedSnapshot {
        let localProjectID = try await database.snapshot(id: snapshotID)?.projectID
        let localRecord = (try? await database.snapshotRecord(snapshotID)) ?? nil
        guard let projectID = localProjectID ?? localRecord?.projectID else {
            throw SnapshotFormatError.snapshotNotFound(snapshotID: snapshotID)
        }
        let localSnapshot = try await database.snapshot(id: snapshotID)
        let settings = try await currentSettings()
        // In Kopia mode a legacy snapshot does not need a v3 container at all.
        // Only take this shortcut when this device has no v3 publication row and
        // the remote discovery cache does not know the ID; a real v3 version is
        // still resolved through its commit marker.
        if settings.engineMode != .cloudFirst, localRecord == nil, let localSnapshot {
            let remoteKnown = (try? await database.remoteSnapshots(
                projectID: projectID, limit: 5000
            ))?.contains(where: { $0.snapshotID == snapshotID }) ?? false
            if !remoteKnown {
                return Self.legacyResolution(localSnapshot)
            }
        }

        let source: CloudMultiDeviceStoreV3
        do {
            source = try await currentV3Source()
        } catch CodeTimeError.cloudNotConfigured {
            guard localRecord == nil, let localSnapshot else {
                throw SnapshotFormatError.commitMissing(snapshotID: snapshotID)
            }
            return Self.legacyResolution(localSnapshot)
        }
        let resolver = SnapshotFormatResolver(
            keyRing: try repositoryKeyRing(settings: settings),
            source: source,
            localSnapshotProbe: { [database] id in
                try? await database.snapshotRecord(id)
            },
            legacyProbe: { [database] id, projectID in
                guard let snapshot = try? await database.snapshot(id: id),
                      snapshot.projectID == projectID else { return nil }
                // A local v3 publication row is handled before this probe; reaching
                // here means the version is genuinely legacy.
                if (try? await database.snapshotRecord(id)) != nil { return nil }
                return Self.legacyResolution(snapshot)
            }
        )
        return try await resolver.resolve(snapshotID: snapshotID, projectID: projectID)
    }

    private static func legacyResolution(_ snapshot: Snapshot) -> ResolvedSnapshot {
        let format: SnapshotFormat = snapshot.cloudGenerationID == nil ? .kopia : .v2
        return ResolvedSnapshot(
            snapshotID: snapshot.id,
            projectID: snapshot.projectID,
            deviceID: "",
            formatVersion: format == .v2 ? 2 : 1,
            rootNodeID: nil,
            createdAt: snapshot.createdAt,
            format: format,
            discoveryStatus: .discovered
        )
    }

    /// Old versions remain restorable after the local repository is gone: download
    /// the v2 generation that contains the snapshot into a temporary repository,
    /// keep it for the session's read operations, and delete it when idle.
    private func legacyEngineForSnapshot(_ snapshotID: String) async throws -> KopiaBackupEngine {
        try await legacyEngine(for: [snapshotID])
    }

    /// Resolves every requested legacy snapshot against the same read-only
    /// repository. A cache entry is reusable only when its actual Kopia
    /// inventory contains all requested IDs; a generation published before a
    /// later snapshot must never be reused for that later snapshot.
    private func legacyEngine(for snapshotIDs: [String]) async throws -> KopiaBackupEngine {
        let required = Set(snapshotIDs)
        guard !required.isEmpty else {
            throw CodeTimeError.restoreSourceUnavailable("未指定要读取的旧版快照")
        }
        if let cached = legacyRecoveryEngine,
           let root = legacyRecoveryRoot,
           FileManager.default.fileExists(atPath: root.path),
           required.isSubset(of: legacyRecoverySnapshotIDs) {
            legacyRecoveryLastUsedAt = Date()
            await reconcileLegacySnapshotCloudStates(
                snapshotIDs: required,
                confirmedGenerationID: legacyRecoveryConfirmedGenerationID
            )
            return cached
        }
        if legacyRecoveryEngine != nil || legacyRecoveryRoot != nil {
            await logger.info(
                "旧版临时仓库不包含所选快照，切换只读仓库：\(snapshotIDs.joined(separator: ", "))"
            )
            await releaseLegacyRecoveryRepository()
        }
        let started = Date()
        await logger.info("正在准备旧版只读仓库：\(snapshotIDs.joined(separator: ", "))")
        guard let coordinator = try await makeLegacyCoordinator() else {
            throw CodeTimeError.restoreSourceUnavailable("旧版本需要已配置的 Cloud Format v2 备份")
        }
        var localSnapshots: [Snapshot] = []
        for snapshotID in snapshotIDs {
            if let snapshot = try? await database.snapshot(id: snapshotID) {
                localSnapshots.append(snapshot)
            }
        }
        let preferredGenerationID = localSnapshots
            .max(by: { $0.createdAt < $1.createdAt })?
            .cloudGenerationID
        let prepared = try await coordinator.legacyEngineForRead(
            snapshotIDs: snapshotIDs,
            preferredGenerationID: preferredGenerationID
        )
        guard required.isSubset(of: prepared.snapshotIDs) else {
            if let temp = prepared.temporaryRoot {
                try? FileManager.default.removeItem(at: temp)
            }
            throw CodeTimeError.restoreSourceUnavailable(
                "这个旧版快照不在可用的 v2 备份中，可能已被保留策略清理"
            )
        }
        if let temp = prepared.temporaryRoot {
            legacyRecoveryRoot = temp
            legacyRecoveryEngine = prepared.engine
            legacyRecoverySnapshotIDs = prepared.snapshotIDs
            legacyRecoveryConfirmedGenerationID = prepared.confirmedGenerationID
            legacyRecoveryLastUsedAt = Date()
            await logger.info("旧版只读仓库已准备：\(temp.path)")
            await logger.info(
                "旧版只读仓库已就绪（\(Int(Date().timeIntervalSince(started) * 1000))ms）"
            )
        }
        await reconcileLegacySnapshotCloudStates(
            snapshotIDs: required,
            confirmedGenerationID: prepared.confirmedGenerationID
        )
        return prepared.engine
    }

    /// A legacy snapshot that failed its original publish can still be included
    /// in a later cumulative v2 generation that succeeded. Once a read-only
    /// repository from a provider-confirmed generation actually contains the
    /// snapshot, reconcile its stale local cloud state.
    private func reconcileLegacySnapshotCloudStates(
        snapshotIDs: Set<String>,
        confirmedGenerationID: UUID?
    ) async {
        guard let confirmedGenerationID else { return }
        var changedProjects: Set<UUID> = []
        for snapshotID in snapshotIDs {
            guard let snapshot = try? await database.snapshot(id: snapshotID),
                  snapshot.cloudState != .synced,
                  snapshot.cloudState != .uploading else { continue }
            do {
                _ = try await database.updateSnapshotCloud(
                    id: snapshotID,
                    cloudState: .synced,
                    cloudGenerationID: confirmedGenerationID
                )
                changedProjects.insert(snapshot.projectID)
                await logger.info("旧版快照已在云端确认：\(snapshotID)")
            } catch {
                await logger.warning("更新旧版快照云端状态失败：\(error.localizedDescription)")
            }
        }
        guard !changedProjects.isEmpty else { return }
        for projectID in changedProjects {
            await recomputeProjectStatus(projectID: projectID)
        }
        notifyChange()
    }

    /// Frees a downloaded legacy repository once no read has used it for a while.
    /// Staged un-uploaded data is elsewhere (`spool`), so this never touches it.
    public func releaseLegacyRecoveryRepositoryIfIdle(maxIdle: TimeInterval = 1800) async {
        guard let last = legacyRecoveryLastUsedAt,
              Date().timeIntervalSince(last) >= maxIdle else { return }
        await releaseLegacyRecoveryRepository()
    }

    public func releaseLegacyRecoveryRepository() async {
        let root = legacyRecoveryRoot
        clearLegacyRecoveryState()
        guard let root else { return }
        do {
            try FileManager.default.removeItem(at: root)
            await logger.info("已清理旧版临时恢复仓库")
        } catch {
            await logger.warning("清理旧版临时恢复仓库失败：\(error.localizedDescription)")
        }
    }

    private func clearLegacyRecoveryState() {
        legacyRecoveryRoot = nil
        legacyRecoveryEngine = nil
        legacyRecoveryLastUsedAt = nil
        legacyRecoverySnapshotIDs = []
        legacyRecoveryConfirmedGenerationID = nil
    }

    /// Reconciles spool bytes with the upload journal after a crash. It never
    /// deletes an unidentifiable file; those are quarantined and reported.
    @discardableResult
    public func reconcileV3Uploads() async -> UploadReconcileReport? {
        do {
            let settings = try await currentSettings()
            guard settings.engineMode == .cloudFirst else { return nil }
            let encoder = ObjectEncoder(keyRing: try repositoryKeyRing(settings: settings))
            let reconciler = UploadJournalReconciler(
                spoolRoot: paths.spoolPending,
                index: database,
                cloud: try await currentV3Store(),
                validate: { payload, id, isPack in
                    if isPack {
                        guard let entries = try? ObjectPackValidator.validate(
                            payload: payload,
                            packID: id
                        ) else { return false }
                        return entries.allSatisfy { entry in
                            let (end, overflow) = entry.offset.addingReportingOverflow(entry.length)
                            guard !overflow, end <= payload.count else { return false }
                            let encoded = payload.subdata(in: entry.offset..<end)
                            return (try? encoder.decode(encoded, objectID: entry.objectID)) != nil
                        }
                    }
                    return (try? encoder.decode(payload, objectID: id)) != nil
                }
            )
            let report = await reconciler.reconcile()
            if !report.errors.isEmpty || !report.quarantined.isEmpty || report.failedTasks > 0 {
                await logger.warning(
                    "待上传日志核对：采纳 \(report.adoptedFiles)，已确认清理 \(report.removedConfirmedTasks)，"
                    + "缺文件 \(report.missingFiles)，隔离 \(report.quarantined.count)，失败 \(report.failedTasks)"
                )
            }
            return report
        } catch {
            await logger.warning("待上传日志核对失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// Retries the durable upload queue. Called at launch once the v3 engine is
    /// active and after a network failure; never deletes staged data.
    @discardableResult
    public func resumeV3Uploads() async -> UploadDrainReport? {
        let settings: AppSettings
        do {
            settings = try await currentSettings()
            guard settings.engineMode == .cloudFirst else { return nil }
            let queue = try await currentUploadQueue()
            let report = await queue.resumePending()
            if report.failed > 0 || report.skippedRetryExhausted > 0 {
                await logger.warning(
                    "待上传队列未清空：上传 \(report.uploaded)，已存在 \(report.alreadyPresent)，"
                    + "失败 \(report.failed)，重试耗尽 \(report.skippedRetryExhausted)；数据仍在待上传目录"
                )
            } else if report.deferred > 0 {
                await logger.info(
                    "iCloud 后台队列等待 Provider：\(report.submitted) 个已提交，"
                    + "\(report.deferred) 个待确认；加密副本仍保留在 spool"
                )
            }
            await scheduleV3CloudPublish()
            return report
        } catch {
            await logger.warning("无法恢复待上传队列：\(error.localizedDescription)")
            return nil
        }
    }

    /// Starts the independent local→cloud publisher once. The returned Boolean
    /// says whether a new task was scheduled; callers never need to wait for the
    /// Provider to answer before the UI becomes usable.
    @discardableResult
    public func scheduleV3CloudPublish() async -> Bool {
        if v3PublishTask != nil {
            // A backup may finish in the small window where the current pass has
            // observed no work but has not cleared its task handle yet.
            v3PublishRescheduleRequested = true
            return false
        }
        let settings: AppSettings
        do {
            settings = try await currentSettings()
        } catch {
            await logger.warning("无法启动 iCloud 后台发布：\(error.localizedDescription)")
            return false
        }
        guard settings.engineMode == .cloudFirst, !shuttingDown else { return false }
        let taskID = UUID()
        v3PublishTaskID = taskID
        v3PublishTask = Task { [weak self] in
            guard let self else { return nil }
            let result = await self.runV3CloudPublisherLoop()
            await self.finishV3CloudPublishTask(id: taskID)
            return result
        }
        return true
    }

    /// Restarts the background loop without waiting for Provider confirmation.
    /// Cancellation is cooperative; the durable spool and publish intent make a
    /// restarted pass resume at the same snapshot.
    private func restartV3CloudPublish() async {
        v3PublishTask?.cancel()
        v3PublishTask = nil
        v3PublishTaskID = nil
        v3PublishRescheduleRequested = false
        _ = await scheduleV3CloudPublish()
    }

    private func finishV3CloudPublishTask(id: UUID) async {
        guard v3PublishTaskID == id else { return }
        v3PublishTask = nil
        v3PublishTaskID = nil
        guard v3PublishRescheduleRequested, !shuttingDown else { return }
        v3PublishRescheduleRequested = false
        _ = await scheduleV3CloudPublish()
    }

    private func runV3CloudPublisherLoop() async -> CloudSnapshotPublishReport? {
        var lastReport: CloudSnapshotPublishReport?
        while !shuttingDown && !Task.isCancelled {
            do {
                let store = try await currentV3Store()
                let queue = try await currentUploadQueue()
                let publisher = CloudSnapshotPublisher(
                    queue: queue,
                    sink: store,
                    source: store,
                    index: database,
                    onPublished: { [weak self] intent in
                        await self?.markV3CloudPublished(intent)
                    }
                )
                let report = await publisher.publishPending(
                    isCancelled: { Task.isCancelled }
                )
                lastReport = report
                notifyChange()
                for snapshotID in report.publishedSnapshots {
                    await logger.info("iCloud 已发布快照 \(snapshotID)")
                }
                if let reason = report.deferredReason {
                    await logger.info("iCloud 后台发布等待中：\(reason)")
                }
                for error in report.errors {
                    await logger.warning("iCloud 后台发布：\(error)")
                }
                guard report.hasPendingWork else { return report }
            } catch {
                await logger.warning("iCloud 后台发布暂不可用：\(error.localizedDescription)")
            }

            do {
                try await Task.sleep(nanoseconds: 15_000_000_000)
            } catch {
                return lastReport
            }
        }
        return lastReport
    }

    /// Internal so tests can drive out-of-order publisher completion directly.
    func markV3CloudPublished(_ intent: CloudPublishIntentV3) async {
        if var snapshot = try? await database.snapshot(id: intent.snapshotID) {
            snapshot.cloudState = .synced
            snapshot.finishedAt = intent.commit.committedAt
            try? await database.upsertSnapshot(snapshot)
        }
        _ = try? await database.recordLatestSnapshotIfNewer(
            projectID: intent.projectID,
            snapshotID: intent.snapshotID,
            createdAt: intent.createdAt
        )
        await recomputeProjectStatus(projectID: intent.projectID)
        notifyChange()
    }

    /// Clears only the rebuildable download cache. The spool (un-uploaded data)
    /// lives in a different directory and is never touched here.
    @discardableResult
    public func clearDownloadCache() async -> EvictionReport? {
        do {
            let settings = try await currentSettings()
            guard settings.engineMode == .cloudFirst else { return nil }
            let cache = v3RestoreCache(settings: settings)
            let report = try await cache.removeAllUnpinned()
            await logger.info("已清理下载缓存 \(CodeTimeFormat.bytes(report.freedBytes))")
            return report
        } catch {
            await logger.warning("清理下载缓存失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// Applies a cache preset and immediately enforces the new budget.
    @discardableResult
    public func applyCachePreset(
        _ preset: AppSettings.CachePreset,
        customBytes: Int64? = nil
    ) async throws -> AppSettings {
        var settings = try await currentSettings()
        settings.cachePreset = preset
        settings.cacheBudgetBytes = customBytes
        let saved = try await saveSettings(settings)
        if settings.engineMode == .cloudFirst {
            let cache = v3RestoreCache(settings: saved)
            await cache.setBudget(CacheBudget(bytes: saved.effectiveCacheBytes))
            let report = try await cache.enforceBudget()
            if let reason = report.skippedReason { await logger.warning(reason) }
        }
        return saved
    }

    /// Capacity warning before a migration. It deliberately over-estimates: the
    /// newest snapshot's total size per project, while content-defined dedup will
    /// usually upload less. The old v2 history is retained, so cloud usage can
    /// grow by roughly this amount until old versions expire.
    public func migrationCapacityEstimate() async -> MigrationCapacityEstimate? {
        guard FileManager.default.fileExists(atPath: paths.repositories.path),
              (try? FileManager.default.contentsOfDirectory(atPath: paths.repositories.path))?.isEmpty == false
        else {
            return nil
        }
        let projects = ((try? await database.projects()) ?? []).filter {
            $0.lifecycle == .active && $0.enabled
        }
        var estimate: Int64 = 0
        for project in projects {
            if let newest = try? await database.snapshots(projectID: project.id, limit: 1).first {
                estimate += newest.totalSize
            }
        }
        let legacyLocal = await repositoryUsage() ?? 0
        var legacyCloud: Int64 = 0
        if let settings = try? await currentSettings(),
           let store = try? await makeCloudStoreIfConfigured(settings: settings),
           let repository {
            // Real occupied bytes, not the sum of every generation's byteSize.
            //
            // Each generation records the FULL size of its snapshot, and content
            // is deduplicated across generations in the shared object pool. Adding
            // those numbers up counted the same bytes once per version: 159
            // versions of a ~10 GB repository read as ~1.9 TB, and the number kept
            // climbing with every backup even though nothing new was stored.
            // `storageSummary` walks the object pool instead, so it reports what
            // iCloud actually holds.
            legacyCloud = ((try? await store.storageSummary(repositoryId: repository.id))?.byteSize) ?? 0
        }
        let detail = "预计新基线需上传约 \(CodeTimeFormat.bytes(estimate))（内容去重后通常更少）；"
            + "旧 v2 历史继续保留，云端占用可能暂时增加到约 "
            + CodeTimeFormat.bytes(estimate + legacyCloud) + "。"
        return MigrationCapacityEstimate(
            projectCount: projects.count,
            estimatedUploadBytes: estimate,
            legacyLocalBytes: legacyLocal,
            legacyCloudBytes: legacyCloud,
            detail: detail
        )
    }

    /// Local spool/cache numbers for the dashboard. Cache and spool are reported
    /// separately because only one of them is safe to clear.
    public func v3StorageStatus() async -> V3StorageStatus? {
        do {
            let settings = try await currentSettings()
            guard settings.engineMode == .cloudFirst else { return nil }
            let queue = try await currentUploadQueue()
            let spool = await queue.status()
            let cacheBytes = (try? await database.cacheBytes()) ?? 0
            let chunkBytes = (try? await database.chunkBytes()) ?? 0
            let content = (try? await database.latestCommittedSnapshotTotals()) ?? (files: 0, bytes: 0)
            let pendingPublishCount = (try? await database.pendingCloudPublishCount()) ?? 0
            var localCloud = LocalCopyUsage.Snapshot()
            let cachedRoot = v3StoreCache == nil ? nil : v3StoreRootCache
            let root: URL?
            if let cachedRoot {
                root = cachedRoot
            } else {
                root = try? await v3StorageRoot(settings: settings)
            }
            if let root {
                // Keep the local metadata walk off the publish path and reuse
                // the last measured footprint while a publish is in progress.
                let isPublishing = spool.pendingTasks > 0 || pendingPublishCount > 0
                let ttl: TimeInterval = isPublishing ? .infinity : 120
                if let cached = localCopyUsageCache,
                   cached.root == root,
                   Date().timeIntervalSince(cached.at) < ttl {
                    localCloud = cached.snapshot
                } else if isPublishing {
                    // No cached figure yet: report nothing rather than walk.
                    localCloud = LocalCopyUsage.Snapshot()
                } else {
                    let snapshot = await Task.detached(priority: .utility) {
                        LocalCopyUsage.snapshot(of: root)
                    }.value
                    localCopyUsageCache = (root, Date(), snapshot)
                    localCloud = snapshot
                }
            }
            return V3StorageStatus(
                pendingTasks: spool.pendingTasks,
                pendingBytes: spool.pendingBytes,
                pendingSnapshotPublishes: pendingPublishCount,
                spoolFileBytes: spool.spoolFileBytes,
                spoolSoftLimitBytes: spool.softLimitBytes,
                oldestPendingAt: spool.oldestPendingAt,
                cacheBytes: cacheBytes,
                metadataBytes: (try? FileManager.default.attributesOfItem(
                    atPath: paths.database.path
                )[.size] as? NSNumber)?.int64Value ?? 0,
                indexedChunkBytes: chunkBytes,
                cacheBudgetBytes: settings.effectiveCacheBytes,
                isSpoolOversized: spool.oversized,
                localCloudBytes: localCloud.materializedBytes,
                localCloudFiles: localCloud.materializedFiles,
                backupContentBytes: content.bytes,
                backupContentFiles: content.files
            )
        } catch {
            await logger.warning("读取本地空间统计失败：\(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Legacy migration (§14)

    /// Where the v2→v3 migration stands. Never performs an upload or a delete.
    public func backupMigrationStatus() async -> MigrationStatus {
        do {
            if pendingLegacyCleanupArchive() != nil {
                return MigrationStatus(phase: .legacyLocalCleanupPending, detail: "旧仓库归档待清理")
            }
            guard let coordinator = try await makeMigrationCoordinator() else {
                return MigrationStatus(phase: .complete, detail: "没有旧版本地仓库需要迁移")
            }
            return await coordinator.status()
        } catch {
            return MigrationStatus(
                phase: .blocked,
                detail: "无法检查旧备份：\(error.localizedDescription)",
                requiresUserAction: true
            )
        }
    }

    /// Runs or resumes the migration. Releasing the old local repository is part of
    /// the migration, not a second decision: backups belong in the cloud and this
    /// Mac keeps only the index and a bounded cache. On success the active engine
    /// switches to v3; on any blocked phase the legacy engine and its data stay
    /// exactly as they were.
    @discardableResult
    public func runBackupMigration(releaseLegacyLocalSpace: Bool = true) async -> MigrationStatus {
        await logger.info("开始 v2→v3 迁移（释放旧本地仓库=\(releaseLegacyLocalSpace)）")
        let runtimeLease: OperationLease
        do {
            // Async wait: a backup holding the shared side can run for a long
            // time on iCloud, and blocking a cooperative thread here starved the
            // very calls that backup needed. See OperationLeaseManager.acquireAsync.
            runtimeLease = try await operationLeases.acquireAsync(.exclusive, timeout: 30)
        } catch {
            if Task.isCancelled {
                return MigrationStatus(phase: .legacyDetected, detail: "已取消", resumeAfterPhase: .legacyDetected)
            }
            let detail = "备份/恢复任务正在运行，迁移稍后重试（等待 30 秒未获得运行时锁）"
            await logger.error("迁移被阻断：\(detail) — \(error.localizedDescription)")
            return MigrationStatus(phase: .blocked, detail: detail, requiresUserAction: true)
        }
        defer { runtimeLease.release() }
        let settings: AppSettings
        do {
            settings = try await currentSettings()
        } catch {
            await logger.error("迁移被阻断：无法读取设置 — \(error.localizedDescription)")
            return MigrationStatus(phase: .blocked, detail: "无法读取设置：\(error)", requiresUserAction: true)
        }
        let consent = MigrationConsent(
            releaseLegacyLocalSpace: releaseLegacyLocalSpace || settings.legacyLocalCleanupApproved
        )
        do {
            if let archive = pendingLegacyCleanupArchive() {
                return try await resumeLegacyArchiveCleanup(archive, settings: settings, consent: consent)
            }
            guard let coordinator = try await makeMigrationCoordinator() else {
                try await activateCloudFirstAfterMigration(cleanupApproved: consent.releaseLegacyLocalSpace)
                return MigrationStatus(phase: .complete, detail: "没有旧备份需要迁移")
            }
            let status = await coordinator.run(consent: consent, isCancelled: { Task.isCancelled }) {
                try await self.activateCloudFirstAfterMigration(cleanupApproved: consent.releaseLegacyLocalSpace)
            }
            if status.phase == .blocked {
                await logger.error("v2→v3 迁移被阻断：\(status.detail)")
            }
            return status
        } catch is CancellationError {
            return MigrationStatus(phase: .legacyDetected, detail: "已取消", resumeAfterPhase: .legacyDetected)
        } catch {
            await logger.error("迁移被阻断：\(error.localizedDescription)")
            return MigrationStatus(phase: .blocked, detail: "无法完成迁移：\(error.localizedDescription)", requiresUserAction: true)
        }
    }

    private func activateCloudFirstAfterMigration(cleanupApproved: Bool) async throws {
        var settings = try await currentSettings()
        guard settings.engineMode != .cloudFirst || settings.legacyLocalCleanupApproved != cleanupApproved else { return }
        settings.engineMode = .cloudFirst
        settings.legacyLocalCleanupApproved = cleanupApproved
        _ = try await saveSettings(settings)
    }

    private func pendingLegacyCleanupArchive() -> URL? {
        guard let repository else { return nil }
        let source = paths.repositories.appendingPathComponent(repository.id.uuidString)
        let archive = LegacyKopiaCoordinator.cleanupArchive(in: paths.legacyKopia, repositoryID: repository.id)
        guard !FileManager.default.fileExists(atPath: source.path),
              FileManager.default.fileExists(atPath: archive.path) else { return nil }
        return archive
    }

    private func resumeLegacyArchiveCleanup(
        _ archive: URL, settings: AppSettings, consent: MigrationConsent
    ) async throws -> MigrationStatus {
        guard consent.releaseLegacyLocalSpace else {
            return MigrationStatus(phase: .legacyLocalCleanupPending, detail: "已保留旧仓库归档")
        }
        do {
            guard settings.engineMode == .cloudFirst, settings.legacyLocalCleanupApproved, let repository,
                  let proof = try await database.codable(
                      LegacyCleanupProof.self, forKey: LegacyCleanupProof.key(repositoryID: repository.id)
                  ),
                  try proof.matches(archive) else {
                throw CodeTimeError.restoreVerificationFailed("缺少与旧仓库归档匹配的清理凭据")
            }
            guard let store = try await makeCloudStoreIfConfigured(settings: settings) else {
                throw CodeTimeError.cloudNotConfigured
            }
            let verification = try await store.verifyGeneration(
                proof.generationID, requireUploaded: true, expectedManifestHash: proof.manifestHash
            )
            guard verification.outcome == .passed, try proof.matches(archive) else {
                throw CodeTimeError.restoreVerificationFailed("旧仓库归档或云端副本校验未通过：\(verification.details)")
            }
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: archive)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return MigrationStatus(
                phase: .legacyLocalCleanupPending,
                detail: "旧仓库归档已保留，清理待重试：\(error.localizedDescription)"
            )
        }
        try await database.appendMigrationEvent(MigrationJournalEntryV3(phase: MigrationPhase.complete.rawValue))
        return MigrationStatus(phase: .complete, detail: "迁移完成")
    }

    private func makeLegacyCoordinator() async throws -> LegacyKopiaCoordinator? {
        guard let repository, let device else {
            throw CodeTimeError.repositoryUnavailable("服务尚未初始化")
        }
        let settings = try await currentSettings()
        guard let store = try await makeCloudStoreIfConfigured(settings: settings) else {
            return nil
        }
        let engine = try await currentEngine()
        return LegacyKopiaCoordinator(
            engine: engine,
            store: store,
            repositoryID: repository.id,
            deviceID: device.id,
            legacyRoot: paths.legacyKopia,
            snapshotIDs: { [database] in
                var ids: [String] = []
                var cursor: String?
                while true {
                    try Task.checkCancellation()
                    let page = try await database.legacySnapshotIDs(after: cursor)
                    guard let last = page.last else { return ids }
                    ids.append(contentsOf: page)
                    cursor = last
                }
            },
            activeProjects: { [database] in
                try await database.projects().filter { $0.lifecycle == .active && $0.enabled }
            },
            allProjects: { [database] in
                try await database.projects()
            },
            makeNativeBaseline: { [self] project in
                try await self.withProject(project) { resolved in
                    let policy = try await self.database.policy(projectID: project.id)
                        ?? BackupPolicy(projectID: project.id)
                    let snapshot = try await self.currentV3Engine().createSnapshot(
                        project: resolved,
                        policy: policy,
                        trigger: .scheduled
                    )
                    try await self.database.upsertSnapshot(snapshot)
                    return snapshot.id
                }
            },
            verifyNativeSnapshot: { [self] snapshotID in
                try await self.verifyMigrationBaseline(snapshotID)
            },
            makeEngineAtRoot: { [self] root in
                try await self.makeKopiaEngine(
                    repositoriesRoot: root,
                    cacheURL: root.appendingPathComponent("cache", isDirectory: true),
                    logsURL: root.appendingPathComponent("logs", isDirectory: true)
                )
            },
            recordCleanupProof: { [database] generation, directory in
                let proof = try LegacyCleanupProof(generation: generation, directory: directory)
                try await database.setCodable(proof, forKey: LegacyCleanupProof.key(repositoryID: repository.id))
            },
            // The baseline registry is journal-backed: each project's baseline ID
            // survives a crash and is reused instead of creating another version.
            baselines: MigrationBaselineRegistry(journal: database)
        )
    }

    private func verifyMigrationBaseline(_ snapshotID: String) async throws -> Bool {
        if try await database.hasPendingCloudPublish(snapshotID: snapshotID) {
            // A migration runs while the regular publisher is still gated by
            // the Kopia engine mode. Drive the durable v3 intent here instead.
            let store = try await currentV3Store()
            let publisher = CloudSnapshotPublisher(
                queue: try await currentUploadQueue(), sink: store, source: store, index: database,
                onPublished: { [weak self] intent in await self?.markV3CloudPublished(intent) }
            )
            while try await database.hasPendingCloudPublish(snapshotID: snapshotID) {
                try Task.checkCancellation()
                let report = await publisher.publishPending(isCancelled: { Task.isCancelled })
                try Task.checkCancellation()
                if let error = report.errors.first {
                    throw CodeTimeError.cloudPublishIncomplete(error)
                }
                if try await database.hasPendingCloudPublish(snapshotID: snapshotID) {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                }
            }
        }
        do {
            let result = try await currentV3Engine().verify(snapshotID: snapshotID)
            return result.outcome == .passed
        } catch CloudRestoreError.commitMissing {
            return false
        }
    }

    private func makeMigrationCoordinator() async throws -> BackupMigrationCoordinator? {
        // No local Kopia repository means there is nothing to migrate; old cloud
        // versions stay readable in Cloud Format v2 forever.
        guard let repository else {
            throw CodeTimeError.repositoryUnavailable("服务尚未初始化")
        }
        let root = paths.repositories.appendingPathComponent(repository.id.uuidString, isDirectory: true)
        do {
            guard try !FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else { return nil }
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) {
            return nil
        }
        guard let probe = try await makeLegacyCoordinator() else {
            throw CodeTimeError.cloudNotConfigured
        }
        return BackupMigrationCoordinator(probe: probe, journal: database)
    }

    // MARK: - Settings

    /// SQLite is the single source of truth. The UI and the background agent each
    /// cache their own copy, so every read goes back to the database instead of
    /// serving a value that another process has already replaced.
    public func currentSettings() async throws -> AppSettings {
        if let stored = try await database.codable(AppSettings.self, forKey: Keys.settings) {
            cachedSettings = stored
            return stored
        }
        let created = try await database.saveSettingsCAS(AppSettings.default, expectedRevision: nil)
        cachedSettings = created
        return created
    }

    public func settingsSnapshot() async throws -> AppSettings {
        try await currentSettings()
    }

    /// Compare-and-set: a stale editor receives `.conflict` instead of silently
    /// overwriting settings changed by another window or the agent.
    @discardableResult
    public func saveSettings(_ settings: AppSettings) async throws -> AppSettings {
        let previous = cachedSettings
        let saved = try await database.saveSettingsCAS(
            settings.synchronizingScheduler(),
            expectedRevision: settings.configRevision
        )
        cachedSettings = saved
        if previous?.performance != saved.performance {
            rebuildEngine()
        }
        notifyChange()
        return saved
    }

    /// Used by the agent when it must merge a cross-process change without losing it.
    @discardableResult
    public func mutateSettings(_ mutate: (inout AppSettings) -> Void) async throws -> AppSettings {
        var current = try await currentSettings()
        mutate(&current)
        return try await saveSettings(current)
    }

    /// Stores the local mirror as a security-scoped bookmark. In the sandbox a
    /// path string alone grants nothing after relaunch, so an unresolvable
    /// bookmark is surfaced instead of silently producing empty cloud reads.
    @discardableResult
    public func setLocalMirror(_ url: URL?) async throws -> AppSettings {
        var settings = try await currentSettings()
        if let url {
            let bookmark = try SecurityScopedBookmarks.makeBookmark(for: url)
            settings.localMirrorPath = url.path
            settings.localMirrorBookmark = bookmark
            settings.localMirrorAccessState = .granted
            settings.iCloudEnabled = false
        } else {
            mirrorAccess?.stop()
            mirrorAccess = nil
            settings.localMirrorPath = nil
            settings.localMirrorBookmark = nil
            settings.localMirrorAccessState = .notRequired
        }
        return try await saveSettings(settings)
    }

    private func markMirrorAccess(_ state: SecurityAccessState) async {
        do {
            var settings = try await currentSettings()
            guard settings.localMirrorAccessState != state else { return }
            settings.localMirrorAccessState = state
            _ = try await saveSettings(settings)
        } catch {
            await logger.warning("无法记录本地镜像授权状态：\(error.localizedDescription)")
        }
    }

    public func repositoryState() async -> RepositoryState {
        do {
            let engine = try await currentEngine()
            var state = await engine.repositoryState()
            if state == .uninitialized, repositoryWasRegistered {
                // The database says this repository existed, but its directory is
                // gone. Report missing rather than "never initialized".
                state = .missing
            }
            repositoryStateCache = state
            return state
        } catch {
            // The signature is non-throwing for the UI; surfacing the staleness in
            // the log is preferable to pretending the cached value is fresh.
            await logger.warning(
                "无法确定仓库状态，沿用上次结果（\(repositoryStateCache.displayName)）：\(error.localizedDescription)"
            )
            return repositoryStateCache
        }
    }

    public func completeOnboarding() async throws {
        var settings = try await currentSettings()
        settings.hasCompletedOnboarding = true
        keychain.markRecoveryKeyAcknowledged()
        // A brand-new install with a working cloud target has no legacy history
        // to preserve: start it on the cloud-first engine instead of creating a
        // full local repository. Existing installs (any snapshot) keep their
        // engine until the migration coordinator verifies a v3 baseline.
        if settings.engineMode == .kopia, try await database.snapshotCount() == 0 {
            let cloudReady: Bool
            if settings.iCloudEnabled {
                cloudReady = await CloudSetupService.detect().isReady
            } else {
                cloudReady = settings.localMirrorPath.map { !$0.isEmpty } ?? false
            }
            if cloudReady {
                settings.engineMode = .cloudFirst
                await logger.info("首次设置完成：新备份使用云端优先 v3 引擎")
            }
        }
        try await saveSettings(settings)
        rebuildEngine()
    }

    public func takeRecoveryKeyText() throws -> String {
        try keychain.recoveryKeyText()
    }

    // MARK: - Projects

    public func projects() async throws -> [Project] {
        try await database.projects()
    }

    public func project(id: UUID) async throws -> Project? {
        try await database.project(id: id)
    }

    public func policy(projectID: UUID) async throws -> BackupPolicy? {
        try await database.policy(projectID: projectID)
    }

    @discardableResult
    public func addProject(url: URL, name: String? = nil, groupName: String? = nil) async throws -> Project {
        let existing = try await database.projects()
        let settings = try await currentSettings()
        let validation = ProjectPathValidator.validate(
            url: url,
            existingProjects: existing,
            appRoot: paths.root,
            mirrorPath: settings.localMirrorPath,
            iCloudMirrorPath: await iCloudMirrorPath(settings: settings)
        )
        guard validation.isAcceptable else {
            let first = validation.issues[0]
            if first.reason.contains("重叠") || first.reason.contains("内部") {
                throw CodeTimeError.pathOverlap(path: first.path, conflictsWith: first.reason)
            }
            throw CodeTimeError.unsupported("\(first.reason)：\(first.suggestion)")
        }
        let resolved = validation.resolvedURL

        // A path string is display-only under the sandbox; the bookmark is the
        // authorization. Failing to create one means the project cannot be backed up
        // after the next launch, so surface it now instead of storing a dead path.
        let bookmark = try SecurityScopedBookmarks.makeBookmark(for: resolved)
        let project = Project(
            name: name ?? resolved.lastPathComponent,
            rootPath: resolved.path,
            bookmark: bookmark,
            enabled: true,
            groupName: groupName,
            accessState: .granted
        )
        try await database.upsertProject(project)

        let presets = ExclusionPresets.defaultRules()
        let policy = BackupPolicy(
            projectID: project.id,
            intervalMinutes: settings.globalIntervalMinutes,
            excludeRules: presets,
            performance: settings.performance
        )
        try await database.upsertPolicy(policy)
        try await recordActivity(ActivityEvent(
            kind: .system,
            level: .success,
            projectID: project.id,
            message: "已添加项目 \(project.name)"
        ))
        await syncProjectActivityMonitors()
        return project
    }

    /// Registers a project discovered during cloud recovery. The source path may not
    /// exist on this Mac; snapshots remain browsable and restorable from the repository.
    @discardableResult
    public func addRecoveredProject(sourcePath: String) async throws -> Project {
        let existing = try await database.projects()
        if let match = existing.first(where: { $0.rootPath == sourcePath }) {
            return match
        }
        let url = URL(fileURLWithPath: sourcePath)
        let exists = FileManager.default.fileExists(atPath: sourcePath)
        if exists {
            return try await addProject(url: url, name: url.lastPathComponent)
        }
        let settings = try await currentSettings()
        let project = Project(
            name: url.lastPathComponent + "（已恢复）",
            rootPath: sourcePath,
            bookmark: nil,
            enabled: false,
            lastError: "本机不存在此路径，仅可浏览历史并恢复到新位置",
            status: .warning
        )
        try await database.upsertProject(project)
        try await database.upsertPolicy(BackupPolicy(
            projectID: project.id,
            intervalMinutes: settings.globalIntervalMinutes,
            excludeRules: ExclusionPresets.defaultRules(),
            performance: settings.performance
        ))
        try await recordActivity(ActivityEvent(
            kind: .restore,
            level: .warning,
            projectID: project.id,
            message: "已登记历史项目 \(sourcePath)，但本机路径不存在",
            details: "可以浏览快照，或恢复整个项目到新目录"
        ))
        return project
    }

    /// Configuration-only edit. Runtime fields (status, last backup, error) are
    /// re-read inside the store, so a stale editor cannot roll them back, and
    /// `configRevision` rejects a second editor that started from older data.
    public func updateProject(_ project: Project) async throws {
        let current = try await database.project(id: project.id)
        if let current, current.rootPath != project.rootPath {
            let existing = try await database.projects().filter { $0.id != project.id }
            let settings = try await currentSettings()
            let validation = ProjectPathValidator.validate(
                url: URL(fileURLWithPath: project.rootPath),
                existingProjects: existing,
                appRoot: paths.root,
                mirrorPath: settings.localMirrorPath,
                iCloudMirrorPath: await iCloudMirrorPath(settings: settings)
            )
            guard validation.isAcceptable else {
                let first = validation.issues[0]
                throw CodeTimeError.unsupported("\(first.reason)：\(first.suggestion)")
            }
        }
        _ = try await database.updateProjectConfig(
            id: project.id,
            expectedRevision: project.configRevision
        ) { updated in
            updated.name = project.name
            updated.rootPath = project.rootPath
            updated.bookmark = project.bookmark
            updated.enabled = project.enabled
            updated.groupName = project.groupName
            updated.notes = project.notes
            updated.accessState = project.accessState
        }
        notifyChange()
    }

    public func setProjectEnabled(_ id: UUID, enabled: Bool) async throws {
        // Field-level CAS write: a stale struct captured elsewhere in this actor must
        // never resurrect an old name, path, policy or exclusion set.
        _ = try await database.setProjectEnabled(id: id, enabled: enabled)
        notifyChange()
    }

    /// Deletion is a two-phase operation: the project stops accepting new backups
    /// first, then its rows are removed only after no live job still owns it. A
    /// timeout leaves it in `.deleting` rather than pulling rows from under a running
    /// kopia process.
    public func deleteProject(id: UUID) async throws {
        guard let project = try await database.project(id: id) else { return }
        if project.lifecycle == .deleted { return }
        try await database.markProjectDeleting(id: id)
        notifyChange()

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let busy = try await projectHasLiveJobs(id: id) || activeProjects.contains(id)
            if !busy { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }

        if try await projectHasLiveJobs(id: id) || activeProjects.contains(id) {
            throw CodeTimeError.repositoryBusy("项目「\(project.name)」仍在备份，已标记为待删除，请稍后重试")
        }

        try await database.deleteProject(id: id)
        notifyChange()
        await syncProjectActivityMonitors()
        try await recordActivity(ActivityEvent(
            kind: .system,
            level: .warning,
            message: "已从列表移除项目（不会删除磁盘文件）"
        ))
    }

    private func projectHasLiveJobs(id: UUID) async throws -> Bool {
        let jobs = try await database.jobs(
            projectID: id,
            states: [.queued, .running],
            limit: 50
        )
        return jobs.contains { job in
            if let lease = job.lease { return !lease.isReclaimable() }
            // Unleased legacy rows only count while running; a queued retry cannot
            // start because `.deleting` makes the project unschedulable.
            return job.state == .running
        }
    }

    public func updatePolicy(_ policy: BackupPolicy) async throws {
        try await database.upsertPolicy(policy)
        notifyChange()
    }

    public func exclusionPreview(projectID: UUID) async throws -> ExclusionPreview {
        guard let project = try await database.project(id: projectID),
              let policy = try await database.policy(projectID: projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目不存在")
        }
        return try await withProject(project) { resolved in
            let matcher = ExclusionMatcher(
                rules: policy.excludeRules + KopiaIgnore.rules(at: URL(fileURLWithPath: resolved.rootPath)),
                includeEnvFiles: policy.includeEnvFiles,
                includeGitDirectory: policy.includeGitDirectory
            )
            return ExclusionScanner.preview(
                root: URL(fileURLWithPath: resolved.rootPath),
                matcher: matcher
            )
        }
    }

    public func exclusionPreview(
        directory: URL,
        rules: [ExclusionRule],
        includeEnvFiles: Bool,
        includeGitDirectory: Bool
    ) -> ExclusionPreview {
        let matcher = ExclusionMatcher(
            rules: rules + KopiaIgnore.rules(at: directory),
            includeEnvFiles: includeEnvFiles,
            includeGitDirectory: includeGitDirectory
        )
        return ExclusionScanner.preview(root: directory, matcher: matcher)
    }

    // MARK: - Snapshots

    /// Throws when the repository cannot be queried. A failed query is never rendered
    /// as "no backups"; callers keep the last known list and display the reason.
    public func refreshSnapshots(projectID: UUID) async throws -> [Snapshot] {
        guard let project = try await database.project(id: projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目不存在")
        }
        let cached = try await database.snapshots(projectID: projectID, limit: 1000)
        let settings = try await currentSettings()
        // Listing snapshots reads only the cloud/repository; the source directory
        // may legitimately be absent after a machine migration.
        let fresh: [Snapshot]
        if settings.engineMode == .cloudFirst {
            // Refresh the remote discovery cache first. It is only a cache; the
            // commit marker remains the authority for what exists.
            let source = try await currentV3Source()
            // Another Mac may have published while this process was running. A
            // user-visible refresh must not wait for the device-list TTL.
            try? await source.refreshDeviceList(force: true)
            let resolver = SnapshotFormatResolver(
                keyRing: try repositoryKeyRing(settings: settings),
                source: source,
                localSnapshotProbe: { [database] id in try? await database.snapshotRecord(id) },
                legacyProbe: { _, _ in nil }
            )
            // Use one consistent cloud listing for discovery and display.
            let commits = try await source.commits(projectID: projectID)
            do {
                try await resolver.refreshRemoteIndex(projectID: projectID, index: database, commits: commits)
            } catch let unavailable as CloudReadUnavailable {
                throw unavailable
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await logger.warning("远端快照索引刷新失败：\(error.localizedDescription)")
            }
            var v3 = CloudFirstEngineAdapter.history(commits)
            // Historical Kopia versions stay visible after the switch; they are
            // still restorable through the legacy coordinator.
            var knownV3 = Set((try? await database.remoteSnapshots(projectID: projectID, limit: 5000))?
                .map(\.snapshotID) ?? [])
            var localV3: [Snapshot] = []
            for snapshot in cached {
                if ((try? await database.snapshotRecord(snapshot.id)) ?? nil) != nil {
                    knownV3.insert(snapshot.id)
                    localV3.append(snapshot)
                }
            }
            let legacy = cached.filter { !knownV3.contains($0.id) }
            let v3IDs = Set(v3.map(\.id))
            v3.append(contentsOf: localV3.filter { !v3IDs.contains($0.id) })
            v3.append(contentsOf: legacy.filter { !v3IDs.contains($0.id) })
            fresh = v3
        } else {
            fresh = try await currentEngine().listSnapshots(project: project)
        }
        let sorted = fresh.sorted { $0.createdAt > $1.createdAt }
        let stored = Dictionary(uniqueKeysWithValues: cached.map { ($0.id, $0) })
        var merged: [Snapshot] = []
        for var snapshot in sorted {
            if let old = stored[snapshot.id] {
                snapshot.git = old.git
                snapshot.cloudState = old.cloudState
                snapshot.cloudGenerationID = old.cloudGenerationID
                snapshot.verifiedAt = old.verifiedAt
                snapshot.verificationLevel = old.verificationLevel
                if old.trigger != .scheduled { snapshot.trigger = old.trigger }
            }
            try await database.upsertSnapshot(snapshot)
            merged.append(snapshot)
        }
        if let newest = merged.max(by: { $0.createdAt < $1.createdAt }) {
            _ = try await database.recordLatestSnapshotIfNewer(
                projectID: projectID,
                snapshotID: newest.id,
                createdAt: newest.createdAt
            )
        }
        // CT-091: one status rule everywhere (the old inline mapping showed
        // localOnly as synced — inconsistent with projectStatus(for:)).
        await recomputeProjectStatus(projectID: projectID)
        await refreshRepositoryStateCache()
        return merged.sorted { $0.createdAt > $1.createdAt }
    }

    /// Typed variant for UI code: an explicit `.unavailable`/`.corrupted` result is
    /// distinguishable from a genuinely empty project.
    public func snapshotQuery(projectID: UUID) async -> SnapshotQueryResult {
        do {
            return .success(try await refreshSnapshots(projectID: projectID))
        } catch {
            await logger.warning("读取快照列表失败：\(error.localizedDescription)")
            if case CodeTimeError.repositoryCorrupted(let detail) = error {
                return .corrupted(detail)
            }
            if case CodeTimeError.repositoryMissing(let detail) = error {
                return .unavailable("备份仓库已丢失：\(detail)")
            }
            if case CodeTimeError.repositoryStateForbidden(let state, _) = error {
                return .unavailable("仓库处于 \(state) 状态，暂时无法读取快照")
            }
            return .unavailable(error.localizedDescription)
        }
    }

    /// Called when the app returns to the foreground or the iCloud container
    /// changes, so a Mac that came online is discovered without a restart.
    public func refreshCloudDeviceList() async {
        guard let source = try? await currentV3Source() else { return }
        do {
            try await source.refreshDeviceList(force: true)
        } catch {
            await logger.warning("刷新跨设备列表失败：\(error.localizedDescription)")
        }
    }

    private func refreshRepositoryStateCache() async {
        do {
            if try await currentSettings().engineMode == .cloudFirst {
                // v3 has no local repository; readiness means the key/cloud stack
                // is usable. Never rewrite the legacy repository state.
                repositoryStateCache = .ready
                return
            }
            let engine = try await currentEngine()
            var state = await engine.repositoryState()
            if state == .uninitialized, repositoryWasRegistered { state = .missing }
            repositoryStateCache = state
        } catch {
            await logger.warning("无法读取仓库状态：\(error.localizedDescription)")
        }
    }

    @discardableResult
    public func createSnapshot(
        projectID: UUID,
        trigger: BackupTrigger,
        retryJobID: UUID? = nil,
        allowsRetry: Bool = true,
        progress: (@Sendable (BackupPhaseSample) -> Void)? = nil
    ) async throws -> BackupOutcome {
        try beginWorkClaim()
        defer { endWorkClaim() }
        guard let project = try await database.project(id: projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目不存在")
        }
        guard let policy = try await database.policy(projectID: projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目缺少备份策略")
        }
        guard project.isSchedulable else {
            throw CodeTimeError.projectDeleted(projectID.uuidString)
        }
        guard !activeProjects.contains(projectID), !backupGateClosed else {
            throw CodeTimeError.backupAlreadyRunning
        }
        activeProjects.insert(projectID)
        backupGateClosed = true
        defer {
            activeProjects.remove(projectID)
            backupGateClosed = false
        }

        let settings = try await currentSettings()
        if settings.engineMode == .cloudFirst {
            await reconcileV3CommittedIndexes()
            await awaitV3IndexRecovery()
        }

        // A destructive GC/migration holds the exclusive side of this lock. No
        // job row is created until the shared side is granted, so a busy
        // maintenance run cannot leave behind an orphaned "running" job.
        let runtimeLease = try operationLeases.acquire(.shared, timeout: 30)
        defer {
            runtimeLease.release()
            if settings.engineMode == .cloudFirst {
                Task { [weak self] in await self?.reconcileV3CommittedIndexes() }
            }
        }
        let owner = ProcessIdentity.current(isAgent: Self.isAgentProcess)
        let leaseDuration: TimeInterval = 90
        // A backup may only ever read the project. Every path that will receive
        // writes (app data, spool/cache, recovery, repository, mirror) must be
        // disjoint from the source; otherwise refuse before creating a job.
        try await assertSourceProjectIsIndependent(project, settings: settings)
        // Check the project and claim the job in one SQLite write transaction.
        // No stale job object is written back before the lease is acquired.
        guard let claimed = try await database.claimBackupJob(
            projectID: projectID,
            retryJobID: retryJobID,
            trigger: trigger,
            owner: owner,
            expiresAt: Date().addingTimeInterval(leaseDuration)
        ) else {
            throw CodeTimeError.leaseConflict(owner: "另一个备份任务")
        }
        let job = claimed.job
        let leaseState = LeaseState()
        let usesCloudFirst = settings.engineMode == .cloudFirst
        let work = Task { [self] in
            if usesCloudFirst {
                let engine = try await currentV3Engine()
                return try await withProject(project) { resolved in
                    try await engine.createSnapshot(
                        project: resolved,
                        policy: policy,
                        trigger: trigger,
                        phaseObserver: progress
                    )
                }
            }
            let engine = try await currentEngine()
            return try await withProject(project) { resolved in
                try await engine.createSnapshot(project: resolved, policy: policy, trigger: trigger)
            }
        }
        // CT-101: register the in-flight job so a shutdown can cancel it and WAIT
        // for the Kopia child to be reaped before any lock is released.
        registerWork(
            ActiveWorkInfo(id: job.id, kind: .backup, projectID: projectID, startedAt: Date()),
            cancel: { work.cancel() }
        )
        defer { unregisterWork(job.id) }
        let heartbeat = Task { [database, logger] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                if Task.isCancelled { return }
                do {
                    let renewed = try await database.renewJobLease(
                        id: job.id,
                        owner: owner,
                        expiresAt: Date().addingTimeInterval(leaseDuration)
                    )
                    if !renewed {
                        leaseState.markLost()
                        work.cancel()
                        await logger.error("备份任务租约已丢失，正在停止当前任务")
                        return
                    }
                } catch {
                    await logger.warning("备份任务心跳写入失败：\(error.localizedDescription)")
                }
            }
        }
        defer { heartbeat.cancel() }

        try await database.updateProjectRuntime(
            id: projectID,
            status: .backingUp,
            clearLastError: true
        )
        notifyChange()

        do {
            // Propagate caller cancellation (scheduler stop / drain) into the work
            // task, which terminates the Kopia process group and waits for exit.
            let snapshot = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            if leaseState.isLost {
                throw CodeTimeError.leaseConflict(owner: "任务租约已被另一个进程接管")
            }
            // The project may have entered deletion while kopia was running. Do not
            // resurrect a row for a project the user already removed.
            guard try await database.project(id: projectID)?.lifecycle == .active else {
                throw CodeTimeError.projectDeleted(projectID.uuidString)
            }
            try await database.upsertSnapshot(snapshot)

            // CT-091: runtime fields are written together with the recompute;
            // the status itself is derived, never decided here.
            try await database.updateProjectRuntime(
                id: projectID,
                lastBackupAt: snapshot.createdAt,
                lastSnapshotID: snapshot.id,
                clearLastError: true
            )
            await recomputeProjectStatus(projectID: projectID)

            heartbeat.cancel()
            try await finishJob(job.id, state: .succeeded, owner: owner)

            try await recordActivity(ActivityEvent(
                kind: .backup,
                level: snapshot.status != .complete
                    ? .warning
                    : (snapshot.cloudState == .pending ? .info : .success),
                projectID: projectID,
                message: snapshot.cloudState == .pending
                    ? "\(project.name) 本地快照完成，iCloud 后台同步中"
                    : snapshot.status == .complete
                    ? "\(project.name) 备份完成"
                    : "\(project.name) 备份完成但存在读取失败",
                details: "\(snapshot.fileCount) 个文件 · \(CodeTimeFormat.bytes(snapshot.totalSize))"
            ))

            let cloudError = usesCloudFirst
                ? nil // the v3 commit is the publish; there is no second phase
                : await publishIfConfigured(snapshot: snapshot)
            if usesCloudFirst {
                await scheduleV3CloudPublish()
            }
            // CT-091: the post-publish status comes from the unified recompute —
            // which reads the NEWEST snapshot, so a concurrent newer snapshot's
            // failure cannot be masked by this (older) upload finishing.
            await recomputeProjectStatus(projectID: projectID)
            if let refreshed = try await database.snapshot(id: snapshot.id) {
                notifyChange()
                return BackupOutcome(snapshot: refreshed, cloudError: cloudError)
            }
            notifyChange()
            return BackupOutcome(snapshot: snapshot, cloudError: cloudError)
        } catch {
            heartbeat.cancel()
            if leaseState.isLost {
                // Another process owns this job now; do not overwrite its state or
                // schedule a retry against its lease.
                throw CodeTimeError.leaseConflict(owner: "任务租约已被另一个进程接管")
            }
            // CT-101: a shutdown/cancel is not a failure to retry. The job is
            // marked interrupted (with an explicit reason) and the project stays
            // scheduled, so the next launch or due time continues normally.
            let wasCancelled = Self.isCancellation(error)
            if wasCancelled {
                do {
                    try await finishJob(
                        job.id,
                        state: BackupJobState.interrupted,
                        errorMessage: "任务被中断（进程退出或用户取消）",
                        owner: owner
                    )
                } catch {
                    await logger.error("写入任务中断状态失败：\(error.localizedDescription)")
                }
                try? await database.updateProjectRuntime(
                    id: projectID,
                    status: .warning,
                    lastError: "备份被中断，下次调度会继续"
                )
                await logger.warning("备份任务被取消：\(error.localizedDescription)")
                throw error
            }
            let errorClass = RetryPolicy.classify(error)
            let retryDelay = allowsRetry
                ? RetryPolicy.default.delay(attempt: job.retryCount, errorClass: errorClass)
                : nil
            if let retryDelay {
                let scheduled: Bool
                do {
                    scheduled = try await database.scheduleRetry(
                        id: job.id,
                        owner: owner,
                        after: retryDelay,
                        errorClass: errorClass,
                        message: error.localizedDescription
                    )
                } catch {
                    await logger.error("写入重试计划失败：\(error.localizedDescription)")
                    throw error
                }
                guard scheduled else {
                    throw CodeTimeError.leaseConflict(owner: "任务租约已被另一个进程接管")
                }
                let retryNote = "\(error.localizedDescription)（约 \(max(1, Int(retryDelay / 60))) 分钟后自动重试）"
                try await database.updateProjectRuntime(
                    id: projectID,
                    status: .warning,
                    lastError: retryNote
                )
                await logger.warning("备份失败，已安排重试：\(error.localizedDescription)")
                do {
                    try await recordActivity(ActivityEvent(
                        kind: .backup,
                        level: .warning,
                        projectID: projectID,
                        message: "\(project.name) 备份失败，等待重试",
                        details: retryNote
                    ))
                } catch {
                    await logger.error("写入活动记录失败：\(error.localizedDescription)")
                }
            } else {
                do {
                    try await finishJob(job.id, state: .failed, errorMessage: error.localizedDescription, owner: owner)
                } catch {
                    await logger.error("写入任务失败状态出错：\(error.localizedDescription)")
                }
                try await database.updateProjectRuntime(
                    id: projectID,
                    status: .failed,
                    lastError: error.localizedDescription
                )
                await logger.error("备份失败：\(error.localizedDescription)")
                do {
                    try await recordActivity(ActivityEvent(
                        kind: .backup,
                        level: .error,
                        projectID: projectID,
                        message: "\(project.name) 备份失败",
                        details: error.localizedDescription
                    ))
                } catch {
                    await logger.error("写入活动记录失败：\(error.localizedDescription)")
                }
            }
            notifyChange()
            throw error
        }
    }

    public func dueProjects(now: Date = Date()) async throws -> [Project] {
        let settings = try await currentSettings()
        // Pausing must stop every process, not just the window that toggled it.
        guard settings.scheduler.allowsScheduling, !backupGateClosed else { return [] }
        let projects = try await database.projects()
        let retrying = try await database.pendingBackupRetryProjects()
        var due: [Project] = []
        for project in projects where project.isSchedulable {
            guard !activeProjects.contains(project.id), !retrying.contains(project.id) else { continue }
            let storedInterval = try await database.policy(projectID: project.id)?.intervalMinutes
            let interval = storedInterval ?? settings.scheduler.backupIntervalMinutes
            let last = project.lastBackupAt ?? .distantPast
            if now.timeIntervalSince(last) >= TimeInterval(max(1, interval) * 60) {
                due.append(project)
            }
        }
        return due
    }

    /// Queued retry jobs whose backoff has elapsed. The scheduler claims each one
    /// through its lease before running, so two processes cannot both execute it.
    public func dueRetryJobs(now: Date = Date()) async throws -> [BackupJob] {
        let jobs = try await database.dueRetryJobs(now: now, limit: 20, schedulingBackups: !backupGateClosed)
        // An event-driven backup may have acquired the gate while SQLite ran.
        return backupGateClosed ? jobs.filter { $0.type != .backup } : jobs
    }

    public func snapshots(projectID: UUID? = nil, limit: Int = 500) async throws -> [Snapshot] {
        try await database.snapshots(projectID: projectID, limit: limit)
    }

    public func snapshot(id: String) async throws -> Snapshot? {
        try await database.snapshot(id: id)
    }

    // MARK: - Browse / diff

    public func listDirectory(snapshotID: String, path: String) async throws -> [FileEntry] {
        let engine = try await engine(for: snapshotID)
        return try await engine.listDirectory(snapshotID: snapshotID, path: path)
    }

    public func searchFiles(
        snapshotID: String,
        query: String,
        limits: SearchLimits = .default
    ) async throws -> FileSearchResult {
        let resolved = try await resolveSnapshot(snapshotID)
        if resolved.format == .v3 {
            guard resolved.discoveryStatus != .corrupted else {
                throw CodeTimeError.manifestCorrupted("快照 \(snapshotID) 的 Manifest 无法通过校验")
            }
            return try await currentV3Engine().searchFiles(
                snapshotID: snapshotID, query: query, limits: limits
            )
        }
        guard let engine = try await engine(for: snapshotID) as? KopiaBackupEngine else {
            throw CodeTimeError.unsupported("旧版快照需要使用 Kopia 引擎搜索")
        }
        return try await engine.searchFiles(snapshotID: snapshotID, query: query, limits: limits)
    }

    public func readFile(snapshotID: String, path: String, maxBytes: Int = 2 * 1024 * 1024) async throws -> Data {
        let engine = try await engine(for: snapshotID)
        return try await engine.readFile(snapshotID: snapshotID, path: path, maxBytes: maxBytes)
    }

    public func diff(projectID: UUID, from snapshotA: String, to snapshotB: String) async throws -> SnapshotDiff {
        guard try await database.snapshot(id: snapshotA)?.projectID == projectID,
              try await database.snapshot(id: snapshotB)?.projectID == projectID else {
            throw CodeTimeError.unsupported("只能比较同一项目的快照")
        }
        let resolvedA = try await resolveSnapshot(snapshotA)
        let resolvedB = try await resolveSnapshot(snapshotB)
        guard resolvedA.format == resolvedB.format else {
            throw CodeTimeError.unsupported("v2 与 v3 版本使用不同的存储格式，暂不支持跨格式比较")
        }
        let engine: any BackupEngine
        if resolvedA.format == .v3 {
            engine = try await currentV3Engine()
        } else {
            engine = try await legacyEngine(for: [snapshotA, snapshotB])
        }
        return try await engine.diff(from: snapshotA, to: snapshotB)
    }

    // MARK: - Restore

    @discardableResult
    public func restore(_ request: RestoreRequest) async throws -> RestoreJob {
        guard let project = try await database.project(id: request.projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目不存在")
        }
        guard let snapshotRecord = try await database.snapshot(id: request.snapshotID),
              snapshotRecord.projectID == request.projectID else {
            throw CodeTimeError.snapshotNotFound(request.snapshotID)
        }
        // A prepared GC barrier promises the other devices that this Mac will not
        // start restoring a candidate snapshot. The check must happen before any
        // job/lease is created, not only while holding a local shared lock.
        let settingsForRestore = try await currentSettings()
        let protectedRoots = await protectedRestoreRoots(settings: settingsForRestore)
        if settingsForRestore.engineMode == .cloudFirst {
            let blocked = try await currentV3Store().blockedSnapshotIDs()
            if blocked.contains(request.snapshotID) {
                throw CodeTimeError.gcUnsafe(
                    reason: "快照 \(request.snapshotID) 正在 GC 清理计划中，恢复已被安全阻止"
                )
            }
        }

        // Original projects are permanently read-only. Overwrite-restore is the
        // one mode that intentionally writes into a project, so it is refused
        // outright rather than being an opt-in that can still damage sources.
        if request.mode == .overwrite {
            throw CodeTimeError.unsupported(
                "Temvra 对原始项目永久只读，不允许覆盖项目中的文件；请选择独立的新目录执行恢复副本"
            )
        }
        // Reject before creating a job, lease, or target lock. The check is
        // bidirectional against every registered source project, so neither the
        // project itself, a child of it, nor an ancestor of it can be a restore
        // destination.
        if request.mode != .preview {
            let sourceRoots = try (await database.projects()).compactMap(Self.availableSourceRootURL(for:))
            do {
                try SafePath.validateRestoreDestination(
                    request.destination,
                    protectedRoots: protectedRoots,
                    sourceRoots: sourceRoots
                )
            } catch let error as SafePath.SafePathError {
                switch error {
                case .overlapsSource(let path, let source):
                    throw CodeTimeError.pathOverlap(
                        path: path,
                        conflictsWith: "该位置与原始项目 \(source) 重叠；恢复只能写入独立目录"
                    )
                case .overlapsProtectedRoot(let path, let root):
                    throw CodeTimeError.pathOutsideProject("\(path)（与 Temvra 数据目录 \(root) 重叠）")
                default:
                    throw error
                }
            }
        }

        try beginWorkClaim()
        defer { endWorkClaim() }
        let runtimeLease = try operationLeases.acquire(.shared, timeout: 60)
        defer { runtimeLease.release() }

        var job = RestoreJob(
            projectID: request.projectID,
            snapshotID: request.snapshotID,
            relativePath: request.relativePath,
            mode: request.mode,
            targetPath: request.destination.path
        )

        // CT-111: two restores must never write the same destination. The lock
        // file lives in the lifecycle dir (keyed by the destination path), so the
        // user's target directory is never polluted.
        let targetLockURL = paths.lifecycleDir.appendingPathComponent(
            "restore-target-\(Self.stablePathHash(request.destination.standardizedFileURL.path)).lock"
        )
        let targetLock = RepositoryLock(path: targetLockURL.path)
        guard await Self.acquireFileLock(targetLock, timeout: 60) else {
            throw CodeTimeError.repositoryUnavailable(
                "另一个恢复任务正在写入 \(request.destination.path)"
            )
        }
        defer { targetLock.release() }

        try await database.upsertRestoreJob(job)
        if let conflicting = try await database.liveRestoreForTarget(
            request.destination.path, excluding: job.id
        ) {
            throw CodeTimeError.repositoryUnavailable(
                "另一个恢复任务（\(conflicting.id)）正在写入同一目标"
            )
        }
        let restoreOwner = ProcessIdentity.current(isAgent: Self.isAgentProcess)
        let restoreLeaseDuration: TimeInterval = 90
        guard try await database.claimRestoreJob(
            id: job.id,
            owner: restoreOwner,
            expiresAt: Date().addingTimeInterval(restoreLeaseDuration)
        ) != nil else {
            throw CodeTimeError.leaseConflict(owner: "另一个恢复任务")
        }
        do {
            _ = try await database.upsertRestoreJob(job, owner: restoreOwner)
        } catch {
            do {
                try await database.releaseRestoreLease(id: job.id, owner: restoreOwner)
            } catch {
                await logger.error("本地恢复首次写入失败后释放租约失败：\(error.localizedDescription)")
            }
            throw error
        }
        let restoreLeaseState = LeaseState()
        let restoreHeartbeat = Task { [database, logger] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                if Task.isCancelled { return }
                do {
                    let renewed = try await database.renewRestoreLease(
                        id: job.id,
                        owner: restoreOwner,
                        expiresAt: Date().addingTimeInterval(restoreLeaseDuration)
                    )
                    if !renewed {
                        restoreLeaseState.markLost()
                        await logger.error("本地恢复任务租约已丢失")
                        return
                    }
                } catch {
                    await logger.warning("本地恢复心跳写入失败：\(error.localizedDescription)")
                }
            }
        }
        defer { restoreHeartbeat.cancel() }

        if request.mode == .preview {
            job.status = .completed
            job.finishedAt = Date()
            _ = try await database.upsertRestoreJob(job, owner: restoreOwner)
            do {
                try await database.releaseRestoreLease(id: job.id, owner: restoreOwner)
            } catch {
                await logger.error("预览恢复后释放租约失败：\(error.localizedDescription)")
            }
            return job
        }

        do {
            let engine = try await self.engine(for: request.snapshotID)
            switch request.mode {
            case .preview:
                break
            case .overwrite:
                // Defense in depth: the early guard above already rejects this
                // before a job exists, but the engine branch must never become a
                // bypass if the request is refactored later.
                throw CodeTimeError.unsupported(
                    "Temvra 对原始项目永久只读，覆盖恢复已禁用；请恢复到独立目录"
                )
            case .copy, .wholeProject:
                let path = request.mode == .wholeProject ? nil : request.relativePath
                // CT-086: re-check immediately before the engine writes. The
                // destination was already validated against every source root
                // and CodeTime's data root before the job was created.
                try SafePath.validateRestoreDestination(
                    request.destination,
                    protectedRoots: protectedRoots
                )
                let destinationAccess = SecurityScopedAccess(url: request.destination)
                defer { destinationAccess.stop() }
                try await runRegisteredOperation(
                    id: job.id,
                    kind: .restore,
                    projectID: request.projectID
                ) {
                    try await engine.restore(
                        snapshotID: request.snapshotID,
                        path: path,
                        destination: request.destination,
                        overwrite: false
                    )
                }
            }

            guard !restoreLeaseState.isLost else {
                throw CodeTimeError.leaseConflict(owner: "恢复任务租约已被接管")
            }
            job.status = .completed
            job.finishedAt = Date()
            _ = try await database.upsertRestoreJob(job, owner: restoreOwner)
            do {
                try await database.releaseRestoreLease(id: job.id, owner: restoreOwner)
            } catch {
                await logger.error("恢复完成后释放租约失败：\(error.localizedDescription)")
            }
            // CT-091: restore outcome routes through the unified status recompute.
            await recomputeProjectStatus(projectID: request.projectID)
            try await recordActivity(ActivityEvent(
                kind: .restore,
                level: .success,
                projectID: request.projectID,
                message: "\(project.name) 恢复完成",
                details: request.mode.displayName + " → " + request.destination.path
            ))
            return job
        } catch {
            job.status = .failed
            job.finishedAt = Date()
            job.errorMessage = error.localizedDescription
            _ = try? await database.upsertRestoreJob(job, owner: restoreOwner)
            do {
                try await database.releaseRestoreLease(id: job.id, owner: restoreOwner)
            } catch {
                await logger.error("恢复失败后释放租约失败（租约过期后自动回收）：\(error.localizedDescription)")
            }
            try? await recordActivity(ActivityEvent(
                kind: .restore,
                level: .error,
                projectID: request.projectID,
                message: "\(project.name) 恢复失败",
                details: error.localizedDescription
            ))
            throw error
        }
    }

    public func restoreJobs(limit: Int = 100) async throws -> [RestoreJob] {
        try await database.restoreJobs(limit: limit)
    }

    // MARK: - Verification

    private func requirePublishedForVerification(_ snapshotID: String) async throws {
        // A pending intent is the durable record of an unfinished publish.
        // A missing marker without that record must still fail verification.
        if try await database.hasPendingCloudPublish(snapshotID: snapshotID) {
            throw SnapshotPublicationPending()
        }
    }

    /// v3 equivalent of the generation check: verify the newest committed
    /// snapshot's manifest and every chunk it references. An unreadable manifest
    /// clears the "verified" marker instead of leaving a stale success behind.
    private func verifyCloudV3(scheduled: Bool) async throws -> VerificationResult? {
        guard let newest = try await database.snapshots(limit: 1).first else {
            return nil
        }
        try await requirePublishedForVerification(newest.id)
        let engine = try await currentV3Engine()
        var result = try await engine.verify(snapshotID: newest.id) { [self] in
            try Task.checkCancellation()
            if scheduled { try await waitForBackupToFinish() }
        }
        try Task.checkCancellation()
        result.projectID = newest.projectID
        try await database.insertVerification(result)
        if var snapshot = try await database.snapshot(id: newest.id) {
            if result.outcome == .passed {
                snapshot.verifiedAt = Date()
                snapshot.verificationLevel = .cloudIntegrity
            } else {
                snapshot.verifiedAt = nil
                snapshot.verificationLevel = nil
            }
            try await database.upsertSnapshot(snapshot)
        }
        try await recordActivity(ActivityEvent(
            kind: .verification,
            level: result.outcome == .passed ? .success : .error,
            projectID: newest.projectID,
            message: result.outcome == .passed ? "云端 v3 版本校验通过" : "云端 v3 版本校验失败",
            details: result.details
        ))
        return result
    }

    @discardableResult
    public func verifySnapshot(projectID: UUID, snapshotID: String) async throws -> VerificationResult {
        let runtimeLease = try operationLeases.acquire(.shared, timeout: 30)
        defer { runtimeLease.release() }
        guard let project = try await database.project(id: projectID) else {
            throw CodeTimeError.repositoryUnavailable("项目不存在")
        }
        try await requirePublishedForVerification(snapshotID)
        let engine = try await self.engine(for: snapshotID)
        var result = try await engine.verify(snapshotID: snapshotID)
        result.projectID = projectID
        try await database.insertVerification(result)
        if var snapshot = try await database.snapshot(id: snapshotID) {
            if result.outcome == .passed {
                snapshot.verifiedAt = Date()
                snapshot.verificationLevel = .localRestore
            } else {
                // A failed verification must never leave an older "verified"
                // timestamp in place: that is a false success on the dashboard.
                snapshot.verifiedAt = nil
                snapshot.verificationLevel = nil
            }
            try await database.upsertSnapshot(snapshot)
        }
        try await recordActivity(ActivityEvent(
            kind: .verification,
            level: result.outcome == .passed ? .success : .error,
            projectID: projectID,
            message: result.outcome == .passed ? "\(project.name) 恢复校验通过" : "\(project.name) 恢复校验失败",
            details: result.details
        ))
        return result
    }

    // Preserve the current walk and its verified pack cache when a new
    // scheduled or event-driven backup takes priority.
    private func waitForBackupToFinish() async throws {
        while backupGateClosed {
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    @discardableResult
    public func verifyCloud() async throws -> VerificationResult? {
        try await verifyCloud(scheduled: false)
    }

    private func verifyCloud(scheduled: Bool) async throws -> VerificationResult? {
        let runtimeLease = try operationLeases.acquire(.shared, timeout: 30)
        defer { runtimeLease.release() }
        let settings = try await currentSettings()
        if settings.engineMode == .cloudFirst {
            return try await verifyCloudV3(scheduled: scheduled)
        }
        guard let store = try await makeCloudStoreIfConfigured(settings: settings) else {
            return nil
        }
        guard let repository else { return nil }
        // Use the entry list, not `listGenerations`, because the latter silently
        // drops unreadable generations and would verify an older version while
        // presenting the result as if the newest version had passed.
        let entries = try await store.listGenerationEntries(repositoryId: repository.id)
        guard let newest = entries.first else { return nil }

        let result: VerificationResult
        if let generation = newest.generation {
            result = try await store.verifyGeneration(generation.id)
        } else {
            result = VerificationResult(
                generationID: newest.id,
                level: .cloudIntegrity,
                outcome: .failed,
                details: "最新云端版本不可读取：\(newest.detail ?? newest.readState.rawValue)"
            )
            // The latest generation may have an older verified state in SQLite.
            // A failed/unreadable verification must clear it explicitly.
            if var stored = try? await database.generation(id: newest.id) {
                stored.state = .published
                stored.verifiedAt = nil
                stored.errorMessage = result.details
                try? await database.upsertGeneration(stored)
            }
        }
        try await database.insertVerification(result)

        if var generation = newest.generation {
            if result.outcome == .passed {
                generation.state = .verified
                generation.verifiedAt = Date()
                generation.errorMessage = nil
            } else {
                generation.state = .published
                generation.verifiedAt = nil
                generation.errorMessage = "完整性校验失败：\(result.details)"
            }
            try await database.upsertGeneration(generation)
        }

        try await recordActivity(ActivityEvent(
            kind: .verification,
            level: result.outcome == .passed ? .success : .error,
            message: "云端版本完整性校验\(result.outcome == .passed ? "通过" : "失败")",
            details: result.details
        ))
        return result
    }

    public func runPeriodicVerificationIfNeeded() async {
        await runMaintenanceIfDue(.verify)
    }

    public func cleanupCloudIfNeeded() async {
        await runMaintenanceIfDue(.cleanup)
    }

    /// §11 two-phase GC for v3. The first call only tombstones; deletions happen
    /// on a later run once the grace period has elapsed and every reference has
    /// been recomputed. Returns nil when the engine is not v3.
    @discardableResult
    public func runV3GarbageCollection(applyDeletions: Bool = false) async throws -> V3GCReport? {
        let settings = try await currentSettings()
        guard settings.engineMode == .cloudFirst else { return nil }
        let store = try await currentV3Store()
        let policies = try await v3RetentionPolicies()

        let lease: OperationLease
        do {
            // Destructive maintenance must exclude backups and restores across
            // processes. A busy system skips this pass rather than waiting.
            lease = try operationLeases.acquire(.exclusive, timeout: 0)
        } catch {
            return V3GCReport(phase: "sweep", skippedReason: "备份/恢复任务正在运行，GC 已跳过")
        }
        defer { lease.release() }

        // A deferred snapshot has durable local references before its cloud
        // commit is visible. Do not plan or apply retention in that window.
        if try await database.pendingCloudPublishCount() > 0 {
            return V3GCReport(phase: "sweep", skippedReason: "快照正在发布到 iCloud，稍后重试清理")
        }

        // Legacy per-object lock files can only be removed while no backup or
        // restore is running; this is the exclusive maintenance window.
        if let queue = try? await currentUploadQueue() {
            let removed = (try? await queue.removeLegacyPerObjectLocks()) ?? 0
            if removed > 0 {
                await logger.info("已清理 \(removed) 个旧版逐对象上传锁文件")
            }
        }

        let collector = CloudGarbageCollector(
            store: store,
            keyRing: try repositoryKeyRing(settings: settings),
            deviceID: try await currentDevice().id.uuidString,
            index: database,
            isSafeToCollect: { [self] in await isIdleForGarbageCollection() }
        )
        // Confirm other devices' epochs that are waiting for this Mac.
        _ = try await collector.acknowledgePendingEpochs()

        var report: V3GCReport
        let existing = try await store.epochsStrict().filter { !$0.isTerminal }
        if applyDeletions {
            report = try await collector.sweep(policies: policies)
            await logger.info(
                "v3 云端清理：删除对象 \(report.deletedObjects)、包 \(report.deletedPacks)、"
                + "节点 \(report.deletedNodes)、版本 \(report.deletedSnapshots)，"
                + "状态 \(report.epochState?.rawValue ?? "none")"
            )
            // Only create a new plan when there is no active epoch left; otherwise
            // the next maintenance pass resumes the same plan.
            if report.epochID == nil || report.epochState == .completed {
                let planned = try await collector.createTombstones(policies: policies)
                if report.epochID == nil { report = planned }
            }
        } else if existing.isEmpty {
            report = try await collector.createTombstones(policies: policies)
        } else {
            report = V3GCReport(
                phase: "plan",
                epochID: existing.first?.id,
                epochState: existing.first?.state,
                tombstonesPending: 0,
                skippedReason: "已有 GC Epoch 等待确认或宽限期"
            )
        }
        try? await database.checkpointWAL()
        return report
    }

    /// Runs on every device so an epoch created elsewhere can be confirmed when
    /// this Mac is idle. Acknowledgement is only a small metadata file; it never
    /// deletes anything.
    @discardableResult
    public func processV3GCEpochs() async -> [String] {
        do {
            let settings = try await currentSettings()
            guard settings.engineMode == .cloudFirst else { return [] }
            guard await isIdleForGarbageCollection() else { return [] }
            // Writing a prepared barrier must exclude backups/restores in this and
            // every other process; a shared lease would allow a new restore after
            // the ACK was written.
            let lease = try operationLeases.acquire(.exclusive, timeout: 0)
            defer { lease.release() }
            let collector = CloudGarbageCollector(
                store: try await currentV3Store(),
                keyRing: try repositoryKeyRing(settings: settings),
                deviceID: try await currentDevice().id.uuidString,
                index: database,
                isSafeToCollect: { [self] in await isIdleForGarbageCollection() }
            )
            let acknowledged = try await collector.acknowledgePendingEpochs()
            if !acknowledged.isEmpty {
                await logger.info("已确认 \(acknowledged.count) 个 GC Epoch")
            }
            return acknowledged
        } catch {
            await logger.warning("确认 GC Epoch 失败：\(error.localizedDescription)")
            return []
        }
    }

    private func v3RetentionPolicies() async throws -> [UUID: RetentionPolicy] {
        let projects = try await database.projects()
        var policies: [UUID: RetentionPolicy] = [:]
        for project in projects {
            policies[project.id] = (try? await database.policy(projectID: project.id))?.retention ?? .default
        }
        return policies
    }

    private func isIdleForGarbageCollection() async -> Bool {
        guard activeProjects.isEmpty, registeredWork.isEmpty, pendingWorkClaims == 0 else {
            return false
        }
        // Another process (UI or LaunchAgent) may own a backup lease even when
        // this process is idle.
        let projects = (try? await database.projects()) ?? []
        for project in projects {
            if ((try? await database.liveRunningJob(projectID: project.id)) ?? nil) != nil {
                return false
            }
        }
        return true
    }

    /// Runs a maintenance task only when its persisted next-run time has passed.
    /// Success and failure are recorded separately: a skipped or failed run must
    /// never look like a successful verification.
    public func runMaintenanceIfDue(_ task: CodeTimeJobType, now: Date = Date()) async {
        let settings: AppSettings
        do {
            settings = try await currentSettings()
        } catch {
            await logger.warning("维护任务无法读取设置：\(error.localizedDescription)")
            return
        }
        guard settings.scheduler.allowsScheduling else { return }

        let intervalSeconds: TimeInterval
        switch task {
        case .verify:
            guard settings.scheduler.verificationIntervalDays > 0 else { return }
            intervalSeconds = TimeInterval(settings.scheduler.verificationIntervalDays * 86_400)
        case .cleanup:
            intervalSeconds = TimeInterval(max(1, settings.scheduler.cleanupIntervalDays) * 86_400)
        case .localReclaim:
            let hours = settings.scheduler.localReclaimIntervalHours
            guard hours > 0 else { return }
            intervalSeconds = TimeInterval(hours) * 3_600
        default:
            return
        }

        let stored: MaintenanceTaskState?
        do {
            stored = try await database.maintenanceState(task)
        } catch {
            await logger.error("无法读取维护状态：\(error.localizedDescription)")
            return
        }
        if let next = stored?.nextRunAt, next > now { return }
        // Keep the task due. A full verification competes with an active backup
        // for the same FileProvider reads and can rematerialize the whole mirror.
        guard !backupGateClosed, !Task.isCancelled else { return }

        let started = Date()
        var successfulNextRun: Date?
        do {
            switch task {
            case .verify:
                let verification: VerificationResult?
                do {
                    verification = try await verifyCloud(scheduled: true)
                } catch let unavailable as CloudReadUnavailable {
                    try Task.checkCancellation()
                    try await recordMaintenanceSkip(
                        task, reason: unavailable.localizedDescription, at: Date(), interval: 900
                    )
                    await logger.warning("iCloud 读取暂不可用，完整性校验将在 15 分钟后重试")
                    return
                } catch is SnapshotPublicationPending {
                    try await recordMaintenanceSkip(
                        task, reason: "快照正在发布到 iCloud，稍后重试校验", at: started, interval: 300
                    )
                    return
                }
                guard let result = verification else {
                    try await recordMaintenanceSkip(task, reason: "未配置云端镜像", at: started, interval: intervalSeconds)
                    return
                }
                guard result.outcome == .passed else {
                    throw CodeTimeError.integrityFailure(result.details)
                }
                // CT-120 / 二.7: the periodic verify task also re-verifies the
                // local protection copies; corrupt ones are marked invalid.
                try await auditProtectionCopies()
                try await database.pruneReuseVerifications(before: now.addingTimeInterval(-7 * 86_400))
            case .cleanup:
                if settings.engineMode == .cloudFirst, try await database.pendingCloudPublishCount() > 0 {
                    try await recordMaintenanceSkip(task, reason: "快照正在发布到 iCloud，稍后重试清理", at: started, interval: 300)
                    return
                }
                await releaseLegacyRecoveryRepositoryIfIdle()
                if settings.engineMode == .cloudFirst {
                    guard let report = try await runV3GarbageCollection(applyDeletions: true) else {
                        try await recordMaintenanceSkip(task, reason: "v3 云端不可用", at: started, interval: intervalSeconds)
                        return
                    }
                    if let reason = report.skippedReason {
                        try await recordMaintenanceSkip(task, reason: reason, at: started, interval: intervalSeconds)
                        return
                    }
                    break
                }
                guard let report = try await cleanupCloud() else {
                    try await recordMaintenanceSkip(task, reason: "未配置云端镜像", at: started, interval: intervalSeconds)
                    return
                }
                if let reason = report.skippedReason {
                    try await recordMaintenanceSkip(task, reason: reason, at: started, interval: intervalSeconds)
                    return
                }
            case .localReclaim:
                guard settings.engineMode == .cloudFirst else {
                    try await recordMaintenanceSkip(
                        task, reason: "当前引擎不是云端优先", at: started, interval: intervalSeconds
                    )
                    return
                }
                guard let location = try? await resolveCloudRoot(settings: settings),
                      location.coordinated else {
                    try await recordMaintenanceSkip(
                        task, reason: "未启用 iCloud 本地副本", at: started, interval: intervalSeconds
                    )
                    return
                }
                let lease: OperationLease
                do {
                    lease = try operationLeases.acquire(.shared, timeout: 0)
                } catch {
                    try await recordMaintenanceSkip(
                        task, reason: "其他维护任务正在运行，稍后回收本地副本", at: started, interval: 300
                    )
                    return
                }
                defer { lease.release() }
                let report = try await releaseLocalCloudCopies()
                if !report.isComplete {
                    await logger.warning(
                        "本地副本回收后仍有 \(report.awaitingRelease) 个等待系统释放、"
                        + "\(report.failed) 个失败；稍后自动重试"
                    )
                    successfulNextRun = Date().addingTimeInterval(1_800)
                }
            default:
                return
            }
            guard !Task.isCancelled else { return }
            var state = stored ?? MaintenanceTaskState(task: task)
            state = state.recordingSuccess(
                at: Date(),
                nextRunAt: successfulNextRun ?? Date().addingTimeInterval(intervalSeconds)
            )
            try await database.saveMaintenanceState(state)
        } catch {
            guard !Task.isCancelled else { return }
            var state = stored ?? MaintenanceTaskState(task: task)
            state = state.recordingFailure(
                error.localizedDescription,
                at: Date(),
                nextRunAt: Date().addingTimeInterval(min(intervalSeconds, 3_600))
            )
            do {
                try await database.saveMaintenanceState(state)
            } catch {
                await logger.error("无法保存维护失败状态：\(error.localizedDescription)")
            }
            await logger.warning("维护任务 \(task.displayName) 失败：\(error.localizedDescription)")
        }
    }

    /// CT-120 / 二.7: re-verifies every project's protection copies. Corrupt
    /// copies are marked `.invalid` on disk by `ProtectedCopyStore.verifyCopy`;
    /// any failure fails the verify maintenance task so it surfaces in status.
    private func auditProtectionCopies() async throws {
        let projects = try await database.projects()
        var failures: [String] = []
        for project in projects {
            for failure in ProtectedCopyStore.auditProject(projectID: project.id, recoveryRoot: paths.recovery) {
                failures.append("\(project.name)：\(failure.directory.lastPathComponent) — \(failure.reason)")
            }
        }
        guard failures.isEmpty else {
            for failure in failures {
                await logger.error("保护副本校验失败：\(failure)")
            }
            throw CodeTimeError.integrityFailure("\(failures.count) 个保护副本校验失败")
        }
    }

    private func recordMaintenanceSkip(
        _ task: CodeTimeJobType,
        reason: String,
        at date: Date,
        interval: TimeInterval
    ) async throws {
        let stored = try await database.maintenanceState(task)
        var state = stored ?? MaintenanceTaskState(task: task)
        state = state.recordingSkip(reason, at: date, nextRunAt: date.addingTimeInterval(interval))
        try await database.saveMaintenanceState(state)
    }

    @discardableResult
    /// CT-105: `allowPhysicalDelete` defaults to false — an iCloud store then only
    /// reports what it WOULD delete. The UI's explicit "立即清理" action passes
    /// true after the user confirms; automatic maintenance never does.
    public func cleanupCloud(allowPhysicalDelete: Bool = false) async throws -> CloudCleanupReport? {
        let settings = try await currentSettings()
        guard let store = try await makeCloudStoreIfConfigured(settings: settings), let repository else {
            return nil
        }
        let report = try await store.cleanup(
            repositoryId: repository.id,
            gracePeriod: TimeInterval(settings.cloudGracePeriodDays * 86_400),
            minimumGenerations: settings.minimumCloudGenerations,
            allowPhysicalDelete: allowPhysicalDelete
        )
        let message: String
        if report.deletedObjects > 0 {
            message = "云端清理完成：删除 \(report.deletedObjects) 个对象，释放 \(CodeTimeFormat.bytes(report.freedBytes))"
        } else if report.plannedDeletes > 0 {
            message = "云端清理预览：可清理 \(report.plannedDeletes) 个对象（\(report.plannedGenerationDeletes) 个历史版本）"
        } else {
            message = "云端清理已暂停"
        }
        try await recordActivity(ActivityEvent(
            kind: .cleanup,
            level: report.deletedObjects > 0 ? .success : .warning,
            message: message,
            details: report.skippedReason
        ))
        return report
    }

    public func cloudSummary() async throws -> CloudStorageSummary? {
        let settings = try await currentSettings()
        if settings.engineMode == .cloudFirst {
            let objectCount = try await database.chunkCount()
            let byteSize = try await database.chunkBytes()
            let generationCount = try await database.committedSnapshotCount()
            return CloudStorageSummary(
                objectCount: objectCount,
                byteSize: byteSize,
                generationCount: generationCount,
                lastPublishedAt: try await database.latestPublishedSnapshotAt(),
                lastVerifiedAt: try await database.latestVerifiedSnapshotAt()
            )
        }
        guard let store = try await makeCloudStoreIfConfigured(settings: settings), let repository else {
            return nil
        }
        return try await store.storageSummary(repositoryId: repository.id)
    }

    public func cloudGenerations() async throws -> [CloudGeneration] {
        let settings = try await currentSettings()
        guard let store = try await makeCloudStoreIfConfigured(settings: settings), let repository else {
            return []
        }
        let entries = try await store.listGenerationEntries(repositoryId: repository.id)
        return entries.map { entry in
            if let generation = entry.generation { return generation }
            // Classify unreadable cause instead of blanket-failing everything.
            let state: CloudGenerationState
            switch entry.readState {
            case .notDownloaded: state = .staging
            case .unreadable: state = .published
            case .corrupted, .unsupportedVersion: state = .failed
            case .valid: state = .published
            }
            return CloudGeneration(
                id: entry.id,
                repositoryID: repository.id,
                deviceID: device?.id ?? UUID(),
                createdAt: entry.manifestModifiedAt ?? .distantPast,
                state: state,
                errorMessage: entry.detail ?? entry.readState.rawValue
            )
        }
    }

    /// CT-132: user-triggered "立即同步". Re-publishes the newest snapshot of
    /// every project whose cloud state is not synced. Idempotent: publishing a
    /// generation that already exists only re-confirms it.
    @discardableResult
    public func retryPendingCloudPublishes() async throws -> Int {
        let settings = try await currentSettings()
        guard settings.iCloudEnabled || !(settings.localMirrorPath ?? "").isEmpty else { return 0 }
        if settings.engineMode == .cloudFirst {
            await restartV3CloudPublish()
            return try await database.pendingCloudPublishCount()
        }
        var attempted = 0
        for project in try await database.projects() where project.lifecycle == .active {
            guard let latest = try await database.snapshots(projectID: project.id, limit: 1).first,
                  latest.cloudState != .synced else { continue }
            attempted += 1
            _ = await publishIfConfigured(snapshot: latest)
            await recomputeProjectStatus(projectID: project.id)
        }
        if attempted > 0 {
            await logger.info("重新安排了 \(attempted) 个项目的云端同步")
        }
        return attempted
    }

    // MARK: - Storage configuration (CT-129/130)

    /// Detection only: no settings change, no side effects beyond creating the
    /// backup folder and a write probe when iCloud is actually available.
    public func cloudSetupStatus(verifyUpload: Bool = false) async -> CloudSetupStatus {
        let setup = await CloudSetupService.detect()
        let status = verifyUpload ? await CloudSetupService.checkUpload(setup) : setup
        if status.isReady, (try? await currentSettings().iCloudEnabled) == true {
            Task { [weak self] in await self?.reconcileV3CommittedIndexes() }
        }
        // Stable code + short reason only; no paths of user projects, no secrets.
        await logger.info("iCloud 检测：\(status.diagnosticCode) · \(status.title)")
        return status
    }

    public enum StorageMode: Sendable, Equatable {
        case iCloud
        case localMirror(path: String?)
    }

    /// Switches the storage mode ONLY after verification succeeds. On any
    /// failure the existing settings are left untouched (CT-130) and the
    /// previous cloud/mirror data is never deleted.
    @discardableResult
    public func configureStorage(_ mode: StorageMode) async throws -> CloudSetupStatus {
        switch mode {
        case .iCloud:
            let status = await CloudSetupService.detect()
            guard status.isReady else {
                throw CodeTimeError.cloudSetupUnavailable(state: status.state.rawValue, detail: status.detail)
            }
            _ = try await mutateLatestSettings { settings in
                // Keep `localMirrorPath`/bookmark: switching back must not require
                // re-authorization, and the old mirror is never deleted.
                settings.iCloudEnabled = true
            }
        case .localMirror(let path):
            var bookmark: Data?
            if let path, !path.isEmpty {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                } catch {
                    throw CodeTimeError.securityScopeUnavailable("\(path)：\(error.localizedDescription)")
                }
                guard FileManager.default.isWritableFile(atPath: url.path) else {
                    throw CodeTimeError.securityScopeUnavailable(path)
                }
                bookmark = try? SecurityScopedBookmarks.makeBookmark(for: url)
            }
            _ = try await mutateLatestSettings { settings in
                settings.iCloudEnabled = false
                if let path, !path.isEmpty, settings.localMirrorPath != path {
                    settings.localMirrorPath = path
                    settings.localMirrorBookmark = bookmark
                }
            }
        }
        let status = await CloudSetupService.detect()
        await logger.info("存储位置已切换为 \(mode == .iCloud ? "iCloud" : "本地镜像")")
        return status
    }

    /// Disables iCloud mirroring but keeps every existing object, manifest and
    /// the configured local mirror path.
    public func disableICloudBackup() async throws {
        _ = try await mutateLatestSettings { settings in
            settings.iCloudEnabled = false
        }
    }

    /// Re-reads the latest row for each compare-and-set attempt. This preserves
    /// background-agent fields while making a user storage choice win without
    /// exposing an artificial revision conflict. The database still assigns the
    /// next revision; callers must never pre-increment it.
    private func mutateLatestSettings(
        _ mutate: (inout AppSettings) throws -> Void
    ) async throws -> AppSettings {
        var lastConflict: Error?
        for _ in 0..<5 {
            var settings = try await currentSettings()
            try mutate(&settings)
            do {
                return try await saveSettings(settings)
            } catch let error as PersistenceError {
                guard case .conflict = error else { throw error }
                lastConflict = error
            }
        }
        throw lastConflict ?? CodeTimeError.repositoryUnavailable("保存设置冲突重试次数已用尽")
    }

    // MARK: - Cloud internals

    private func publishIfConfigured(snapshot: Snapshot) async -> String? {
        if (try? await currentSettings())?.engineMode == .cloudFirst {
            // The v3 commit marker is the publish; there is no second upload.
            return nil
        }
        var activeGenerationID: UUID?
        do {
            let settings = try await currentSettings()
            guard let store = try await makeCloudStoreIfConfigured(settings: settings),
                  let repository, let device else {
                return nil
            }

            let snapshotIDs = try await database.snapshots(limit: 10_000).map { $0.id }
            var generation = CloudGeneration(
                repositoryID: repository.id,
                deviceID: device.id,
                state: .staging,
                snapshotIDs: snapshotIDs
            )
            activeGenerationID = generation.id
            try await database.upsertGeneration(generation)
            try await database.updateSnapshotCloud(
                id: snapshot.id,
                cloudState: .uploading,
                cloudGenerationID: generation.id
            )
            try await database.updateProjectRuntime(id: snapshot.projectID, status: .publishing)
            notifyChange()

            generation.state = .uploading
            try await database.upsertGeneration(generation)

            try await store.publish(repositoryId: repository.id, generation: generation)

            // CT-139: the recovery wizard shows "设备 / 时间 / 项目" before any
            // download. Paths only, merged and bounded; never file contents.
            if let project = try? await database.project(id: snapshot.projectID) {
                do {
                    try await store.recordProjectPaths([project.rootPath])
                } catch {
                    // Metadata only: a failure must never fail the publish.
                    await logger.warning("记录恢复项目路径失败：\(error.localizedDescription)")
                }
            }

            if let published = try await store.listGenerations(repositoryId: repository.id)
                .first(where: { $0.id == generation.id }) {
                generation = published
            }
            generation.state = .published
            generation.publishedAt = Date()
            try await database.upsertGeneration(generation)

            try await database.updateSnapshotCloud(
                id: snapshot.id,
                cloudState: .synced,
                cloudGenerationID: generation.id
            )
            try await recordActivity(ActivityEvent(
                kind: .upload,
                level: .success,
                projectID: snapshot.projectID,
                message: "云端版本已发布",
                details: "\(generation.objectCount) 个对象 · \(CodeTimeFormat.bytes(generation.byteSize))"
            ))
            notifyChange()
            return nil
        } catch {
            // The manifest may already be committed even if a later step failed.
            // Confirm the actual cloud state before reporting a failed publish.
            if let generationID = activeGenerationID {
                if let settings = try? await currentSettings(),
                   let store = try? await makeCloudStoreIfConfigured(settings: settings),
                   await store.confirmPublished(generationId: generationID) {
                    if var generation = try? await database.generation(id: generationID) {
                        generation.state = .published
                        generation.publishedAt = generation.publishedAt ?? Date()
                        generation.errorMessage = nil
                        try? await database.upsertGeneration(generation)
                    }
                    try? await database.updateSnapshotCloud(
                        id: snapshot.id,
                        cloudState: .synced,
                        cloudGenerationID: generationID
                    )
                    await refreshProjectCloudStatus(projectID: snapshot.projectID)
                    await logger.warning("云端发布已确认成功，后续本地记录失败已修复")
                    return nil
                }
            }

            await logger.error("云端同步失败：\(error.localizedDescription)")
            if let generationID = activeGenerationID {
                let errorClass = RetryPolicy.classify(error)
                if let delay = RetryPolicy.default.delay(attempt: 0, errorClass: errorClass) {
                    let uploadJob = BackupJob(
                        projectID: snapshot.projectID,
                        type: .upload,
                        state: .queued,
                        trigger: .scheduled,
                        repositoryID: repository?.id,
                        generationID: generationID,
                        snapshotID: snapshot.id,
                        errorClass: errorClass
                    )
                    do {
                        try await database.upsertJob(uploadJob)
                        try await database.scheduleRetry(
                            uploadJob,
                            after: delay,
                            errorClass: errorClass,
                            message: error.localizedDescription
                        )
                    } catch {
                        await logger.error("无法创建云端发布重试任务：\(error.localizedDescription)")
                    }
                }
            }
            do {
                if var snapshotState = try await database.snapshot(id: snapshot.id) {
                    snapshotState.cloudState = .failed
                    try await database.upsertSnapshot(snapshotState)
                }
            } catch {
                await logger.error("无法记录快照云端失败状态：\(error.localizedDescription)")
            }
            if let generationID = activeGenerationID {
                do {
                    if var failedGeneration = try await database.generation(id: generationID) {
                        failedGeneration.state = .failed
                        failedGeneration.errorMessage = error.localizedDescription
                        try await database.upsertGeneration(failedGeneration)
                    }
                } catch {
                    await logger.error("无法记录云端版本失败状态：\(error.localizedDescription)")
                }
            }
            do {
                try await recordActivity(ActivityEvent(
                    kind: .upload,
                    level: .error,
                    projectID: snapshot.projectID,
                    message: "云端同步失败，本地快照仍然有效",
                    details: error.localizedDescription
                ))
            } catch {
                await logger.error("无法写入云端失败活动：\(error.localizedDescription)")
            }
            notifyChange()
            return error.localizedDescription
        }
    }

    /// Retries a cloud publish independently of local snapshots. The lease prevents
    /// UI and Agent from uploading the same generation at the same time.
    /// CT-097: the lease is short-lived and renewed by a heartbeat — a dead
    /// uploader never blocks the retry for an hour, and a worker whose lease was
    /// taken over never commits state it no longer owns.
    @discardableResult
    public func retryCloudPublish(job: BackupJob) async -> Bool {
        guard let generationID = job.generationID, let repository else { return false }
        let owner = ProcessIdentity.current(isAgent: Self.isAgentProcess)
        let uploadLeaseDuration: TimeInterval = 90
        guard (try? await database.acquireJobLease(
            id: job.id,
            owner: owner,
            expiresAt: Date().addingTimeInterval(uploadLeaseDuration)
        )) != nil else {
            return false
        }
        let uploadLeaseState = LeaseState()
        let uploadHeartbeat = Task { [database, logger] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                if Task.isCancelled { return }
                do {
                    let renewed = try await database.renewJobLease(
                        id: job.id,
                        owner: owner,
                        expiresAt: Date().addingTimeInterval(uploadLeaseDuration)
                    )
                    if !renewed {
                        uploadLeaseState.markLost()
                        await logger.error("云端发布任务租约已丢失，正在停止当前上传")
                        return
                    }
                } catch {
                    await logger.warning("云端发布心跳写入失败：\(error.localizedDescription)")
                }
            }
        }
        defer { uploadHeartbeat.cancel() }
        // A retry upload holds `publish.lock` for as long as iCloud takes to
        // confirm every object. Without a runtime lease it can run alongside a
        // migration, which then blocks on that same lock and reports the vague
        // "仓库正在被另一个任务使用". Taking the shared side makes the two
        // mutually exclusive up front, so the migration fails fast with an
        // accurate reason instead of waiting out the upload.
        let uploadRuntimeLease: OperationLease
        do {
            uploadRuntimeLease = try await operationLeases.acquireAsync(.shared, timeout: 30)
        } catch {
            await logger.warning("云端发布被跳过：备份/迁移任务正在运行 — \(error.localizedDescription)")
            return false
        }
        defer { uploadRuntimeLease.release() }
        do {
            let settings = try await currentSettings()
            guard let store = try await makeCloudStoreIfConfigured(settings: settings) else {
                throw CodeTimeError.cloudNotConfigured
            }
            guard var generation = try await database.generation(id: generationID) else {
                throw CodeTimeError.generationNotFound(generationID.uuidString)
            }
            try await store.publish(repositoryId: repository.id, generation: generation)
            // CT-097: an irreversible publish must not be committed by a stale owner.
            guard !uploadLeaseState.isLost else {
                throw CodeTimeError.leaseConflict(owner: "云端发布任务租约已被接管")
            }
            generation.state = .published
            generation.publishedAt = generation.publishedAt ?? Date()
            generation.errorMessage = nil
            try await database.upsertGeneration(generation)
            if let snapshotID = job.snapshotID {
                try await database.updateSnapshotCloud(
                    id: snapshotID,
                    cloudState: .synced,
                    cloudGenerationID: generationID
                )
            }
            await recomputeProjectStatus(projectID: job.projectID)
            try await finishJob(job.id, state: .succeeded, owner: owner)
            try await recordActivity(ActivityEvent(
                kind: .upload,
                level: .success,
                projectID: job.projectID,
                message: "云端发布重试成功",
                details: generation.id.uuidString
            ))
            return true
        } catch {
            if let settings = try? await currentSettings(),
               let store = try? await makeCloudStoreIfConfigured(settings: settings),
               await store.confirmPublished(generationId: generationID) {
                if var generation = try? await database.generation(id: generationID) {
                    generation.state = .published
                    generation.publishedAt = generation.publishedAt ?? Date()
                    generation.errorMessage = nil
                    try? await database.upsertGeneration(generation)
                }
                if let snapshotID = job.snapshotID {
                    try? await database.updateSnapshotCloud(
                        id: snapshotID,
                        cloudState: .synced,
                        cloudGenerationID: generationID
                    )
                }
                try? await finishJob(job.id, state: .succeeded, owner: owner)
                await recomputeProjectStatus(projectID: job.projectID)
                return true
            }
            let errorClass = RetryPolicy.classify(error)
            if let delay = RetryPolicy.default.delay(attempt: job.retryCount, errorClass: errorClass) {
                do {
                    let scheduled = try await database.scheduleRetry(
                        id: job.id,
                        owner: owner,
                        after: delay,
                        errorClass: errorClass,
                        message: error.localizedDescription
                    )
                    if !scheduled { return false }
                } catch {
                    await logger.error("无法安排云端发布重试：\(error.localizedDescription)")
                }
            } else {
                try? await finishJob(job.id, state: .failed, errorMessage: error.localizedDescription, owner: owner)
            }
            await refreshProjectCloudStatus(
                projectID: job.projectID,
                fallbackError: "云端发布失败：\(error.localizedDescription)"
            )
            return false
        }
    }

    public static func projectStatus(for cloudState: CloudSyncState) -> ProjectStatus {
        switch cloudState {
        case .synced: return .synced
        case .localOnly: return .localOnly
        default: return .warning
        }
    }

    /// CT-091: single source of truth for project sync status. Every terminal or
    /// transitional business outcome (backup success/failure, publish success/
    /// failure, retry, restore, snapshot refresh) must route through here instead
    /// of deciding the final status itself.
    ///
    /// Rules (Goal §7.2):
    /// - A live (non-reclaimable) backup job pins `.backingUp` — an old upload
    ///   callback can never flip a running project to synced.
    /// - The NEWEST snapshot decides the sync state — an old snapshot's upload
    ///   finishing last can never override a newer snapshot's failure.
    /// - A newest snapshot with partial read failures stays `.warning` even when
    ///   its cloud state is synced.
    /// - Deleted / disabled projects are never resurrected by a recompute.
    func recomputeProjectStatus(projectID: UUID, fallbackError: String? = nil) async {
        do {
            // CT-110: one SQLite transaction — no stale read can be written back
            // over a newer snapshot from another process.
            guard let status = try await database.recomputeProjectRuntimeState(projectID: projectID) else {
                return
            }
            if let fallbackError, status != .synced, status != .localOnly {
                try await database.updateProjectRuntime(id: projectID, lastError: fallbackError)
            }
        } catch {
            await logger.warning("无法重算项目状态：\(error.localizedDescription)")
        }
    }

    /// Stable, launch-independent hash used for per-target lock file names.
    static func stablePathHash(_ path: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// Legacy entry point kept for existing callers; delegates to the unified
    /// recompute.
    func refreshProjectCloudStatus(projectID: UUID, fallbackError: String? = nil) async {
        await recomputeProjectStatus(projectID: projectID, fallbackError: fallbackError)
    }

    private func iCloudMirrorPath(settings: AppSettings) async -> String? {
        guard settings.iCloudEnabled else { return nil }
        return await CloudLocation.iCloudStorageRoot()?.path
    }

    struct CloudRoot: Sendable {
        var root: URL
        var coordinated: Bool
        var tracker: any CloudUploadTracking
        /// The exact container used for the upload confirmation check.
        var container: URL?
    }

    /// The real on-disk source root. A security-scoped bookmark is authoritative
    /// when the project was moved; a stored `rootPath` can otherwise be stale.
    private static func sourceRootURL(for project: Project) throws -> URL {
        if let bookmark = project.bookmark {
            do {
                return try SecurityScopedBookmarks.resolve(bookmark).url
            } catch {
                // A bookmark that exists but cannot be resolved means the real
                // source location is unknown. Never silently downgrade to a
                // possibly stale rootPath.
                throw CodeTimeError.unauthorized("无法解析项目「\(project.name)」的书签")
            }
        }
        return URL(fileURLWithPath: project.rootPath, isDirectory: true)
    }

    /// A recovered project may no longer exist locally. It is not a writable
    /// source then, so overlap checks may skip it — but an existing stale path
    /// plus an unresolvable bookmark is still an error.
    private static func availableSourceRootURL(for project: Project) throws -> URL? {
        if let bookmark = project.bookmark {
            do {
                return try SecurityScopedBookmarks.resolve(bookmark).url
            } catch {
                let fallback = URL(fileURLWithPath: project.rootPath, isDirectory: true)
                guard !FileManager.default.fileExists(atPath: fallback.path) else {
                    throw CodeTimeError.unauthorized("无法解析项目「\(project.name)」的书签")
                }
                return nil
            }
        }
        return URL(fileURLWithPath: project.rootPath, isDirectory: true)
    }

    /// Fails closed if any CodeTime write location (app data, spool/cache,
    /// lifecycle locks, repository, mirror) overlaps an original project.
    /// Backups may read sources; they may never create files in them.
    private func assertSourceProjectIsIndependent(
        _ project: Project,
        settings: AppSettings
    ) async throws {
        let source = try Self.sourceRootURL(for: project)
        var writeRoots: [(URL, String)] = [
            (paths.root, "Temvra 数据目录"),
            (paths.lifecycleDir, "Temvra 生命周期锁目录"),
        ]
        if let repository {
            writeRoots.append((URL(fileURLWithPath: repository.path, isDirectory: true), "备份仓库"))
        }
        if let mirror = settings.localMirrorPath, !mirror.isEmpty {
            writeRoots.append((URL(fileURLWithPath: mirror, isDirectory: true), "本地镜像目录"))
        }
        for (root, label) in writeRoots where SafePath.overlaps(source, root) {
            throw CodeTimeError.pathOverlap(
                path: source.path,
                conflictsWith: "原始项目与\(label)（\(root.path)）重叠；备份只能读取原始项目"
            )
        }
    }

    /// Cloud/mirror roots receive uploads, indexes and staging files. Refuse a
    /// root that overlaps any registered source project before creating it.
    private func assertManagedWriteRootIsIndependent(_ root: URL) async throws {
        // A database failure means the source list is unknown, not empty. Fail
        // closed instead of skipping every overlap check.
        let projects = try await database.projects()
        for project in projects {
            guard let source = try Self.availableSourceRootURL(for: project) else { continue }
            if SafePath.overlaps(root, source) {
                throw CodeTimeError.pathOverlap(
                    path: root.path,
                    conflictsWith: "备份写入目录与原始项目 \(source.path) 重叠"
                )
            }
        }
    }

    /// Every path that must never be a restore destination: app data, lifecycle
    /// locks, legacy repository and the configured cloud/mirror roots.
    private func protectedRestoreRoots(settings: AppSettings) async -> [URL] {
        var roots: [URL] = [paths.root, paths.lifecycleDir]
        if let repository {
            roots.append(URL(fileURLWithPath: repository.path, isDirectory: true))
        }
        if let mirror = settings.localMirrorPath, !mirror.isEmpty {
            roots.append(URL(fileURLWithPath: mirror, isDirectory: true))
        }
        if settings.iCloudEnabled, let iCloud = await CloudLocation.iCloudStorageRoot() {
            roots.append(iCloud)
        }
        return roots
    }

    /// Resolves the configured cloud/mirror root exactly once for both the v2
    /// mirror and the v3 store. A configured-but-unavailable iCloud is an error,
    /// never a silent fallback to another directory.
    private func resolveCloudRoot(settings: AppSettings) async throws -> CloudRoot? {
        if settings.iCloudEnabled {
            // The explicit setup check performs the write-probe. Internal reads
            // only need the container identity; repeating that probe on every
            // dashboard refresh wrote and deleted a file in iCloud every 20s.
            let status = await CloudSetupService.detect(provision: false)
            guard status.isReady, let iCloud = status.storageRoot else {
                throw CodeTimeError.cloudSetupUnavailable(state: status.state.rawValue, detail: status.detail)
            }
            try await assertManagedWriteRootIsIndependent(iCloud)
            let container = await CloudLocation.iCloudDocuments()
            return CloudRoot(
                root: iCloud,
                coordinated: true,
                tracker: UbiquitousUploadTracker(containerURL: container),
                container: container
            )
        }
        if let custom = settings.localMirrorPath, !custom.isEmpty {
            if let bookmark = settings.localMirrorBookmark {
                do {
                    let resolved = try SecurityScopedBookmarks.resolve(bookmark)
                    try await assertManagedWriteRootIsIndependent(resolved.url)
                    if mirrorAccess?.url.standardizedFileURL.path != resolved.url.standardizedFileURL.path {
                        mirrorAccess?.stop()
                        mirrorAccess = SecurityScopedAccess(url: resolved.url)
                    }
                    return await Self.customCloudRoot(resolved.url)
                } catch {
                    await markMirrorAccess(.stale)
                    throw CodeTimeError.bookmarkFailed("本地镜像授权已失效：\(error.localizedDescription)")
                }
            }
            let url = URL(fileURLWithPath: custom, isDirectory: true)
            try await assertManagedWriteRootIsIndependent(url)
            do {
                try await CloudProviderIO.run(
                    lane: .localFilesystem,
                    timeout: CloudProviderIO.defaultLocalFilesystemTimeout
                ) {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    guard FileManager.default.isWritableFile(atPath: url.path) else {
                        throw CodeTimeError.securityScopeUnavailable(custom)
                    }
                }
            } catch {
                throw CodeTimeError.securityScopeUnavailable("\(custom)：\(error.localizedDescription)")
            }
            return await Self.customCloudRoot(url)
        }
        return nil
    }

    private func makeCloudStoreIfConfigured(settings: AppSettings) async throws -> CloudMirrorStore? {
        guard let repository else { return nil }
        guard let location = try await resolveCloudRoot(settings: settings) else { return nil }
        let root = location.root
        let coordinated = location.coordinated
        let tracker = location.tracker

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return CloudMirrorStore(configuration: .init(
            storageRoot: root,
            repositoryID: repository.id,
            repositoryURL: URL(fileURLWithPath: repository.path),
            deviceID: try currentDevice().id,
            masterKeyProvider: keychain,
            passwordProvider: keychain,
            uploadTracker: tracker,
            coordinatedIO: coordinated,
            lockURL: URL(fileURLWithPath: repository.configPath)
                .deletingLastPathComponent()
                .appendingPathComponent("repository.lock"),
            publishLockURL: URL(fileURLWithPath: repository.configPath)
                .deletingLastPathComponent()
                .appendingPathComponent("publish.lock"),
            warningHandler: { [logger] message in
                Task { await logger.warning(message) }
            },
            uploadParallelism: settings.performance.uploadParallelism
        ))
    }

    // MARK: - Disaster recovery

    /// Enumerates every decryptable device/repository pair instead of silently
    /// picking the first directory on disk.
    public func cloudRecoveryCandidates(storageRoot: URL, recoveryKeyText: String) async throws -> [RecoveryCandidate] {
        let key = try RecoveryKey.parse(recoveryKeyText)
        do {
            return try await CloudMirrorStore.recoverCandidates(storageRoot: storageRoot, recoveryKey: key)
        } catch CloudStoreError.notFound {
            return []
        }
    }

    // MARK: - Cloud Format v3 recovery (§9.5)

    private static func usesCoordinatedRecoveryAccess(
        _ root: URL,
        knownICloudRoot: Bool
    ) async -> Bool {
        if knownICloudRoot
            || root.standardizedFileURL.resolvingSymlinksInPath().pathComponents.contains("Mobile Documents") {
            return true
        }
        return (try? await CloudProviderIO.run(
            lane: .providerMetadata,
            timeout: CloudProviderIO.defaultMetadataTimeout
        ) {
            let values = try root.resourceValues(forKeys: [.isUbiquitousItemKey])
            return values.isUbiquitousItem == true
        }) ?? false
    }

    private static func customCloudRoot(_ root: URL) async -> CloudRoot {
        let coordinated = await usesCoordinatedRecoveryAccess(root, knownICloudRoot: false)
        return CloudRoot(
            root: root, coordinated: coordinated,
            tracker: coordinated ? UbiquitousUploadTracker() : NoopUploadTracker()
        )
    }

    /// Discovers verified metadata, or checks all data for one selected project.
    public func v3RecoveryCandidates(
        storageRoot: URL,
        recoveryKeyText: String,
        knownICloudRoot: Bool = false,
        verifyCandidateID: String? = nil
    ) async throws -> [V3RecoveryProject] {
        try await v3RecoveryCandidates(
            storageRoot: storageRoot,
            credential: .recoveryKey(recoveryKeyText),
            knownICloudRoot: knownICloudRoot,
            verifyCandidateID: verifyCandidateID
        )
    }

    /// Resolves what the user typed into a key, using the repository's own
    /// metadata as the authority. The credential must match the mode the
    /// repository was created with; there is no silent fallback, because a
    /// "helpful" fallback would either weaken an encrypted repository or read an
    /// unencrypted one with a key that means nothing.
    public func repositoryRecoveryKey(
        storageRoot: URL,
        credential: RepositoryRecoveryCredential,
        knownICloudRoot: Bool = false
    ) async throws -> RepositoryKey {
        let root = storageRoot.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let coordinated = await Self.usesCoordinatedRecoveryAccess(
            storageRoot,
            knownICloudRoot: knownICloudRoot
        )
        let access: any CloudFileAccess = coordinated
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        guard let format = try await CloudObjectStoreV3.readFormatFile(root: root, access: access) else {
            throw CodeTimeError.repositoryUnavailable("所选目录中没有 Temvra 备份")
        }
        let mode = format.encryption ?? .generated
        let current: RepositoryKeyMaterial
        switch (mode, credential) {
        case (.generated, .recoveryKey(let text)):
            current = RepositoryKeyMaterial(mode: .generated, masterKey: try RecoveryKey.parse(text))
        case (.passphrase, .passphrase(let text)):
            guard let derivation = format.keyDerivation, let verifier = format.passphraseVerifier else {
                throw CodeTimeError.repositoryUnavailable("该备份缺少口令参数，无法校验口令")
            }
            do {
                let derived = try RepositoryKeyDerivation.verify(
                    passphrase: text, derivation: derivation, verifier: verifier
                )
                current = RepositoryKeyMaterial(mode: .passphrase, masterKey: derived.masterKey)
            } catch let error as RepositoryKeyError {
                throw CodeTimeError.unauthorized(error.errorDescription ?? "口令不正确")
            }
        case (.none, _):
            current = RepositoryKeyMaterial(mode: .none, masterKey: RepositoryKey.unencrypted.masterKey)
        case (.generated, _):
            throw CodeTimeError.unauthorized("该备份使用程序生成的密钥，请改填恢复密钥")
        case (.passphrase, _):
            throw CodeTimeError.unauthorized("该备份使用口令加密，请改填备份口令")
        }
        return RepositoryKey(
            mode: current.mode,
            masterKey: current.masterKey,
            derivation: mode == .passphrase ? format.keyDerivation : nil,
            verifier: mode == .passphrase ? format.passphraseVerifier : nil
        )
    }

    /// The current key plus every retired key this credential can unlock.
    ///
    /// A version published before an encryption-mode switch is still sealed with
    /// the key that was current then. Those keys travel in `format.json`, sealed
    /// under the current key, so one correct credential is enough to read the
    /// whole history. A retired key that was never sealed (a switch to
    /// unencrypted) stays unreadable here by design and is reported instead of
    /// being silently skipped.
    public func repositoryRecoveryKeyRing(
        storageRoot: URL,
        credential: RepositoryRecoveryCredential,
        knownICloudRoot: Bool = false
    ) async throws -> (ring: RepositoryKeyRing, unreadablePreviousModes: [RepositoryKeyMode]) {
        let current = try await repositoryRecoveryKey(
            storageRoot: storageRoot, credential: credential, knownICloudRoot: knownICloudRoot
        )
        let root = storageRoot.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let coordinated = await Self.usesCoordinatedRecoveryAccess(
            storageRoot,
            knownICloudRoot: knownICloudRoot
        )
        let access: any CloudFileAccess = coordinated
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        let format = try await CloudObjectStoreV3.readFormatFile(root: root, access: access)
        var previous: [RepositoryKeyMaterial] = []
        var unreadable: [RepositoryKeyMode] = []
        for record in format?.previousKeys ?? [] {
            guard let sealed = record.sealedKey, current.mode.isEncrypted else {
                unreadable.append(record.mode)
                continue
            }
            do {
                let opened = try CryptoBox.open(
                    sealed,
                    masterKey: current.masterKey,
                    context: CloudObjectStoreV3.previousKeyContext
                )
                let material = RepositoryKeyMaterial(mode: record.mode, masterKey: opened)
                if material != RepositoryKeyMaterial(mode: current.mode, masterKey: current.masterKey),
                   !previous.contains(material) {
                    previous.append(material)
                }
            } catch {
                unreadable.append(record.mode)
            }
        }
        return (
            RepositoryKeyRing(
                current: RepositoryKeyMaterial(mode: current.mode, masterKey: current.masterKey),
                previous: previous
            ),
            unreadable
        )
    }

    /// Discovers verified metadata, or checks all data for one selected project.
    public func v3RecoveryCandidates(
        storageRoot: URL,
        credential: RepositoryRecoveryCredential,
        knownICloudRoot: Bool = false,
        verifyCandidateID: String? = nil
    ) async throws -> [V3RecoveryProject] {
        let recovered = try await repositoryRecoveryKeyRing(
            storageRoot: storageRoot,
            credential: credential,
            knownICloudRoot: knownICloudRoot
        )
        let root = storageRoot.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let coordinated = await Self.usesCoordinatedRecoveryAccess(
            storageRoot,
            knownICloudRoot: knownICloudRoot
        )
        return try await CloudRecoveryV3.scan(
            root: root,
            masterKey: recovered.ring.current.masterKey,
            keyMode: recovered.ring.mode,
            keyRing: recovered.ring,
            access: coordinated ? ICloudCoordinatedFileAccess() : LocalFileAccess(),
            eviction: coordinated ? ICloudEvictionManager() : nil,
            leaseManager: v3LeaseManager,
            verifyData: verifyCandidateID != nil, onlyCandidateID: verifyCandidateID
        )
    }

    private func hasV3RecoveryState(existingProjects: [Project]) async throws -> Bool {
        if !existingProjects.isEmpty { return true }
        if try await database.snapshotCount() > 0 { return true }
        let pending = try await database.pendingUploads(state: nil, limit: 1)
        return !pending.isEmpty
    }

    private func v3RecoverySettings(
        _ current: AppSettings,
        storageRoot: URL,
        hasLocalData: Bool
    ) async throws -> AppSettings {
        let builtInCloud = await CloudLocation.iCloudStorageRoot().map(SafePath.resolved)
        let selectedRoot = SafePath.resolved(storageRoot)
        let localRoot = current.localMirrorPath.map {
            SafePath.resolved(URL(fileURLWithPath: $0, isDirectory: true))
        }
        if (current.iCloudEnabled ? builtInCloud : localRoot) == selectedRoot {
            return current
        }
        guard !hasLocalData else {
            throw CodeTimeError.repositoryUnavailable("所选恢复目录与当前备份位置不同；已有项目使用原备份位置")
        }

        var updated = current
        updated.iCloudEnabled = builtInCloud == selectedRoot
        if !updated.iCloudEnabled {
            updated.localMirrorPath = storageRoot.path
            let bookmark = try? SecurityScopedBookmarks.makeBookmark(for: storageRoot)
            updated.localMirrorBookmark = bookmark
            updated.localMirrorAccessState = bookmark == nil ? .unknown : .granted
        }
        return updated
    }

    /// Restores one v3 version on a new Mac and registers the project locally so
    /// the restored history is browsable and restorable again.
    @discardableResult
    public func recoverV3Project(
        storageRoot: URL,
        recoveryKeyText: String,
        candidate: V3RecoveryProject,
        destination: URL,
        snapshotID: String? = nil,
        knownICloudRoot: Bool = false
    ) async throws -> UUID {
        try await recoverV3Project(
            storageRoot: storageRoot,
            credential: .recoveryKey(recoveryKeyText),
            candidate: candidate,
            destination: destination,
            snapshotID: snapshotID,
            knownICloudRoot: knownICloudRoot
        )
    }

    @discardableResult
    public func recoverV3Project(
        storageRoot: URL,
        credential: RepositoryRecoveryCredential,
        candidate: V3RecoveryProject,
        destination: URL,
        snapshotID: String? = nil,
        knownICloudRoot: Bool = false
    ) async throws -> UUID {
        let resolved = try await repositoryRecoveryKey(
            storageRoot: storageRoot,
            credential: credential,
            knownICloudRoot: knownICloudRoot
        )
        let recovered = try await repositoryRecoveryKeyRing(
            storageRoot: storageRoot,
            credential: credential,
            knownICloudRoot: knownICloudRoot
        )
        let ring = recovered.ring
        let key = ring.current.masterKey
        let unreadablePreviousModes = recovered.unreadablePreviousModes
        let lease = try operationLeases.acquire(.exclusive)
        defer { lease.release() }
        let root = storageRoot.appendingPathComponent(CloudFormatV3.folderName, isDirectory: true)
        let coordinated = await Self.usesCoordinatedRecoveryAccess(
            storageRoot,
            knownICloudRoot: knownICloudRoot
        )
        let access: CloudFileAccess = coordinated
            ? ICloudCoordinatedFileAccess()
            : LocalFileAccess()
        let store = CloudObjectStoreV3(
            root: root,
            deviceID: candidate.sourceDeviceID,
            keyRing: ring,
            access: access,
            tracker: coordinated
                ? UbiquitousUploadTracker(containerURL: await CloudLocation.iCloudDocuments())
                : NoopUploadTracker(),
            eviction: coordinated ? ICloudEvictionManager() : nil,
            leaseManager: v3LeaseManager
        )
        let commits = try await store.strictCommits(projectID: candidate.projectID)
        let selectedSnapshotID = snapshotID ?? candidate.latestSnapshotID
        guard let target = commits
            .filter({ $0.snapshotID == selectedSnapshotID })
            .max(by: { $0.committedAt < $1.committedAt })
        else {
            throw CodeTimeError.snapshotNotFound(snapshotID ?? candidate.latestSnapshotID ?? "")
        }
        // Registering the restored project uses its original ID (the manifest
        // context depends on it), so refuse before downloading anything.
        if try await database.project(id: candidate.projectID) != nil {
            throw CodeTimeError.unsupported("该项目的恢复目标已存在，请使用普通恢复功能")
        }
        // Disaster recovery is still a restore: it must land in an independent
        // directory, never inside or above a project that already exists locally.
        let existingProjects = try await database.projects()
        let recoverySourceRoots = try existingProjects.compactMap(Self.availableSourceRootURL(for:))
        let activeSettings = try await currentSettings()
        let installationHasData = try await hasV3RecoveryState(existingProjects: existingProjects)
        let recoverySettings = try await v3RecoverySettings(
            activeSettings, storageRoot: storageRoot, hasLocalData: installationHasData
        )
        if installationHasData, resolved.mode.isEncrypted {
            let localKey = try? keychain.masterKey()
            let matches = localKey == key
            // A passphrase repository derives the key, so a differing local key
            // is only a mismatch when this installation already has data of its
            // own; adopting another repository's key would silently point this
            // Mac at the wrong cloud namespace.
            if !matches {
                throw CodeTimeError.restoreKeyMismatch
            }
        }
        do {
            try SafePath.validateRestoreDestination(
                destination,
                protectedRoots: [paths.root, paths.lifecycleDir, storageRoot, root],
                sourceRoots: recoverySourceRoots
            )
        } catch let error as SafePath.SafePathError {
            switch error {
            case .overlapsSource(let path, let source):
                throw CodeTimeError.pathOverlap(
                    path: path,
                    conflictsWith: "该位置与原始项目 \(source) 重叠；恢复只能写入独立目录"
                )
            case .overlapsProtectedRoot(let path, let root):
                throw CodeTimeError.pathOutsideProject("\(path)（与 Temvra 数据目录 \(root) 重叠）")
            default:
                throw error
            }
        }

        // Recovery is a restore path too: a GC candidate protected by a device
        // barrier must not be downloaded/restored on this Mac.
        if try await store.blockedSnapshotIDs().contains(target.snapshotID) {
            throw CodeTimeError.gcUnsafe(
                reason: "版本 \(target.snapshotID) 正在 GC 清理计划中，恢复已被安全阻止"
            )
        }
        let reader = CloudRestoreEngine(
            keyRing: ring,
            source: store,
            options: RestoreOptions(
                sourceRoots: recoverySourceRoots + [storageRoot],
                protectedRoots: [paths.root, paths.lifecycleDir, root]
            )
        )
        _ = try await reader.restore(
            projectID: candidate.projectID,
            snapshotID: target.snapshotID,
            target: .project,
            destination: destination
        )

        // Bind an empty installation to the recovered key and storage before
        // making the imported history available to the scheduler.
        if !installationHasData {
            switch (resolved.mode, credential) {
            case (.generated, _):
                try keychain.adoptV3RecoveryKey(key)
            case (.passphrase, .passphrase(let text)):
                try keychain.installPassphraseSecrets(masterKey: key, passphrase: text)
                if let derivation = resolved.derivation {
                    try keychain.storePassphraseDerivation(derivation)
                }
            case (.passphrase, _):
                throw CodeTimeError.unauthorized("该备份使用口令加密，请改填备份口令")
            case (.none, _):
                break
            }
            // Retired keys unlocked by this credential are kept locally, so the
            // versions written before a mode switch stay readable here without
            // asking for the old key again.
            try keychain.storeKeyRingHistory(ring.previous)
        }
        var updated = recoverySettings
        updated.engineMode = .cloudFirst
        updated.keyMode = resolved.mode
        let settings = try await saveSettings(updated)
        rebuildEngine()

        // Register the restored project under its ORIGINAL project ID: the cloud
        // commit/manifest context is keyed by it, so browsing and later backups
        // continue the same history instead of forking a second project.
        let bookmark = try? SecurityScopedBookmarks.makeBookmark(for: destination)
        var project = Project(
            id: candidate.projectID,
            name: destination.lastPathComponent,
            rootPath: destination.path,
            bookmark: bookmark
        )
        project.accessState = bookmark == nil ? .unknown : .granted
        project.lastBackupAt = target.committedAt
        project.lastSnapshotID = target.snapshotID
        project.status = .synced
        project.lastCloudState = .synced
        try await database.upsertProject(project)
        try await database.upsertPolicy(BackupPolicy(
            projectID: project.id,
            intervalMinutes: settings.globalIntervalMinutes,
            performance: settings.performance
        ))

        // Make the full history visible locally. Old versions are read from cloud
        // commits; no chunk is downloaded until the user asks for it.
        for commit in commits {
            var snapshot = Snapshot(
                id: commit.snapshotID,
                projectID: commit.projectID,
                createdAt: commit.committedAt,
                finishedAt: commit.committedAt,
                summary: "\(commit.fileCount) 个文件",
                status: .complete,
                fileCount: commit.fileCount,
                totalSize: commit.totalBytes,
                cloudState: .synced
            )
            if commit.snapshotID == target.snapshotID {
                snapshot.verifiedAt = Date()
                snapshot.verificationLevel = .crossDeviceRestore
            }
            try await database.upsertSnapshot(snapshot)
            var record = SnapshotRecordV3(
                snapshotID: commit.snapshotID,
                projectID: commit.projectID,
                createdAt: commit.committedAt,
                rootNodeID: "",
                fileCount: commit.fileCount,
                totalBytes: commit.totalBytes,
                uploadState: .uploaded,
                commitState: .committed,
                manifestPayloadHash: commit.manifestPayloadHash
            )
            record.rootNodeID = (try? await reader.loadManifest(
                projectID: commit.projectID, snapshotID: commit.snapshotID
            ))?.rootNodeID ?? ""
            try await database.upsertSnapshot(record)
        }

        try await recordActivity(ActivityEvent(
            kind: .restore,
            level: .success,
            projectID: project.id,
            message: "已从 iCloud 恢复 \(project.name)",
            details: "版本 \(target.snapshotID) · \(target.fileCount) 个文件"
        ))
        if !unreadablePreviousModes.isEmpty {
            // Say it plainly: this Mac can restore what it just restored, but
            // some older versions were written under a key that was not carried
            // across the switch. Silence here would look like data loss later.
            let modes = Set(unreadablePreviousModes.map(\.description)).sorted().joined(separator: "、")
            await logger.warning("部分旧版本使用已不再携带的密钥（\(modes)），无法在此 Mac 恢复")
        }
        return project.id
    }

    public func recoverFromCloud(storageRoot: URL, recoveryKeyText: String) async throws -> CloudRecoveryResult {
        let candidates = try await cloudRecoveryCandidates(storageRoot: storageRoot, recoveryKeyText: recoveryKeyText)
        guard let candidate = candidates.first(where: { $0.isRestorable }) else {
            throw CodeTimeError.noRecoveryCandidate
        }
        return try await recoverFromCloud(
            candidate: candidate,
            storageRoot: storageRoot,
            recoveryKeyText: recoveryKeyText
        )
    }

    /// Repairs the Keychain after a Beta → Release migration when the old
    /// Keychain item is not readable by the Release signing identity. The
    /// repository itself is already present; only the encrypted recovery payload
    /// is used to install the master key and repository password.
    public func installSecretsFromCloud(storageRoot: URL, recoveryKeyText: String) async throws {
        let key = try RecoveryKey.parse(recoveryKeyText)
        guard let record = try await database.codable(RepositoryRecord.self, forKey: Keys.repository) else {
            throw CodeTimeError.repositoryUnavailable("本机没有待修复的仓库记录")
        }
        let recovered = try await CloudMirrorStore.recover(
            storageRoot: storageRoot,
            recoveryKey: key,
            repositoryID: record.id
        )
        guard recovered.repositoryID == record.id else {
            throw CodeTimeError.restoreKeyMismatch
        }
        try keychain.installSecrets(
            masterKey: key,
            repositoryPassword: recovered.repositoryPassword
        )
        self.repository = record
        rebuildEngine()
    }

    public func latestCloudRestoreJob() async throws -> CloudRestoreJob? {
        let jobs = try await database.cloudRestoreJobs(limit: 20)
        return jobs.first { !$0.state.isTerminal }
    }

    // MARK: Cloud restore commit journal (CT-102)

    /// Explicit crash positions for the restore commit. The journal lives in the
    /// repository root (OUTSIDE the staging directory, which is about to be moved)
    /// and is the authority on whether the move already happened.
    struct RestoreCommitJournal: Codable, Sendable {
        enum Phase: String, Codable, Sendable {
            /// Staging is verified and about to be moved into place.
            case prepared
            /// `moveItem(staging -> repo)` has completed.
            case replaced
        }

        var jobID: UUID
        var repositoryID: UUID
        var generationID: UUID
        var stagingPath: String
        var repositoryURL: String
        var phase: Phase
        var updatedAt: Date
    }

    /// P2-6: the single validation every restore staging path must pass before
    /// any download or filesystem write. Extracted so tests can exercise the
    /// production function instead of re-implementing its steps.
    static func validateRestoreStaging(_ path: String, repositoryRoot: URL) throws -> URL {
        try SafePath.assertRealDirectoryNotSymlink(path)
        return try SafePath.containedDirectChild(path, within: repositoryRoot)
    }

    static func restoreCommitJournalURL(repositoryRoot: URL, jobID: UUID) -> URL {
        repositoryRoot.appendingPathComponent(
            "restore-commit-\(jobID.uuidString.prefix(8)).json",
            isDirectory: false
        )
    }

    /// Reads and validates the journal. A journal whose identity does not match
    /// this job/repository/generation is an error — never silently ignored.
    static func loadRestoreCommitJournal(
        at url: URL, jobID: UUID, repositoryID: UUID, generationID: UUID
    ) throws -> RestoreCommitJournal? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let journal: RestoreCommitJournal
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            journal = try decoder.decode(RestoreCommitJournal.self, from: data)
        } catch {
            throw CodeTimeError.restoreInterrupted("恢复提交日志损坏：\(url.path)（\(error.localizedDescription)）")
        }
        guard journal.jobID == jobID,
              journal.repositoryID == repositoryID,
              journal.generationID == generationID else {
            throw CodeTimeError.restoreInterrupted("恢复提交日志与任务身份不一致：\(url.path)")
        }
        return journal
    }

    static func writeRestoreCommitJournal(_ journal: RestoreCommitJournal, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(journal).write(to: url, options: .atomic)
    }

    /// CT-102: the restore commit position. Pure — no filesystem access — so the
    /// whole crash matrix is unit-testable.
    enum RestoreCommitPosition: Equatable, Sendable {
        /// Staging must be (re)created and the repository downloaded.
        case download
        /// Staging exists with a `prepared` journal: verify and move.
        case resumeCommit
        /// The repository in place IS the restored data; finish metadata only.
        case alreadyCommitted
        /// A non-empty repository exists that we cannot prove is ours.
        case blockedDestination
    }

    static func restoreCommitPosition(
        journal: RestoreCommitJournal?,
        stagingExists: Bool,
        repositoryExists: Bool,
        repositoryHasMarker: Bool,
        jobState: RestoreJobState
    ) -> RestoreCommitPosition {
        if stagingExists {
            // A non-empty repository next to a live staging directory is a
            // conflict we must not resolve by deleting either side.
            return repositoryExists && repositoryHasMarker && journal?.phase == .replaced
                ? .alreadyCommitted
                : .resumeCommit
        }
        guard repositoryExists else {
            // Nothing on disk: a fresh download (the caller creates staging).
            return .download
        }
        guard repositoryHasMarker else {
            // A non-repository directory occupies the slot — never overwrite it.
            return .blockedDestination
        }
        // The move happened iff the journal recorded it, or the job was persisted
        // as committing/verifying (legacy rows from before the journal existed).
        let journalProvesMove = journal?.phase == .prepared || journal?.phase == .replaced
        let stateProvesMove = jobState == .committing || jobState == .verifying
        return (journalProvesMove || stateProvesMove) ? .alreadyCommitted : .blockedDestination
    }

    /// Cross-process lock with a timeout. Async on purpose (P2-10): the previous
    /// `Thread.sleep` loop ran ON the service actor and froze every other call in
    /// the process for up to the timeout.
    static func acquireFileLock(_ lock: RepositoryLock, timeout: TimeInterval) async -> Bool {
        if lock.tryAcquire() { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return false
            }
            if Task.isCancelled { return false }
            if lock.tryAcquire() { return true }
        }
        return false
    }

    /// Downloads into a sibling staging directory, verifies every copied file, then
    /// switches it into place with a single rename.
    ///
    /// CT-102 crash protocol (journal first, staging second):
    ///   prepared  → staging verified, `repo` not yet replaced
    ///   replaced  → `repo` replaced, metadata/DB completion pending
    /// Re-entry reads the journal BEFORE any staging directory is created, so a
    /// crash after the move is completed instead of being blocked by a
    /// re-created empty staging directory.
    public func recoverFromCloud(
        candidate: RecoveryCandidate,
        storageRoot: URL,
        recoveryKeyText: String,
        resuming jobID: UUID? = nil,
        progress: (@Sendable (CloudRestoreJob) -> Void)? = nil
    ) async throws -> CloudRecoveryResult {
        guard candidate.isRestorable, let generationID = candidate.latestGenerationID else {
            throw CodeTimeError.cloudPublishIncomplete(candidate.blockedReason ?? "候选版本不可恢复")
        }
        try beginWorkClaim()
        defer { endWorkClaim() }
        let key = try RecoveryKey.parse(recoveryKeyText)
        // Do not gate recovery on stale snapshot rows. A database can retain
        // metadata after its Kopia repository is lost; the repository slot below
        // is the authoritative check.
        let recovered = try await CloudMirrorStore.recover(
            storageRoot: storageRoot,
            recoveryKey: key,
            repositoryID: candidate.repositoryID,
            deviceID: candidate.deviceID
        )
        guard recovered.repositoryID == candidate.repositoryID,
              recovered.deviceID == candidate.deviceID else {
            throw CodeTimeError.restoreSourceUnavailable("恢复凭据与所选设备不一致")
        }
        let repositoryRoot = paths.repositories.appendingPathComponent(recovered.repositoryID.uuidString, isDirectory: true)
        let repositoryURL = repositoryRoot.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repositoryRoot, withIntermediateDirectories: true)
        // CT-107/108: no level of the restore path may be a symlink.
        try SafePath.assertRealDirectoryNotSymlink(paths.repositories.path)
        try SafePath.assertRealDirectoryNotSymlink(repositoryRoot.path)

        // CT-104: one restore per repository. The job lease protects a single job;
        // different jobs (different generations) target the same `repo` directory,
        // so a repository-level flock covers staging, commit, metadata and the
        // final verification.
        // NOTE: the SAME lock file is used by the Kopia engine itself, and flock is
        // not reentrant across descriptors — this lock is therefore released before
        // any engine call (see the verification block below).
        var repositoryLock: RepositoryLock? = RepositoryLock(
            path: repositoryRoot.appendingPathComponent("repository.lock").path
        )
        guard let acquiredLock = repositoryLock, await Self.acquireFileLock(acquiredLock, timeout: 120) else {
            throw CodeTimeError.repositoryUnavailable(
                "仓库 \(recovered.repositoryID.uuidString.prefix(8)) 正被另一个恢复任务使用"
            )
        }
        defer { repositoryLock?.release() }

        let repositoryExists = FileManager.default.fileExists(atPath: repositoryURL.path)
        let repositoryContents: [String]
        if repositoryExists {
            try SafePath.assertRealDirectoryNotSymlink(repositoryURL.path)
            repositoryContents = try FileManager.default.contentsOfDirectory(atPath: repositoryURL.path)
        } else {
            repositoryContents = []
        }
        let repositoryHasMarker = repositoryContents.contains {
            $0 == "kopia.repository.f" || $0 == "kopia.repository" || $0 == ".shards"
        }

        var job: CloudRestoreJob
        let resumable: CloudRestoreJob?
        if let jobID {
            resumable = try await database.cloudRestoreJob(id: jobID)
        } else {
            resumable = try await database.resumableCloudRestore(
                repositoryID: recovered.repositoryID,
                generationID: generationID
            )
        }
        let isFreshJob = !(resumable?.state.isResumable ?? false)
        if let existing = resumable, existing.state.isResumable {
            // CT-074: Validate full identity binding before reusing a stale job.
            guard existing.repositoryID == recovered.repositoryID else {
                throw CodeTimeError.restoreSourceUnavailable(
                    "恢复任务 \(existing.id) 属于仓库 \(existing.repositoryID)，与目标 \(recovered.repositoryID) 不匹配"
                )
            }
            guard existing.generationID == generationID else {
                throw CodeTimeError.restoreSourceUnavailable(
                    "恢复任务 \(existing.id) 属于 Generation \(existing.generationID)，与目标 \(generationID) 不匹配"
                )
            }
            guard existing.sourceDeviceID == recovered.deviceID else {
                throw CodeTimeError.restoreSourceUnavailable(
                    "恢复任务 \(existing.id) 来自设备 \(existing.sourceDeviceID)，与目标 \(recovered.deviceID) 不匹配"
                )
            }
            // CT-086: direct child of the repository root, standardized AND resolved.
            _ = try SafePath.containedDirectChild(existing.stagingPath, within: repositoryRoot)
            job = existing
            // CT-086 §3.1(8/9): staging is derived from repository + job ID. Legacy
            // `restore-<8hex>` rows are reconciled to the derived name once.
            let derived = SafePath.stagingURL(
                in: repositoryRoot,
                repositoryID: recovered.repositoryID,
                jobID: existing.id
            )
            if job.stagingPath != derived.path {
                let legacyExists = FileManager.default.fileExists(atPath: job.stagingPath)
                let derivedExists = FileManager.default.fileExists(atPath: derived.path)
                if legacyExists && !derivedExists {
                    try SafePath.assertRealDirectoryNotSymlink(job.stagingPath)
                    try FileManager.default.moveItem(
                        at: URL(fileURLWithPath: job.stagingPath, isDirectory: true),
                        to: derived
                    )
                } else if legacyExists && derivedExists {
                    throw CodeTimeError.restoreInterrupted(
                        "恢复暂存目录与派生目录同时存在，请手动处理 \(repositoryRoot.path)"
                    )
                }
                job.stagingPath = derived.path
            }
        } else {
            // CT-086: fresh jobs derive the staging path from IDs only.
            let fresh = CloudRestoreJob(
                repositoryID: recovered.repositoryID,
                generationID: generationID,
                sourceDeviceID: recovered.deviceID,
                state: .preparing,
                stagingPath: ""
            )
            job = fresh
            job.stagingPath = SafePath.stagingURL(
                in: repositoryRoot,
                repositoryID: fresh.repositoryID,
                jobID: fresh.id
            ).path
        }

        // CT-102: read the journal BEFORE creating or inspecting staging.
        let journalURL = Self.restoreCommitJournalURL(repositoryRoot: repositoryRoot, jobID: job.id)
        var journal = try Self.loadRestoreCommitJournal(
            at: journalURL,
            jobID: job.id,
            repositoryID: recovered.repositoryID,
            generationID: generationID
        )

        let stagingExists = FileManager.default.fileExists(atPath: job.stagingPath)
        if stagingExists {
            _ = try Self.validateRestoreStaging(job.stagingPath, repositoryRoot: repositoryRoot)
        }
        // A journal that describes a different staging directory is not ours.
        if let loaded = journal, loaded.stagingPath != job.stagingPath,
           !(loaded.phase == .replaced && !stagingExists) {
            journal = nil
        }

        // CT-102: the crash position is decided by the JOURNAL + the on-disk
        // truth, NEVER by re-creating staging first. See restoreCommitPosition.
        let position = Self.restoreCommitPosition(
            journal: journal,
            stagingExists: stagingExists,
            repositoryExists: repositoryExists,
            repositoryHasMarker: repositoryHasMarker,
            jobState: job.state
        )
        let adoptingMovedRepository = position == .alreadyCommitted
        switch position {
        case .alreadyCommitted:
            break
        case .download:
            try FileManager.default.createDirectory(
                atPath: job.stagingPath,
                withIntermediateDirectories: true
            )
            try SafePath.assertRealDirectoryNotSymlink(job.stagingPath)
        case .resumeCommit:
            // P2-12: staging next to a non-empty repository is not resolvable by
            // retrying — surface it as a blocked destination instead of looping.
            if repositoryExists, !repositoryContents.isEmpty {
                throw CodeTimeError.destinationExists(repositoryURL.path)
            }
        case .blockedDestination:
            throw CodeTimeError.destinationExists(repositoryURL.path)
        }

        // CT-103: claim the lease only after the read-only preflight, and persist
        // the job row before the claim (a fresh row is ours alone; a resumed row
        // is written owner-checked after the claim).
        job.updatedAt = Date()
        if isFreshJob {
            job.state = .preparing
            job.retryCount = 0
        } else if adoptingMovedRepository {
            job.state = .committing
        } else if job.state == .committing {
            // P2-5: `committing → preparing` is illegal. When the journal proves
            // the move did NOT happen, the job re-enters at `verifying` (the
            // staging content is re-checked before the move).
            job.state = .verifying
            job.retryCount += 1
        } else {
            job.state = .preparing
            job.retryCount += 1
        }
        assert(
            RestoreStateMachine.allows(job.state, job.state),
            "restore state write must be a legal state"
        )
        job.lastError = nil
        if isFreshJob {
            try await database.upsertCloudRestoreJob(job)
        }
        let owner = ProcessIdentity.current(isAgent: Self.isAgentProcess)
        let restoreLeaseDuration: TimeInterval = 90
        guard try await database.claimCloudRestoreJob(
            id: job.id,
            owner: owner,
            expiresAt: Date().addingTimeInterval(restoreLeaseDuration)
        ) != nil else {
            throw CodeTimeError.leaseConflict(owner: "另一个恢复任务")
        }
        // P2-3: if this first write fails, the lease must not leak — a live
        // owner's lease is not reclaimable and would block an immediate retry.
        do {
            _ = try await database.upsertCloudRestoreJob(job, owner: owner)
        } catch {
            do {
                try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
            } catch {
                await logger.error("首次状态写入失败后释放租约失败：\(error.localizedDescription)")
            }
            throw error
        }

        // CT-101: registered so a shutdown can stop this job and wait for it.
        let cancelFlag = CancellationFlag()
        registerWork(
            ActiveWorkInfo(id: job.id, kind: .cloudRestore, projectID: nil, startedAt: Date()),
            cancel: { cancelFlag.cancel() }
        )
        defer { unregisterWork(job.id) }

        let restoreLeaseState = LeaseState()
        let restoreHeartbeat = Task { [database, logger] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                if Task.isCancelled { return }
                do {
                    let renewed = try await database.renewCloudRestoreLease(
                        id: job.id,
                        owner: owner,
                        expiresAt: Date().addingTimeInterval(restoreLeaseDuration)
                    )
                    if !renewed {
                        restoreLeaseState.markLost()
                        await logger.error("恢复任务租约已丢失，正在停止当前任务")
                        return
                    }
                } catch {
                    await logger.warning("恢复任务心跳写入失败：\(error.localizedDescription)")
                }
            }
        }
        defer { restoreHeartbeat.cancel() }
        progress?(job)
        let started = Date()
        let restoreJobID = job.id
        let staging = URL(fileURLWithPath: job.stagingPath, isDirectory: true)

        func writeJournal(_ phase: RestoreCommitJournal.Phase) throws {
            var updated = journal ?? RestoreCommitJournal(
                jobID: job.id,
                repositoryID: recovered.repositoryID,
                generationID: generationID,
                stagingPath: job.stagingPath,
                repositoryURL: repositoryURL.path,
                phase: phase,
                updatedAt: Date()
            )
            updated.phase = phase
            updated.stagingPath = job.stagingPath
            updated.updatedAt = Date()
            try Self.writeRestoreCommitJournal(updated, to: journalURL)
            journal = updated
        }

        // Used for the download and for the generation/snapshot checks after the
        // commit. Constructing it has no side effects.
        let store = CloudMirrorStore(configuration: .init(
            storageRoot: storageRoot,
            repositoryID: recovered.repositoryID,
            repositoryURL: staging,
            deviceID: recovered.deviceID,
            masterKeyProvider: StaticMasterKey(key: key),
            passwordProvider: StaticPassword(password: recovered.repositoryPassword),
            uploadTracker: NoopUploadTracker(),
            coordinatedIO: true
        ))

        do {
            if !adoptingMovedRepository {
                job.state = .downloading
                job.updatedAt = Date()
                _ = try await database.upsertCloudRestoreJob(job, owner: owner)

                try await store.restoreRepository(
                    generationId: generationID,
                    destination: staging,
                    allowResume: true
                ) { [weak self] update in
                    guard let self else { return }
                    await self.recordCloudRestoreProgress(
                        jobID: restoreJobID,
                        owner: owner,
                        update: update,
                        progress: progress
                    )
                }

                // Progress callbacks persisted the counters; merge them back so the
                // report reflects what was actually verified, not the initial zeros.
                if let persisted = try await database.cloudRestoreJob(id: restoreJobID) {
                    job.totalFiles = persisted.totalFiles
                    job.completedFiles = persisted.completedFiles
                    job.totalBytes = persisted.totalBytes
                    job.completedBytes = persisted.completedBytes
                }
                job.state = .verifying
                job.updatedAt = Date()
                _ = try await database.upsertCloudRestoreJob(job, owner: owner)
                progress?(job)

                let stagedContents = try FileManager.default.contentsOfDirectory(atPath: staging.path)
                guard stagedContents.contains("kopia.repository.f")
                    || stagedContents.contains("kopia.repository")
                    || stagedContents.contains(".shards") else {
                    throw CodeTimeError.restoreVerificationFailed("恢复目录缺少 Kopia 仓库标记文件")
                }

                // CT-102: persist `prepared` BEFORE the destructive step so a crash
                // in the middle of the move is explainable on the next launch.
                try writeJournal(.prepared)

                // CT-087: never commit a job whose lease was taken over.
                guard !restoreLeaseState.isLost else {
                    throw CodeTimeError.leaseConflict(owner: "恢复任务租约已丢失")
                }
                try cancelFlag.check()

                job.state = .committing
                job.updatedAt = Date()
                _ = try await database.upsertCloudRestoreJob(job, owner: owner)
                progress?(job)

                if FileManager.default.fileExists(atPath: repositoryURL.path) {
                    try SafePath.assertRealDirectoryNotSymlink(repositoryURL.path)
                    let contents = try FileManager.default.contentsOfDirectory(atPath: repositoryURL.path)
                    guard contents.isEmpty else {
                        throw CodeTimeError.destinationExists(repositoryURL.path)
                    }
                    try FileManager.default.removeItem(at: repositoryURL)
                }
                try FileManager.default.moveItem(at: staging, to: repositoryURL)
                try writeJournal(.replaced)
            } else {
                // A crash after the move: the repository in place IS the restored
                // data. Record the explicit position and continue with metadata.
                if journal == nil {
                    try writeJournal(.replaced)
                } else if journal?.phase == .prepared {
                    try writeJournal(.replaced)
                }
                job.state = .committing
                job.updatedAt = Date()
                _ = try await database.upsertCloudRestoreJob(job, owner: owner)
                progress?(job)
            }

            // Secrets and the repository record are part of the commit. Re-running
            // them is idempotent, so a crash here is recoverable.
            try keychain.installSecrets(masterKey: key, repositoryPassword: recovered.repositoryPassword)
            let record = RepositoryRecord(
                id: recovered.repositoryID,
                path: repositoryURL.path,
                configPath: repositoryRoot.appendingPathComponent("kopia.config").path
            )
            try await database.setCodable(record, forKey: Keys.repository)
            try await database.upsertRepository(record)
            self.repository = record
            rebuildEngine()
        } catch {
            let cancelled = Self.isCancellation(error)
            let permanent = RetryPolicy.classify(error).isPermanent && !cancelled
            job.state = job.state == .committing
                ? .committing
                : (cancelled ? .interrupted : (permanent ? .permanentlyFailed : .retryableFailed))
            job.lastError = error.localizedDescription
            job.updatedAt = Date()
            _ = try? await database.upsertCloudRestoreJob(job, owner: owner)
            // CT-103: every failure exit releases the lease — a still-running
            // process must not block an immediate user retry.
            do {
                try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
            } catch {
                await logger.error("恢复失败后释放租约失败（租约过期后自动回收）：\(error.localizedDescription)")
            }
            progress?(job)
            throw error
        }

        // CT-104: the commit window is over. Release the repository lock BEFORE
        // the engine-based verification, which acquires the same file itself.
        repositoryLock?.release()
        repositoryLock = nil

        var repositoryCheck = false
        var snapshotCheck = false
        var sources: [String] = []
        let checkDetails = "已从云端恢复仓库并重建 Kopia 仓库"
        do {
            let engine = try await currentEngine()
            try await engine.ensureRepository()
            repositoryCheck = true
            sources = try await engine.snapshotSourcePaths()
            let expected = try await store.listGenerations(repositoryId: recovered.repositoryID)
                .first(where: { $0.id == generationID })?.snapshotIDs ?? []
            let actual = try await engine.snapshotIdentifiers()
            // A valid repository must contain every snapshot named by the
            // generation manifest. "The command did not throw" is not a check.
            snapshotCheck = !expected.isEmpty && Set(expected).isSubset(of: actual)
        } catch {
            do {
                let engine = try await currentEngine()
                try await engine.markRecoveryFailed(reason: error.localizedDescription)
            } catch {
                await logger.error("无法记录仓库恢复失败状态：\(error.localizedDescription)")
            }
            job.state = .retryableFailed
            job.lastError = "仓库恢复后校验失败：\(error.localizedDescription)"
            job.updatedAt = Date()
            _ = try? await database.upsertCloudRestoreJob(job, owner: owner)
            do {
                try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
            } catch {
                await logger.error("恢复校验失败后释放租约失败：\(error.localizedDescription)")
            }
            throw CodeTimeError.restoreVerificationFailed(job.lastError ?? error.localizedDescription)
        }

        let report = RestoreReport(
            repositoryID: recovered.repositoryID,
            sourceGenerationID: generationID,
            totalObjects: job.totalFiles,
            verifiedObjects: job.completedFiles,
            failedObjects: [],
            totalBytes: job.totalBytes,
            duration: Date().timeIntervalSince(started),
            repositoryCheck: repositoryCheck,
            snapshotCheck: snapshotCheck,
            snapshotCount: sources.count,
            result: (repositoryCheck && snapshotCheck) ? .passed : .failed,
            details: checkDetails
        )
        guard report.isSuccessful else {
            job.state = .retryableFailed
            job.lastError = "恢复后校验未通过"
            job.updatedAt = Date()
            _ = try? await database.upsertCloudRestoreJob(job, owner: owner)
            do {
                try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
            } catch {
                await logger.error("恢复校验未通过后释放租约失败：\(error.localizedDescription)")
            }
            throw CodeTimeError.restoreVerificationFailed(job.lastError ?? "恢复后校验未通过")
        }

        // CT-087: a stale worker must never claim completion after losing the lease.
        guard !restoreLeaseState.isLost else {
            do {
                try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
            } catch {
                await logger.error("提交完成前释放租约失败：\(error.localizedDescription)")
            }
            throw CodeTimeError.leaseConflict(owner: "恢复任务租约已丢失")
        }
        job.state = .completed
        job.updatedAt = Date()
        _ = try await database.upsertCloudRestoreJob(job, owner: owner)
        do {
            try await database.releaseCloudRestoreLease(id: job.id, owner: owner)
        } catch {
            await logger.error("恢复完成后释放租约失败：\(error.localizedDescription)")
        }
        progress?(job)
        // The commit journal is removed only after the database state is complete.
        try? FileManager.default.removeItem(at: journalURL)

        let verification = VerificationResult(
            generationID: generationID,
            level: .crossDeviceRestore,
            outcome: .passed,
            details: checkDetails,
            bytesChecked: job.completedBytes
        )
        try await database.insertVerification(verification)
        try await recordActivity(ActivityEvent(
            kind: .restore,
            level: .success,
            message: "已从 iCloud 恢复备份仓库",
            details: "校验 \(report.verifiedObjects) 个对象，发现 \(sources.count) 个历史项目路径"
        ))
        // CT-139: after a successful recovery, persist the recovered project roots
        // so a later device also sees the project list before downloading.
        if !sources.isEmpty {
            do {
                try await store.recordProjectPaths(sources)
            } catch {
                await logger.warning("记录恢复后的项目路径失败：\(error.localizedDescription)")
            }
        }
        try await database.setCodable(true, forKey: Keys.cloudRecoveryAttempted)
        return CloudRecoveryResult(
            repositoryID: recovered.repositoryID,
            generationID: generationID,
            sourcePaths: sources,
            repositoryURL: repositoryURL,
            restoreJobID: job.id,
            report: report
        )
    }

    private func recordCloudRestoreProgress(
        jobID: UUID,
        owner: ProcessIdentity,
        update: CloudMirrorStore.RestoreProgress,
        progress: (@Sendable (CloudRestoreJob) -> Void)?
    ) async {
        do {
            guard var job = try await database.cloudRestoreJob(id: jobID) else { return }
            job.state = .downloading
            job.totalFiles = update.totalFiles
            job.completedFiles = update.completedFiles
            job.totalBytes = update.totalBytes
            job.completedBytes = update.completedBytes
            job.currentObject = update.currentPath
            job.updatedAt = Date()
            // Owner-checked: a stale worker whose lease was taken over must not
            // keep writing progress over the new owner's row.
            _ = try await database.upsertCloudRestoreJob(job, owner: owner)
            progress?(job)
        } catch {
            await logger.warning("云端恢复进度写入失败：\(error.localizedDescription)")
        }
    }

    /// How long an unreferenced staging directory survives before the janitor
    /// reclaims it (P2-9). Re-downloading is always possible.
    static let abandonedStagingLifetime: TimeInterval = 30 * 86_400

    /// Reclaims abandoned cloud-restore staging directories. A `restore-*`
    /// directory is only removed when it is a validated direct child of a
    /// repository root, no resumable job references it, and no commit journal
    /// exists that may still need it. Everything else is kept — 宁可保留.
    private func reclaimAbandonedRestoreStaging() async {
        let fm = FileManager.default
        do {
            let repositoryDirs = try fm.contentsOfDirectory(
                at: paths.repositories, includingPropertiesForKeys: [.isDirectoryKey]
            )
            let jobs = try await database.cloudRestoreJobs(limit: 200)
            // Standardize both sides: a symlinked prefix (/tmp vs /private/tmp)
            // must not make a live staging path look abandoned.
            // CT-103: any job that may still resume preserves its staging — that
            // includes retryable failures, whose verified objects are the only
            // copy of the downloaded data.
            let liveStaging = Set(
                jobs.filter(\.state.preservesStaging)
                    .map { URL(fileURLWithPath: $0.stagingPath).standardizedFileURL.path }
            )
            for repositoryDir in repositoryDirs {
                guard (try? repositoryDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                    continue
                }
                // CT-108: the repository directory itself must be a real direct
                // child of the repositories root — a symlinked repository dir
                // would make every containment check below meaningless.
                do {
                    try SafePath.assertRealDirectoryNotSymlink(repositoryDir.path)
                    _ = try SafePath.containedDirectChild(repositoryDir.path, within: paths.repositories)
                } catch {
                    await logger.warning("跳过可疑仓库目录（\(repositoryDir.lastPathComponent)）：\(error.localizedDescription)")
                    continue
                }
                let children = (try? fm.contentsOfDirectory(
                    at: repositoryDir, includingPropertiesForKeys: nil
                )) ?? []
                // P2-9: a commit journal only protects ITS OWN staging directory.
                // Treating any journal as "skip the whole repository" let one
                // failed restore freeze staging cleanup forever.
                let journalJobPrefixes: Set<String> = Set(children.compactMap { url -> String? in
                    let name = url.lastPathComponent
                    guard name.hasPrefix("restore-commit-"), name.hasSuffix(".json") else { return nil }
                    return String(name.dropFirst("restore-commit-".count).dropLast(".json".count))
                })
                for child in children where SafePath.isStagingName(child.lastPathComponent) {
                    let childStandardized = child.standardizedFileURL.path
                    guard liveStaging.contains(childStandardized) == false else { continue }
                    // A journal whose job prefix matches this staging name owns it.
                    let ownedByJournal = journalJobPrefixes.contains { prefix in
                        child.lastPathComponent.contains(prefix)
                    }
                    if ownedByJournal { continue }
                    // Retryable staging is preserved, but not forever: after the
                    // expiry it is reclaimed (the data is re-downloadable).
                    let age = (try? URL(fileURLWithPath: childStandardized)
                        .resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate.map { Date().timeIntervalSince($0) }) ?? nil
                    let expired = (age ?? 0) > Self.abandonedStagingLifetime
                    let referencedByResumableJob = !liveStaging.isEmpty
                    if referencedByResumableJob && !expired { continue }
                    do {
                        // Never recurse into an unvalidated path. Staging dirs
                        // are direct children of THIS repository dir, not of the
                        // repositories root.
                        try SafePath.assertRealDirectoryNotSymlink(child.path)
                        try SafePath.containedDirectChild(child.path, within: repositoryDir)
                        try fm.removeItem(at: child)
                        await logger.warning("已回收遗留恢复暂存目录：\(child.lastPathComponent)")
                    } catch {
                        await logger.warning("遗留暂存目录保留（\(child.lastPathComponent)）：\(error.localizedDescription)")
                    }
                }
            }
        } catch {
            await logger.warning("恢复暂存目录回收扫描失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Dashboard

    public func dashboard() async throws -> DashboardState {
        let settings = try await currentSettings()
        let projects = try await database.projects()
        let snapshots = try await database.snapshots(limit: 300)
        let count = try await database.snapshotCount()
        let activity = try await database.activities(limit: 80)
        let cloud: CloudStorageSummary?
        do {
            cloud = try await cloudSummary()
        } catch {
            await logger.warning("云端概览读取失败，面板暂不显示云端数据：\(error.localizedDescription)")
            cloud = nil
        }
        let lastBackup = projects.compactMap(\.lastBackupAt).max()
        let diagnostics = await self.diagnostics(settings: settings)
        return DashboardState(
            projects: projects,
            snapshots: snapshots,
            snapshotCount: count,
            activity: activity,
            cloudSummary: cloud,
            settings: settings,
            lastBackupAt: lastBackup,
            diagnostics: diagnostics
        )
    }

    public func activity(limit: Int = 200) async throws -> [ActivityEvent] {
        try await database.activities(limit: limit)
    }

    private static func scanDirectoryBytes(
        _ url: URL,
        cancellation: CloudProviderIO.CancellationToken
    ) -> Int64? {
        let fm = FileManager.default
        var enumerationFailed = false
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                enumerationFailed = true
                return false
            }
        ) else {
            return fm.fileExists(atPath: url.path) ? nil : 0
        }
        var total: Int64 = 0
        var visited = 0
        while let file = enumerator.nextObject() as? URL {
            visited += 1
            if visited & 0xFF == 0, cancellation.isCancelled { return nil }
            var info = stat()
            let status = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else {
                    errno = EINVAL
                    return -1
                }
                return lstat(path, &info)
            }
            if status != 0 {
                if errno == ENOENT { continue }
                return nil
            }
            if (info.st_mode & S_IFMT) == S_IFREG {
                total += Int64(info.st_size)
            }
        }
        if enumerationFailed || cancellation.isCancelled { return nil }
        return total
    }

    private static func scanRepositoryUsage(
        _ root: URL,
        cancellation: CloudProviderIO.CancellationToken
    ) -> Int64? {
        let fm = FileManager.default
        var scanFailed = false
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                scanFailed = true
                return false
            }
        ) else {
            return nil
        }
        var total: Int64 = 0
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > 200_000 { return nil }
            if visited & 0xFF == 0, cancellation.isCancelled { return nil }
            var info = stat()
            let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else {
                    errno = EINVAL
                    return -1
                }
                return lstat(path, &info)
            }
            guard status == 0 else {
                // A single unreadable entry makes the total unknown — fail closed.
                return nil
            }
            if (info.st_mode & S_IFMT) == S_IFDIR { continue }
            total += Int64(info.st_size)
        }
        if scanFailed || cancellation.isCancelled { return nil }
        return total
    }

    private enum DiagnosticOutcome<Value: Sendable>: Sendable {
        case success(Value)
        case failure(String)
    }

    private static func withDiagnosticTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async -> DiagnosticOutcome<T> {
        let clamped = max(0.05, seconds)
        return await withTaskGroup(of: DiagnosticOutcome<T>.self) { group in
            group.addTask {
                do {
                    return .success(try await operation())
                } catch {
                    return .failure(error.localizedDescription)
                }
            }
            group.addTask {
                do {
                    try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                    return .failure(
                        CloudProviderIOError.timedOut(seconds: clamped).localizedDescription
                    )
                } catch {
                    return .failure(CancellationError().localizedDescription)
                }
            }
            let result = await group.next()
                ?? .failure(CancellationError().localizedDescription)
            group.cancelAll()
            return result
        }
    }

    public func diagnostics(settings: AppSettings) async -> DiagnosticsReport {
        var checks: [(String, Bool, String)] = []
        let now = Date()
        let runtimeFingerprint = settings.engineMode == .cloudFirst
            ? try? await ensureV3Runtime(settings: settings)
            : nil
        var resolvedV3Root: (root: URL, coordinated: Bool, iCloudRoot: URL?)?
        var cloudResolutionFailure: String?

        if settings.engineMode == .cloudFirst {
            if let root = v3StoreRootCache,
               v3StoreCache != nil,
               runtimeFingerprint != nil {
                resolvedV3Root = (
                    root,
                    v3StoreCoordinatedCache ?? settings.iCloudEnabled,
                    settings.iCloudEnabled ? root.deletingLastPathComponent() : nil
                )
            } else if let failedAt = diagnosticCloudRootFailureAt,
                      now.timeIntervalSince(failedAt) < 60 {
                cloudResolutionFailure = "最近一次云端位置检测超时，稍后自动重试"
            } else {
                switch await Self.withDiagnosticTimeout(5, { [self] in
                    try await self.resolveCloudRoot(settings: settings)
                }) {
                case .success(let location):
                    diagnosticCloudRootFailureAt = nil
                    if let location {
                        resolvedV3Root = (
                            location.root.appendingPathComponent(
                                CloudFormatV3.folderName,
                                isDirectory: true
                            ),
                            location.coordinated,
                            settings.iCloudEnabled ? location.root : nil
                        )
                    }
                case .failure(let detail):
                    diagnosticCloudRootFailureAt = Date()
                    cloudResolutionFailure = detail
                }
            }

            if let resolvedV3Root {
                let root = resolvedV3Root.root
                let format = root.appendingPathComponent(CloudFormatV3.formatFile)
                if let cached = diagnosticFormatCache,
                   cached.root == root.path,
                   now.timeIntervalSince(cached.date) < 60 {
                    checks.append(("v3 云端格式", cached.exists, root.path))
                } else {
                    let lane: CloudProviderIO.Lane = resolvedV3Root.coordinated
                        ? .providerMetadata
                        : .localFilesystem
                    do {
                        let exists = try await CloudProviderIO.run(
                            lane: lane,
                            timeout: 5
                        ) {
                            FileManager.default.fileExists(atPath: format.path)
                        }
                        diagnosticFormatCache = (root.path, Date(), exists)
                        checks.append(("v3 云端格式", exists, root.path))
                    } catch {
                        checks.append((
                            "v3 云端格式",
                            false,
                            "无法检测云端格式：\(error.localizedDescription)"
                        ))
                    }
                }
            } else if let cloudResolutionFailure {
                checks.append((
                    "v3 云端格式",
                    false,
                    "云端位置检测失败：\(cloudResolutionFailure)"
                ))
            } else {
                checks.append(("v3 云端格式", false, "云端位置不可用（尚未配置 iCloud 或本地镜像）"))
            }

            let measuredSpool: Int64?
            let spoolPending = paths.spoolPending
            do {
                measuredSpool = try await CloudProviderIO.runCancellable(
                    lane: .localFilesystem,
                    timeout: 5
                ) { token in
                    Self.scanDirectoryBytes(spoolPending, cancellation: token)
                }
            } catch {
                measuredSpool = nil
            }
            if let measuredSpool {
                diagnosticSpoolBytesFallback = measuredSpool
                checks.append((
                    "待上传数据",
                    true,
                    CodeTimeFormat.bytes(measuredSpool) + "（受保护，不随缓存清理）"
                ))
            } else if let fallback = diagnosticSpoolBytesFallback {
                checks.append((
                    "待上传数据",
                    true,
                    CodeTimeFormat.bytes(fallback) + "（受保护，上次测量）"
                ))
            } else {
                checks.append(("待上传数据", true, "暂不可用（受保护，不随缓存清理）"))
            }

            let cacheSize = (try? await database.cacheBytes()) ?? 0
            checks.append(("下载缓存", true, CodeTimeFormat.bytes(cacheSize)))
            let pendingCount = (try? await database.pendingUploadCount()) ?? 0
            let pendingBytes = (try? await database.pendingUploadBytes()) ?? 0
            checks.append((
                "待上传任务",
                true,
                "\(pendingCount) 个 · \(CodeTimeFormat.bytes(pendingBytes))"
            ))
            if let fingerprint = runtimeFingerprint {
                checks.append((
                    "运行配置",
                    true,
                    "\(fingerprint.storageMode)/\(fingerprint.engineMode) · 设备 "
                        + "\(fingerprint.deviceID.prefix(8))… · 缓存预算 "
                        + "\(CodeTimeFormat.bytes(fingerprint.cacheBudget))"
                ))
            }

            if resolvedV3Root == nil {
                checks.append(("GC 状态", false, "云端位置不可用，无法读取清理计划"))
            } else if let cached = diagnosticActiveEpochCache,
                      now.timeIntervalSince(cached.date) < 60 {
                checks.append((
                    "GC 状态",
                    cached.count == 0,
                    cached.count == 0
                        ? "没有未完成的清理计划"
                        : "\(cached.count) 个清理计划未完成"
                ))
            } else {
                switch await Self.withDiagnosticTimeout(5, { [self] in
                    try await self.currentV3Store().epochsStrict()
                }) {
                case .success(let epochs):
                    let activeCount = epochs.filter { !$0.isTerminal }.count
                    diagnosticActiveEpochCache = (Date(), activeCount)
                    checks.append((
                        "GC 状态",
                        activeCount == 0,
                        activeCount == 0
                            ? "没有未完成的清理计划"
                            : "\(activeCount) 个清理计划未完成"
                    ))
                case .failure(let detail):
                    checks.append(("GC 状态", false, "无法读取清理计划：\(detail)"))
                }
            }
        } else if let repository {
            let existence: (repository: Bool, config: Bool)?
            do {
                existence = try await CloudProviderIO.run(
                    lane: .localFilesystem,
                    timeout: 5
                ) {
                    (
                        FileManager.default.fileExists(atPath: repository.path),
                        FileManager.default.fileExists(atPath: repository.configPath)
                    )
                }
            } catch {
                existence = nil
            }
            if let existence {
                checks.append((
                    "备份仓库",
                    existence.repository,
                    existence.repository ? repository.path : "仓库目录不存在"
                ))
                checks.append((
                    "Kopia 配置",
                    existence.config,
                    existence.config ? "已连接" : "尚未连接"
                ))
            } else {
                checks.append(("备份仓库", false, "检测超时"))
                checks.append(("Kopia 配置", false, "检测超时"))
            }
        } else {
            checks.append(("备份仓库", false, "尚未初始化"))
        }

        do {
            let count = try await database.snapshotCount()
            checks.append(("任务数据库", true, "\(count) 个快照记录"))
        } catch {
            checks.append(("任务数据库", false, error.localizedDescription))
        }
        checks.append((
            "活动任务",
            true,
            registeredWork.isEmpty ? "无" : "\(registeredWork.count) 个正在执行"
        ))
        if let lastError = (try? await database.projects())?
            .compactMap(\.lastError)
            .first(where: { !$0.isEmpty }) {
            checks.append(("最近错误", false, lastError))
        } else {
            checks.append(("最近错误", true, "无"))
        }

        if settings.iCloudEnabled {
            if settings.engineMode == .cloudFirst {
                if let root = resolvedV3Root?.iCloudRoot {
                    checks.append(("iCloud 容器", true, root.path))
                } else if let failure = cloudResolutionFailure {
                    checks.append(("iCloud 容器", false, "检测失败：\(failure)"))
                } else {
                    checks.append(("iCloud 容器", false, "未找到 iCloud Documents 容器"))
                }
            } else {
                switch await Self.withDiagnosticTimeout(5, {
                    await CloudLocation.iCloudStorageRoot()
                }) {
                case .success(let root):
                    checks.append((
                        "iCloud 容器",
                        root != nil,
                        root?.path ?? "未找到 iCloud Documents 容器"
                    ))
                case .failure(let detail):
                    checks.append(("iCloud 容器", false, "检测超时：\(detail)"))
                }
            }
        } else if let mirror = settings.localMirrorPath, !mirror.isEmpty {
            do {
                let exists = try await CloudProviderIO.run(
                    lane: .localFilesystem,
                    timeout: 5
                ) {
                    FileManager.default.fileExists(atPath: mirror)
                }
                checks.append(("本地镜像", exists, mirror))
            } catch {
                checks.append(("本地镜像", false, "检测超时：\(mirror)"))
            }
        } else {
            checks.append(("云端镜像", true, "未启用（纯本地模式）"))
        }

        do {
            let key = try keychain.masterKey()
            checks.append(("恢复凭据", key.count == 32, "恢复密钥已保存于 Keychain"))
        } catch {
            checks.append(("恢复凭据", false, error.localizedDescription))
        }

        let capacity: (available: Int64?, failure: String?)
        let rootDirectory = paths.root
        if let cached = diagnosticDiskCapacityCache,
           now.timeIntervalSince(cached.date) < 60 {
            capacity = (cached.available, cached.failure)
        } else {
            do {
                let available = try await CloudProviderIO.run(
                    lane: .systemMetadata,
                    timeout: CloudProviderIO.defaultSystemMetadataTimeout
                ) {
                    try rootDirectory.resourceValues(
                        forKeys: [.volumeAvailableCapacityForImportantUsageKey]
                    ).volumeAvailableCapacityForImportantUsage
                }
                diagnosticDiskCapacityCache = (Date(), available, nil)
                capacity = (available, nil)
            } catch {
                diagnosticDiskCapacityCache = (Date(), nil, error.localizedDescription)
                capacity = (nil, error.localizedDescription)
            }
        }
        if let available = capacity.available {
            let ok = available > 500 * 1024 * 1024
            checks.append(("磁盘空间", ok, CodeTimeFormat.bytes(available) + " 可用"))
        } else if let failure = capacity.failure {
            checks.append(("磁盘空间", false, "无法读取可用空间：\(failure)"))
        } else {
            checks.append(("磁盘空间", false, "系统未提供可用空间"))
        }

        return DiagnosticsReport(checks: checks.map { (name: $0.0, passed: $0.1, detail: $0.2) })
    }

    private var usageCache: (date: Date, rootModifiedAt: Date, bytes: Int64)?
    private var usageScanInFlight: (id: UUID, rootModifiedAt: Date, task: Task<Int64?, Never>)?
    private var diagnosticSpoolBytesFallback: Int64?
    private var diagnosticFormatCache: (root: String, date: Date, exists: Bool)?
    private var diagnosticActiveEpochCache: (date: Date, count: Int)?
    private var diagnosticDiskCapacityCache: (date: Date, available: Int64?, failure: String?)?
    private var diagnosticCloudRootFailureAt: Date?

    // MARK: Active work registry (CT-101)

    /// A job that is currently executing a blocking filesystem/kopia operation.
    public struct ActiveWorkInfo: Sendable, Identifiable {
        public var id: UUID
        public var kind: ActiveWorkKind
        public var projectID: UUID?
        public var startedAt: Date
    }

    public enum ActiveWorkKind: String, Sendable {
        case backup
        case restore
        case cloudRestore
    }

    private struct RegisteredWork {
        let info: ActiveWorkInfo
        let cancel: @Sendable () -> Void
    }

    private var registeredWork: [UUID: RegisteredWork] = [:]
    /// Claims that have entered a blocking operation but have not registered a
    /// cancellable task yet (the claim happens before the job ID exists).
    /// Drain waits for this to reach zero, closing the register-after-claim gap.
    private var pendingWorkClaims = 0
    /// Set synchronously by `drainActiveWork`; every blocking entry point checks
    /// it BEFORE its first await.
    private var shuttingDown = false

    /// Synchronous gate: throws when a shutdown is in progress, so a job can
    /// never start between "drain decided" and the process exiting.
    func beginWorkClaim() throws {
        guard !shuttingDown else { throw CodeTimeError.cancelled }
        pendingWorkClaims += 1
    }

    func endWorkClaim() {
        pendingWorkClaims = max(0, pendingWorkClaims - 1)
    }

    public func beginShutdown() {
        shuttingDown = true
        v3PublishTask?.cancel()
        v3PublishTask = nil
        v3PublishTaskID = nil
        v3PublishRescheduleRequested = false
        v3IndexRetryTimer?.cancel()
        v3IndexRetryTimer = nil
        v3IndexRecovery?.cancel()
        stopProjectActivityMonitors()
    }

    public func cancelShutdown() {
        shuttingDown = false
    }

    func registerWork(_ info: ActiveWorkInfo, cancel: @escaping @Sendable () -> Void) {
        registeredWork[info.id] = RegisteredWork(info: info, cancel: cancel)
    }

    func unregisterWork(_ id: UUID) {
        registeredWork.removeValue(forKey: id)
    }

    public func activeWork() -> [ActiveWorkInfo] {
        registeredWork.values.map(\.info).sorted { $0.startedAt < $1.startedAt }
    }

    /// CT-101: cancels every in-flight job and waits until each one has released
    /// its locks and reaped its Kopia child. Returns the work that is STILL
    /// running after the timeout — a non-empty result means the caller must NOT
    /// release locks or exit (the migration then fails safely instead).
    public func drainActiveWork(timeout: TimeInterval = 30) async -> [ActiveWorkInfo] {
        shuttingDown = true
        defer { shuttingDown = false }
        let snapshot = registeredWork.values.map { $0.info }
        guard !snapshot.isEmpty || pendingWorkClaims > 0 else { return [] }
        await logger.warning("正在停止 \(snapshot.count) 个进行中的任务：\(snapshot.map(\.kind.rawValue).joined(separator: ", "))")
        for work in registeredWork.values {
            work.cancel()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // Both conditions are required: every job must have finished its own
            // cleanup (state persisted, repository lock released) AND every child
            // process must be provably reaped.
            if registeredWork.isEmpty,
               pendingWorkClaims == 0,
               ActiveChildProcesses.shared.livePIDs().isEmpty {
                return []
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return registeredWork.values.map(\.info)
    }

    /// Last-resort shutdown guard: hard-terminates any surviving Kopia child
    /// groups. Returns true only when every child is provably gone.
    @discardableResult
    public func terminateOrphanChildren(grace: TimeInterval = 3) -> Bool {
        ActiveChildProcesses.shared.terminateAll(grace: grace)
    }

    /// CT-096: bounded, fail-closed repository usage scan.
    /// - Hidden files ARE counted (the migration path counts them; both sides
    ///   must agree, and a Kopia repository keeps most data in plain names but
    ///   that is not guaranteed).
    /// - Any enumeration error aborts with `nil` (unknown) — a partial walk is
    ///   never reported as a smaller-but-valid total.
    /// - The cache is bound to the repositories root path, so a relocated data
    ///   directory can never serve another root's number.
    /// - Exceeding the entry cap returns `nil` instead of a truncated value.
    public func repositoryUsage() async -> Int64? {
        let root = paths.repositories
        // CT-096: the cache is bound to the repositories root AND its structural
        // change date — adding/removing repository entries invalidates the cache
        // immediately; deep file changes refresh via the TTL.
        let rootModifiedAt = ((try? FileManager.default.attributesOfItem(
            atPath: root.path
        )[.modificationDate]) as? Date) ?? Date()
        if let usageCache,
           Date().timeIntervalSince(usageCache.date) < 300,
           usageCache.rootModifiedAt == rootModifiedAt {
            return usageCache.bytes
        }
        let task: Task<Int64?, Never>
        let scanID: UUID
        if let inFlight = usageScanInFlight,
           inFlight.rootModifiedAt == rootModifiedAt {
            scanID = inFlight.id
            task = inFlight.task
        } else {
            scanID = UUID()
            task = Task.detached(priority: .utility) {
                do {
                    return try await CloudProviderIO.runCancellable(
                        lane: .localFilesystem,
                        timeout: 20
                    ) { token in
                        Self.scanRepositoryUsage(root, cancellation: token)
                    }
                } catch {
                    return nil
                }
            }
            usageScanInFlight = (scanID, rootModifiedAt, task)
        }

        let bytes = await task.value
        if usageScanInFlight?.id == scanID {
            usageScanInFlight = nil
        }
        if let bytes {
            usageCache = (Date(), rootModifiedAt, bytes)
        } else {
            usageCache = nil
        }
        return bytes
    }

    // MARK: - Helpers

    /// CT-101: runs a blocking engine call in its own task, registers it so a
    /// shutdown can cancel it, and propagates caller cancellation into it. The
    /// Kopia child is terminated and reaped before this returns or throws.
    func runRegisteredOperation<T: Sendable>(
        id: UUID,
        kind: ActiveWorkKind,
        projectID: UUID?,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task { try await operation() }
        registerWork(
            ActiveWorkInfo(id: id, kind: kind, projectID: projectID, startedAt: Date()),
            cancel: { task.cancel() }
        )
        defer { unregisterWork(id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// CT-101: both real CancellationError and the engine's cancellation error
    /// mean "asked to stop", not "failed".
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let code = error as? CodeTimeError {
            if case .cancelled = code { return true }
        }
        if let engineError = error as? CloudFirstEngineError {
            if case .cancelled = engineError { return true }
        }
        return false
    }

    private static var isAgentProcess: Bool {
        ProcessInfo.processInfo.environment["CODETIME_AGENT_MODE"] == "1"
    }

    private func finishJob(
        _ jobID: UUID,
        state: BackupJobState,
        errorMessage: String? = nil,
        owner: ProcessIdentity? = nil
    ) async throws {
        if let owner {
            try await database.finishJob(
                id: jobID,
                state: state,
                owner: owner,
                errorMessage: errorMessage
            )
            return
        }
        guard var job = try await database.job(id: jobID) else { return }
        job.state = state
        job.finishedAt = Date()
        job.errorMessage = errorMessage
        job.lease = nil
        if state == .succeeded {
            job.nextRetryAt = nil
            job.errorClass = nil
            job.attempt = 0
        }
        try await database.upsertJob(job)
    }

    private func withProject<T>(_ project: Project, _ body: (Project) async throws -> T) async throws -> T {
        var resolved = project
        var access: SecurityScopedAccess?
        if let bookmark = project.bookmark {
            do {
                let result = try SecurityScopedBookmarks.resolve(bookmark)
                resolved.rootPath = result.url.path
                access = SecurityScopedAccess(url: result.url)
                if result.isStale {
                    do {
                        let refreshed = try SecurityScopedBookmarks.makeBookmark(for: result.url)
                        resolved.bookmark = refreshed
                        _ = try await database.updateProjectConfig(id: project.id) { updated in
                            updated.bookmark = refreshed
                            updated.accessState = .granted
                        }
                    } catch {
                        await logger.warning("刷新项目书签失败：\(error.localizedDescription)")
                        try await database.updateProjectRuntime(id: project.id, accessState: .stale)
                    }
                }
            } catch {
                await logger.error("项目书签无法解析：\(error.localizedDescription)")
                try await database.updateProjectRuntime(id: project.id, accessState: .stale)
                throw CodeTimeError.unauthorized(project.rootPath)
            }
        } else {
            let url = URL(fileURLWithPath: project.rootPath)
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                try await database.updateProjectRuntime(id: project.id, accessState: .denied)
                throw CodeTimeError.unauthorized(project.rootPath)
            }
        }
        defer { access?.stop() }
        return try await body(resolved)
    }

    private static func safeTargetURL(projectRoot: String, relativePath: String) throws -> URL {
        let root = URL(fileURLWithPath: projectRoot).standardizedFileURL
        let target = root.appendingPathComponent(relativePath).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard target.path.hasPrefix(prefix) else {
            throw CodeTimeError.pathOutsideProject(relativePath)
        }
        let resolvedRoot = root.resolvingSymlinksInPath().path
        let resolvedTarget = target.resolvingSymlinksInPath().path
        let resolvedPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        guard resolvedTarget.hasPrefix(resolvedPrefix) else {
            throw CodeTimeError.pathOutsideProject(relativePath)
        }
        return target
    }

    private func recordActivity(_ event: ActivityEvent) async throws {
        try await database.appendActivity(event)
        switch event.level {
        case .error: await logger.error(event.message)
        case .warning: await logger.warning(event.message)
        default: await logger.info(event.message)
        }
        try? await database.trimActivities()
        notifyChange()
    }

    private func notifyChange() {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name("com.codetime.changed"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

/// CT-101: cooperative cancellation for long jobs that run in the caller's task
/// (cloud restore). Registered in the service's active-work table so a shutdown
/// can request the stop at the next phase boundary.
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func check() throws {
        if isCancelled { throw CodeTimeError.cancelled }
    }
}

private final class LeaseState: @unchecked Sendable {
    private let lock = NSLock()
    private var lost = false

    var isLost: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lost
    }

    func markLost() {
        lock.lock()
        lost = true
        lock.unlock()
    }
}
