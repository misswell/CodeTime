import SwiftUI
import AppKit
import UniformTypeIdentifiers
import SharedModels
import BackupEngine
import CodeTimeCore
import Diagnostics
import OnlineUpdate

enum SidebarSection: String, CaseIterable, Identifiable {
    case dashboard
    case projects
    case timeline
    case restores
    case activity
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "概览"
        case .projects: return "项目"
        case .timeline: return "时间机器"
        case .restores: return "恢复记录"
        case .activity: return "活动记录"
        case .settings: return "设置"
        }
    }

    var symbol: String {
        switch self {
        case .dashboard: return "square.grid.2x2"
        case .projects: return "folder"
        case .timeline: return "clock.arrow.circlepath"
        case .restores: return "arrow.down.doc"
        case .activity: return "list.bullet.rectangle"
        case .settings: return "gearshape"
        }
    }
}

enum AppPhase {
    case loading
    case ready
    case failed(String)
}

struct FilePreview: Identifiable {
    enum Kind {
        case text(String)
        case image(NSImage)
        case binary
        case tooLarge
        case error(String)
    }

    let id = UUID()
    var entry: FileEntry
    var snapshotID: String
    var kind: Kind
    var size: Int64
    var modifiedAt: Date?
    var isTruncated: Bool

    var lineCount: Int {
        if case .text(let value) = kind {
            return value.split(separator: "\n", omittingEmptySubsequences: false).count
        }
        return 0
    }
}

private enum FilePreviewReadError: LocalizedError {
    case timedOut

    var errorDescription: String? {
        "读取超时，iCloud 暂时未响应。请稍后重试。"
    }
}

struct Toast: Identifiable, Equatable {
    enum Style: Equatable {
        case success
        case warning
        case error
        case info
    }

    let id = UUID()
    var message: String
    var style: Style
}

/// Progress for work that can outlast a user's patience — the v2→v3 migration
/// uploads the whole legacy repository, which is gigabytes and can take hours on
/// a slow iCloud connection. Without this the window looked frozen.
struct OperationProgress: Equatable {
    var title: String
    var detail: String
    /// 0…1 when a total is known, nil for indeterminate work.
    var fraction: Double?
    var startedAt: Date
}

/// The outcome of the last migration attempt, kept until the user acts on it.
///
/// A toast disappears after 3.5 seconds. For work that can run for hours, and
/// that can also fail in five seconds, that is not enough to tell the user
/// whether it succeeded: they look back at the window and the spinner is simply
/// gone. The card shows this instead, so the answer stays on screen.
struct MigrationOutcome: Equatable {
    enum Kind: Equatable {
        case running
        case succeeded
        case failed
        case cancelled
    }

    var kind: Kind
    var title: String
    var detail: String
    var finishedAt: Date
}

struct RestoreContext: Identifiable {
    let id = UUID()
    var project: Project
    var snapshotID: String
    var snapshotDate: Date
    var relativePath: String?
    var entryName: String
    var isDirectory: Bool
}

struct DiffContext: Identifiable {
    let id = UUID()
    var projectID: UUID
    var from: Snapshot
    var to: Snapshot
}

struct FileDiffResult {
    enum State {
        case text([DiffRow])
        case message(String)
    }

    var path: String
    var state: State
    var added: Int
    var removed: Int
}

@MainActor
final class AppModel: ObservableObject {
    @Published var phase: AppPhase = .loading
    @Published var bootstrap: BootstrapReport?
    @Published var settings: AppSettings = .default
    @Published var projects: [Project] = []
    @Published var snapshots: [Snapshot] = []
    @Published var allSnapshots: [Snapshot] = []
    @Published var totalSnapshotCount: Int = 0
    @Published var activity: [ActivityEvent] = []
    @Published var restoreJobs: [RestoreJob] = []
    @Published var cloudSummary: CloudStorageSummary?
    @Published var diagnostics = DiagnosticsReport()
    @Published var repositoryBytes: Int64?
    @Published var v3Storage: V3StorageStatus?
    @Published var isReleasingLocalCloudCopies = false
    @Published var lastLocalCopyRelease: LocalCopyReleaseReport?
    @Published var migrationStatus: MigrationStatus?
    @Published var migrationEstimate: MigrationCapacityEstimate?

    @Published var selectedSection: SidebarSection = .dashboard
    @Published var selectedProjectID: UUID?
    @Published var selectedSnapshotID: String?
    @Published var entries: [FileEntry] = []
    @Published var isLoadingDirectory = false
    @Published var directoryError: String?
    @Published var loadingHistoryFor: UUID?
    private var historyRequest = UUID()
    private var directoryRequest = UUID()
    private var searchRequest = UUID()
    private var previewRequest = UUID()
    private var directoryTask: Task<[FileEntry], Error>?
    private var searchTask: Task<FileSearchResult, Error>?
    private var previewTask: Task<Data, Error>?
    @Published var searchedLocalIndex = false
    @Published var currentPath: String = ""
    @Published var selectedEntryID: String?
    @Published var preview: FilePreview?
    @Published var searchText: String = "" {
        didSet {
            if oldValue != searchText { resetSearchResults() }
        }
    }
    @Published var globalSearchResults: [FileEntry]?
    @Published var isSearching = false

    @Published var isBusy = false
    @Published var busyLabel: String?
    /// Long-running work (migration, verification) surfaces here so the user can
    /// see that something is happening. `busyLabel` was set but never rendered,
    /// which made a multi-hour migration look like a dead button.
    @Published var progress: OperationProgress?
    /// Last migration result, kept on the card so the user can still tell what
    /// happened after the spinner is gone.
    @Published var migrationOutcome: MigrationOutcome?
    /// Tail of the app log, shown in Diagnostics so a failed migration can be
    /// explained without external tooling (the app runs sandboxed).
    @Published var recentLogLines: [String] = []
    /// The running migration, so it can be cancelled without killing the app.
    private var migrationTask: Task<MigrationStatus, Never>?
    @Published var activeProjectIDs: Set<UUID> = []
    @Published var toast: Toast?

    @Published var showOnboarding = false
    @Published var showProjectEditor = false
    @Published var editingProject: Project?
    @Published var restoreContext: RestoreContext?
    @Published var diffContext: DiffContext?
    @Published var showRecoveryKey = false
    @Published var showCloudRecovery = false
    @Published var secretRecoveryMode = false
    @Published var recoveryKeyText: String = ""
    @Published var recoveryCandidates: [RecoveryCandidate] = []
    @Published var v3RecoveryCandidates: [V3RecoveryProject] = []
    @Published var recoveryRestoreJob: CloudRestoreJob?
    @Published var recoveryImportNotice: String?
    @Published var schedulerActive = false
    @Published var snapshotLoadError: String?
    @Published var searchNotice: String?
    @Published var migrationNotice: String?
    /// Last cloud diagnostic line (shown in Settings → Advanced).
    @Published var cloudDiagnosticSummary: String = ""
    /// Shown when startup is waiting on an OS-level authorization.

    @Published private(set) var service: CodeTimeService?

    // MARK: iCloud setup (CT-129/130/131)

    /// Live environment probe result. The UI NEVER infers iCloud capability from
    /// settings alone — this is the single source of truth.
    @Published private(set) var cloudSetup: CloudSetupStatus = .checking
    /// First-run backup progress (onboarding step 4).
    @Published var firstBackup: FirstBackupProgress = .idle

    struct FirstBackupProgress: Equatable {
        enum Phase: String, Equatable {
            case idle
            case initializing
            case snapshot
            case uploading
            case verifying
            case cancelling
            case cancelled
            case failed
            case done
            case localDoneCloudPending
            case localDoneCloudFailed
        }
        var phase: Phase = .idle
        var detail: String = ""
        var projectCount: Int = 0
        var completedProjects: Int = 0
        var fileCount: Int = 0
        var stageTitle: String = "准备中"
        var currentProjectName: String = ""
        var filesScanned: Int = 0
        var filesCompleted: Int = 0
        var fractionCompleted: Double = 0
        var cloudQueuedTasks: Int = 0
        var cloudQueuedBytes: Int64 = 0

        static let idle = FirstBackupProgress()
        var isRunning: Bool {
            [.initializing, .snapshot, .uploading, .verifying, .cancelling].contains(phase)
        }
        var isFinished: Bool {
            [.cancelled, .failed, .done, .localDoneCloudPending, .localDoneCloudFailed]
                .contains(phase)
        }
        var progressPercent: Int {
            min(100, max(0, Int((fractionCompleted * 100).rounded())))
        }
    }
    private var lifecycleLock: LifecycleLock?
    private var scheduler: BackupScheduler?
    private var started = false
    private var persistedSettings: AppSettings = .default
    private var refreshTask: Task<Void, Never>?
    private var saveSettingsTask: Task<Void, Never>?
    private var refreshDebounceTask: Task<Void, Never>?
    private var firstBackupTask: Task<Void, Never>?
    private var notifications: [NSObjectProtocol] = []

    deinit {
        refreshTask?.cancel()
        saveSettingsTask?.cancel()
        refreshDebounceTask?.cancel()
        firstBackupTask?.cancel()
        for token in notifications {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }

    var currentProject: Project? {
        projects.first { $0.id == selectedProjectID }
    }

    var hasRunningBackup: Bool {
        !activeProjectIDs.isEmpty || projects.contains { $0.isSchedulable && $0.status == .backingUp }
    }

    var hasBackgroundCloudPublish: Bool {
        firstBackup.phase == .localDoneCloudPending
            || (v3Storage?.pendingTasks ?? 0) > 0
            || (v3Storage?.pendingSnapshotPublishes ?? 0) > 0
    }

    enum CloudSyncPhase: Equatable {
        case inactive
        case syncing(pendingObjects: Int, pendingSnapshots: Int, pendingBytes: Int64)
        case failed(projects: Int)

        var isSyncing: Bool {
            if case .syncing = self { return true }
            return false
        }
    }

    /// Single source of truth for every cloud-status label and action.
    /// Background publishing is normal work: it must never surface a retry
    /// button or a "waiting to publish" warning unless something actually
    /// failed.
    var cloudSyncPhase: CloudSyncPhase {
        let failedProjects = projects.filter {
            $0.enabled && $0.lastCloudState == .failed
        }.count
        if failedProjects > 0 {
            return .failed(projects: failedProjects)
        }
        if firstBackup.phase == .localDoneCloudFailed {
            return .failed(projects: 1)
        }
        let pendingObjects = v3Storage?.pendingTasks ?? 0
        let pendingSnapshots = v3Storage?.pendingSnapshotPublishes ?? 0
        if firstBackup.phase == .localDoneCloudPending
            || pendingObjects > 0
            || pendingSnapshots > 0
            || projects.contains(where: { $0.enabled && $0.status == .publishing }) {
            return .syncing(
                pendingObjects: pendingObjects,
                pendingSnapshots: pendingSnapshots,
                pendingBytes: v3Storage?.pendingBytes ?? 0
            )
        }
        return .inactive
    }

    var hasActiveCloudSync: Bool {
        cloudSyncPhase.isSyncing
    }

    var hasCloudSyncFailure: Bool {
        if case .failed = cloudSyncPhase { return true }
        return false
    }

    var selectedSnapshot: Snapshot? {
        snapshots.first { $0.id == selectedSnapshotID }
    }

    var previousSnapshot: Snapshot? {
        guard let index = snapshots.firstIndex(where: { $0.id == selectedSnapshotID }),
              index + 1 < snapshots.count else { return nil }
        return snapshots[index + 1]
    }

    var filteredEntries: [FileEntry] {
        guard !searchText.isEmpty else { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var displayEntries: [FileEntry] {
        globalSearchResults ?? filteredEntries
    }

    var pathComponents: [String] {
        currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    var snapshotGroups: [(day: Date, snapshots: [Snapshot])] {
        let calendar = Calendar.current
        var groups: [(Date, [Snapshot])] = []
        for snapshot in snapshots {
            let day = calendar.startOfDay(for: snapshot.createdAt)
            if let index = groups.firstIndex(where: { $0.0 == day }) {
                groups[index].1.append(snapshot)
            } else {
                groups.append((day, [snapshot]))
            }
        }
        return groups.map { (day: $0.0, snapshots: $0.1) }
    }

    // MARK: - Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        phase = .loading
        do {
            let paths = try AppPaths.standard()
            try paths.createDirectories()
            // The replacement app consumes this marker before the non-sandboxed
            // updater restarts the registered LaunchAgent.
            try? FileManager.default.removeItem(at: paths.updateRequest)
            // CT-072: The stable migration lock (outside the replaceable root)
            // blocks SQLite access while a whole-root swap is in progress.
            if FileManager.default.fileExists(atPath: paths.migrationLock.path) {
                let migrationLock = RepositoryLock(path: paths.migrationLock.path)
                if !migrationLock.tryAcquire() {
                    // Migration is actively running; wait for it.
                    for _ in 0..<120 {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                        if !FileManager.default.fileExists(atPath: paths.migrationLock.path) { break }
                    }
                } else {
                    migrationLock.release()
                }
            }
            if DataMigrator.hasPendingRequest(target: paths.root) {
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try DataMigrator.performPending(target: paths.root)
                    }.value
                    if let result {
                        migrationNotice = "已从 Beta 数据目录迁移 \(result.fileCount) 个文件（\(CodeTimeFormat.bytes(result.totalBytes))）。旧目录未删除。"
                    }
                } catch {
                    throw CodeTimeError.migrationFailed(error.localizedDescription)
                }
            }
            // CT-072: Acquire a shared lifecycle lock. Migration holds exclusive.
            let lifecycleLock = LifecycleLock(path: paths.lifecycleLockPath.path)
            if !lifecycleLock.tryAcquire(.shared) {
                // Migration holds the exclusive lock; wait for it to complete.
                var acquired = false
                for _ in 0..<120 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if lifecycleLock.tryAcquire(.shared) { acquired = true; break }
                }
                guard acquired else {
                    throw CodeTimeError.repositoryUnavailable("迁移占用生命周期锁超时")
                }
            }
            // CT-083: Hold the lock for the entire UI lifetime, not just start().
            // Release happens in deinit or explicit cleanup.
            self.lifecycleLock = lifecycleLock
            let service = try CodeTimeService()
            self.service = service
            // Keep one bootstrap in flight. Waiting for iCloud to materialize
            // metadata must not be reported as a Keychain denial or start a second
            // bootstrap while the original is still changing repository state.
            let report = try await service.bootstrap()
            bootstrap = report
            settings = report.settings
            persistedSettings = report.settings
            if let newKey = report.recoveryKeyText {
                recoveryKeyText = newKey
            } else {
                await refreshRecoveryKeyText()
            }
            projects = try await service.projects()
            await refreshAll(silent: true)
            showOnboarding = !settings.hasCompletedOnboarding
            phase = .ready
            await startScheduler()
            if settings.launchAgentEnabled {
                do {
                    try LaunchAgentManager.setEnabled(true)
                } catch {
                    showToast("后台代理启动失败：\(error.localizedDescription)", style: .warning)
                }
            }
            installObservers()
            startRefreshLoop()
            // `cloudSetup` starts as `.checking`; without this probe the dashboard
            // shows "正在检测 iCloud…" forever until the user opens Settings.
            await refreshCloudSetup()
            if let migrationNotice {
                showToast(migrationNotice, style: .success)
            }
        } catch {
            let message = error.localizedDescription
            if message.contains("master-key")
                || message.contains("repository-password")
                || message.contains("Keychain") {
                // A migrated repository can exist while the Beta Keychain item is
                // not readable by the Release signing identity. Do not dead-end:
                // offer the cloud recovery-key repair path.
                secretRecoveryMode = true
                showCloudRecovery = true
                phase = .failed(
                    "\(message)\n请使用恢复密钥从云端修复本机密钥；不会生成新密钥覆盖现有仓库。"
                )
            } else {
                phase = .failed(message)
            }
        }
    }

    var canPrepareForOnlineUpdate: Bool {
        if case .ready = phase {
            return !isBusy && activeProjectIDs.isEmpty && !firstBackup.isRunning
        }
        return false
    }

    var onlineUpdateBlockReason: String {
        if case .ready = phase {} else {
            return "Temvra 尚未完成启动。"
        }
        if firstBackup.isRunning {
            return "请等待首次备份完成。"
        }
        if isBusy || !activeProjectIDs.isEmpty {
            return "请等待当前备份、恢复或校验任务完成。"
        }
        return ""
    }

    /// Stops accepting scheduled work and waits for the shared lifecycle lock to
    /// prove that no other Temvra process is writing data. The non-sandboxed
    /// updater repeats the exclusive-lock check after this UI process exits.
    func prepareForOnlineUpdate() async throws {
        guard canPrepareForOnlineUpdate else {
            throw TemvraUpdateError.operationInProgress(onlineUpdateBlockReason)
        }
        guard let service else {
            throw TemvraUpdateError.operationInProgress("Temvra 服务尚未就绪")
        }

        if let scheduler {
            let remaining = await scheduler.stopAndDrain(timeout: 30)
            guard remaining.isEmpty else {
                throw TemvraUpdateError.operationInProgress(remaining.joined(separator: "、"))
            }
        }
        let decision = await LifecycleCoordinator(service).prepareForExit(timeout: 30)
        if case .unsafeToExit(let remaining) = decision {
            throw TemvraUpdateError.operationInProgress(remaining.joined(separator: "、"))
        }
        schedulerActive = false

        let paths = try AppPaths.standard()
        try FileManager.default.createDirectory(
            at: paths.lifecycleDir,
            withIntermediateDirectories: true
        )
        try Data().write(to: paths.updateRequest, options: .atomic)

        let agentLock = RepositoryLock(path: paths.agentLock.path)
        let deadline = Date().addingTimeInterval(45)
        while !agentLock.tryAcquire() {
            if Date() >= deadline {
                try? FileManager.default.removeItem(at: paths.updateRequest)
                throw TemvraUpdateError.lifecycleBusy
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        agentLock.release()
    }

    func cancelOnlineUpdatePreparation() {
        Task {
            if let paths = try? AppPaths.standard() {
                try? FileManager.default.removeItem(at: paths.updateRequest)
            }
            scheduler = nil
            await startScheduler()
            try? LaunchAgentManager.setEnabled(false)
            try? LaunchAgentManager.setEnabled(settings.launchAgentEnabled)
        }
    }

    /// Schedules a Beta data import for the next launch. Refuses when the current
    /// install already has projects, because merging two databases is not safe.
    func requestLegacyMigration(source: URL) async {
        guard let service else { return }
        do {
            let plan = try DataMigrator.inspect(
                source: source,
                target: service.paths.root,
                ignoreTargetConflicts: true
            )
            guard plan.hasDatabase || plan.repositoryCount > 0 else {
                showToast("所选目录没有 Temvra 数据", style: .warning)
                return
            }
            let existingSnapshots = try await service.snapshots(limit: 1)
            if !projects.isEmpty || !existingSnapshots.isEmpty {
                showToast("当前已有项目或快照，不能合并另一份数据库；请在全新安装上执行迁移", style: .warning)
                return
            }
            try DataMigrator.requestMigration(
                source: source,
                target: service.paths.root,
                allowReplaceRoot: true
            )
            showToast("已记录迁移请求：请退出并重新打开 Temvra 完成导入", style: .success)
        } catch {
            showToast("无法准备迁移：\(error.localizedDescription)", style: .error)
        }
    }

    func retryStart() async {
        started = false
        await start()
    }

    private func startScheduler() async {
        guard let service else { return }
        let scheduler = BackupScheduler(service: service, lockPath: service.paths.schedulerLock.path)
        self.scheduler = scheduler
        await scheduler.start(checkImmediately: settings.autoBackupOnLaunch)
        schedulerActive = settings.scheduler.allowsScheduling
    }

    func setSchedulerPaused(_ paused: Bool) async {
        // Persist the pause: the LaunchAgent reads the same row, so pausing in the
        // window must stop background snapshots too.
        settings.scheduler.globallyPaused = paused
        await persistSettings()
        schedulerActive = settings.scheduler.allowsScheduling
        guard let scheduler else { return }
        if paused || !settings.scheduler.allowsScheduling {
            await scheduler.stop()
        } else {
            await scheduler.start(checkImmediately: true)
        }
    }

    func setLocalMirror(_ url: URL?) async {
        guard let service else { return }
        do {
            let saved = try await service.setLocalMirror(url)
            settings = saved
            persistedSettings = saved
            schedulerActive = saved.scheduler.allowsScheduling
        } catch {
            showToast("本地镜像设置失败：\(error.localizedDescription)", style: .error)
        }
    }

    func setLaunchAgent(enabled: Bool) async {
        settings.launchAgentEnabled = enabled
        await persistSettings()
        do {
            try LaunchAgentManager.setEnabled(enabled)
            switch LaunchAgentManager.state {
            case .enabled:
                showToast("后台代理已启用", style: .success)
            case .requiresApproval:
                showToast("后台代理需要在“系统设置 › 通用 › 登录项”中允许", style: .warning)
            case .notFound, .notRegistered, .unknown:
                showToast(enabled ? "后台代理尚未注册，请重新打开 Temvra" : "后台代理已关闭", style: enabled ? .warning : .success)
            }
        } catch {
            settings.launchAgentEnabled = LaunchAgentManager.state == .enabled
            await persistSettings()
            showToast("后台代理设置失败：\(error.localizedDescription)", style: .error)
        }
    }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await self?.refreshAll(silent: true)
            }
        }
    }

    private func installObservers() {
        // CT-129: iCloud account / Drive availability can change while the app
        // runs (sign-in, sign-out, Drive toggled). Re-probe instead of showing a
        // stale capability.
        let ubiquityToken = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshCloudSetup()
            }
        }
        notifications.append(ubiquityToken)

        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(
            forName: NSNotification.Name("com.codetime.changed"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleRefresh()
            }
        }
        notifications.append(token)

        let workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, let scheduler = self.scheduler else { return }
                await scheduler.handleWake()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { await self.scheduler?.stop() }
        }
        notifications.append(workspaceToken)
    }

    private func scheduleRefresh() {
        refreshDebounceTask?.cancel()
        refreshDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshAll(silent: true)
        }
    }

    // MARK: - Refresh

    func refreshAll(silent: Bool = false) async {
        guard let service else { return }
        if !silent {
            isBusy = true
            busyLabel = "正在刷新…"
        }
        defer {
            if !silent {
                isBusy = false
                busyLabel = nil
            }
        }
        do {
            let dashboard = try await service.dashboard()
            projects = dashboard.projects
            allSnapshots = dashboard.snapshots
            totalSnapshotCount = dashboard.snapshotCount
            activity = dashboard.activity
            cloudSummary = dashboard.cloudSummary
            diagnostics = dashboard.diagnostics
            // Never clobber edits the user has not saved yet; the debounced save
            // merges them onto the latest revision once it lands.
            let hadLocalEdits = settings != persistedSettings
            persistedSettings = dashboard.settings
            if !hadLocalEdits {
                settings = dashboard.settings
            }
            do {
                restoreJobs = try await service.restoreJobs(limit: 80)
            } catch {
                if !silent { showToast("读取恢复任务失败：\(error.localizedDescription)", style: .warning) }
            }
            repositoryBytes = await service.repositoryUsage()
            v3Storage = await service.v3StorageStatus()
            if [.localDoneCloudPending, .localDoneCloudFailed].contains(firstBackup.phase),
               v3Storage?.pendingTasks == 0,
               v3Storage?.pendingSnapshotPublishes == 0,
               !projects.contains(where: { $0.enabled && $0.lastCloudState == .failed }),
               projects.contains(where: { $0.lastCloudState == .synced }) {
                firstBackup.phase = .done
                firstBackup.stageTitle = "已同步"
                firstBackup.detail = "iCloud 已完成确认，云端版本已同步。"
                showToast("云端备份已同步", style: .success)
            }
            // Load the migration status on BOTH engines. Gating this on
            // `.cloudFirst` hid the migration card from exactly the installs that
            // still need it: a Kopia install kept `migrationStatus` nil forever, so
            // "开始迁移" never appeared and the legacy repository was never
            // released.
            migrationStatus = await service.backupMigrationStatus()
            migrationEstimate = await service.migrationCapacityEstimate()
            if selectedProjectID == nil, let first = projects.first {
                selectedProjectID = first.id
            }
            await service.syncProjectActivityMonitors()
        } catch {
            if !silent { showToast(error.localizedDescription, style: .error) }
        }
    }

    // MARK: - Projects

    /// Adds one or more directories (goal §3.2: batch selection).
    func addProject() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加项目"
        panel.message = "选择需要自动备份的代码目录（可多选）"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        await addProjects(urls: panel.urls)
    }

    /// Shared by the picker and the onboarding suggestion list. One invalid
    /// directory never aborts the rest, and the sum is reported honestly.
    func addProjects(urls: [URL]) async {
        guard let service, !urls.isEmpty else { return }
        var added: [Project] = []
        var failures: [String] = []
        for url in urls {
            do {
                let project = try await service.addProject(url: url)
                added.append(project)
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        await refreshAll(silent: true)
        if let last = added.last {
            selectedProjectID = last.id
            await loadWorkspace(projectID: last.id, switchSection: false)
        }
        if added.isEmpty {
            showToast(failures.first ?? "没有添加任何项目", style: .error)
        } else if failures.isEmpty {
            showToast(added.count == 1 ? "已添加 \(added[0].name)" : "已添加 \(added.count) 个项目", style: .success)
        } else {
            showToast("已添加 \(added.count) 个，\(failures.count) 个失败：\(failures[0])", style: .warning)
        }
    }

    /// Candidate project directories to SUGGEST in onboarding. Bounded depth and
    /// only well-known developer folders — never a whole-disk scan, and never a
    /// TCC-protected folder (CT-146: probing ~/Documents raised a privacy prompt
    /// the instant step 2 opened).
    func suggestedProjectDirectories() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = ProjectDiscovery.effectiveCandidates
        var result: [URL] = []
        for name in candidates {
            guard ProjectDiscovery.isAutoScannable(name) else { continue }
            let url = home.appendingPathComponent(name, isDirectory: true)
            guard fm.fileExists(atPath: url.path) else { continue }
            result.append(contentsOf: gitRepositories(in: url, maxDepth: 2))
        }
        // Stable, de-duplicated, bounded list.
        var seen = Set<String>()
        return result.filter { seen.insert($0.standardizedFileURL.path).inserted }.prefix(12).map { $0 }
    }

    private func gitRepositories(in root: URL, maxDepth: Int) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        func walk(_ url: URL, depth: Int) {
            guard depth <= maxDepth, found.count < 40 else { return }
            if fm.fileExists(atPath: url.appendingPathComponent(".git").path) {
                found.append(url)
                return // a repo's subdirectories are part of it
            }
            guard let children = try? fm.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { return }
            for child in children {
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                walk(child, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return found
    }

    func editProject(_ project: Project) {
        editingProject = project
        showProjectEditor = true
    }

    func toggleProject(_ project: Project, enabled: Bool) async {
        do {
            try await service?.setProjectEnabled(project.id, enabled: enabled)
            await refreshAll(silent: true)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func deleteProject(_ project: Project) async {
        do {
            try await service?.deleteProject(id: project.id)
            if selectedProjectID == project.id {
                selectedProjectID = projects.first(where: { $0.id != project.id })?.id
                snapshots = []
                entries = []
                preview = nil
            }
            await refreshAll(silent: true)
            showToast("已移除项目 \(project.name)", style: .info)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func policy(for projectID: UUID) async throws -> BackupPolicy? {
        try await service?.policy(projectID: projectID)
    }

    func saveProject(_ project: Project, policy: BackupPolicy) async {
        do {
            try await service?.updateProject(project)
            try await service?.updatePolicy(policy)
            showProjectEditor = false
            editingProject = nil
            await refreshAll(silent: true)
            if selectedProjectID == project.id {
                await refreshSnapshots()
            }
            showToast("项目设置已保存", style: .success)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func exclusionPreview(project: Project, policy: BackupPolicy) async -> ExclusionPreview? {
        guard let service else { return nil }
        let url = URL(fileURLWithPath: project.rootPath)
        return await service.exclusionPreview(
            directory: url,
            rules: policy.excludeRules,
            includeEnvFiles: policy.includeEnvFiles,
            includeGitDirectory: policy.includeGitDirectory
        )
    }

    // MARK: - iCloud setup

    /// True when the CURRENT binary carries the iCloud entitlement. Beta/Debug
    /// builds return false, so their UI must disable iCloud instead of pretending.
    var buildSupportsICloud: Bool {
        CloudSetupService.processHasICloudEntitlement()
    }

    /// Current storage target derived from settings (never cleared implicitly).
    var backupDestination: BackupDestination {
        BackupDestination.derived(
            iCloudEnabled: settings.iCloudEnabled,
            localMirrorPath: settings.localMirrorPath,
            localMirrorAccessState: settings.localMirrorAccessState
        )
    }

    /// Re-runs the full environment probe. Safe to call at any time.
    func refreshCloudSetup(verifyUpload: Bool = false) async {
        guard let service else { return }
        if !buildSupportsICloud {
            cloudSetup = .unsupported
            return
        }
        cloudSetup = .checking
        cloudSetup = await service.cloudSetupStatus(verifyUpload: verifyUpload)
        cloudDiagnosticSummary = cloudSetup.detail
    }

    // MARK: - Storage (v3)

    func refreshStorageStatus() async {
        guard let service else { return }
        v3Storage = await service.v3StorageStatus()
        migrationStatus = await service.backupMigrationStatus()
        migrationEstimate = await service.migrationCapacityEstimate()
    }

    /// Clears only rebuildable download data; un-uploaded objects are never here.
    func clearDownloadCache() async {
        guard let service else { return }
        guard let report = await service.clearDownloadCache() else {
            showToast("当前引擎没有可清理的下载缓存", style: .info)
            return
        }
        if let reason = report.skippedReason {
            showToast(reason, style: .warning)
        } else {
            showToast("已释放 \(CodeTimeFormat.bytes(report.freedBytes)) 下载缓存", style: .success)
        }
        await refreshStorageStatus()
    }

    func applyCachePreset(_ preset: AppSettings.CachePreset, customBytes: Int64? = nil) async {
        guard let service else { return }
        do {
            settings = try await service.applyCachePreset(preset, customBytes: customBytes)
            persistedSettings = settings
            await refreshStorageStatus()
            showToast("缓存策略已更新为 \(preset.displayName)", style: .success)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    /// Releases local copies of iCloud backup packs the provider already
    /// confirmed. Un-uploaded data is never touched.
    func releaseLocalCloudCopies() async {
        guard let service, !isReleasingLocalCloudCopies else { return }
        isReleasingLocalCloudCopies = true
        defer { isReleasingLocalCloudCopies = false }
        do {
            let report = try await service.releaseLocalCloudCopies()
            lastLocalCopyRelease = report
            if report.released == 0 && report.awaitingRelease == 0 && report.failed == 0 {
                showToast("没有可释放的本地备份副本", style: .info)
            } else if !report.isComplete {
                showToast(
                    "已释放 \(CodeTimeFormat.bytes(report.releasedBytes))；"
                    + "\(report.awaitingRelease) 个等待系统释放，\(report.failed) 个失败，云端副本均保留",
                    style: .warning
                )
            } else {
                showToast(
                    "已释放 \(CodeTimeFormat.bytes(report.releasedBytes)) 本地备份副本，云端保留",
                    style: .success
                )
            }
            await refreshStorageStatus()
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func resumePendingUploads() async {
        guard let service else { return }
        guard let report = await service.resumeV3Uploads() else {
            showToast("当前没有待上传队列", style: .info)
            return
        }
        await refreshStorageStatus()
        if report.failed > 0 || report.skippedRetryExhausted > 0 {
            showToast(
                "上传仍未完成：\(report.failed) 个失败、\(report.skippedRetryExhausted) 个重试耗尽；数据仍在待上传目录",
                style: .warning
            )
        } else if report.deferred > 0 {
            showToast(
                "iCloud 已接收后台队列，\(report.deferred) 个对象等待 Provider 确认",
                style: .info
            )
        } else if let remaining = v3Storage?.pendingSnapshotPublishes, remaining > 0 {
            showToast("iCloud 正在后台同步 \(remaining) 个快照", style: .info)
        } else {
            showToast("待上传数据已全部确认上传", style: .success)
        }
    }

    /// Stops a migration that is waiting on a slow iCloud call. Progress up to the
    /// last journaled phase is kept, so starting again resumes from there.
    func cancelMigration() {
        migrationTask?.cancel()
    }

    /// Runs the v2→v3 migration. Releasing the old local repository is part of the
    /// migration: the cloud keeps the history and this Mac keeps only the index and
    /// a bounded cache, so there is no second question to answer.
    func runMigration(releaseLegacyLocalSpace: Bool = true) async {
        guard let service, migrationTask == nil else { return }
        isBusy = true
        busyLabel = "正在迁移旧备份…"
        let legacyBytes = migrationStatus?.legacyLocalBytes ?? repositoryBytes ?? 0
        progress = OperationProgress(
            title: "正在迁移旧备份",
            detail: "正在把本机 \(CodeTimeFormat.bytes(legacyBytes)) 旧仓库上传到 iCloud 并校验。"
                + "期间可以继续使用其他功能，请不要退出应用。",
            fraction: nil,
            startedAt: Date()
        )
        migrationOutcome = MigrationOutcome(
            kind: .running,
            title: "正在迁移旧备份",
            detail: "已开始上传 \(CodeTimeFormat.bytes(legacyBytes))，请保持应用运行。",
            finishedAt: Date()
        )
        let task = Task {
            await service.runBackupMigration(releaseLegacyLocalSpace: releaseLegacyLocalSpace)
        }
        migrationTask = task
        let status = await task.value
        migrationTask = nil
        isBusy = false
        busyLabel = nil
        progress = nil
        let finishedAt = Date()
        if status.resumeAfterPhase != nil {
            migrationOutcome = MigrationOutcome(
                kind: .cancelled,
                title: "迁移已取消",
                detail: "已完成的步骤已记录，下次开始会从断点继续，不会重复上传。",
                finishedAt: finishedAt
            )
            showToast("迁移已取消。已完成的步骤已记录，下次会从断点继续。", style: .info)
            await refreshAll(silent: true)
            return
        }
        migrationStatus = status
        settings = await (try? service.currentSettings()) ?? settings
        persistedSettings = settings
        switch status.phase {
        case .complete:
            migrationOutcome = MigrationOutcome(
                kind: .succeeded,
                title: "迁移完成",
                detail: "旧历史已上传并校验，本机只保留索引与缓存。",
                finishedAt: finishedAt
            )
            showToast("迁移完成，本机只保留索引与缓存", style: .success)
        case .legacyLocalCleanupPending:
            migrationOutcome = MigrationOutcome(
                kind: .succeeded,
                title: "迁移已完成，旧仓库仍保留",
                detail: status.detail,
                finishedAt: finishedAt
            )
            showToast(status.detail, style: .info)
        case .blocked:
            // Say what to do next. A bare "blocked" after a progress spinner that
            // vanished in two seconds told the user nothing at all.
            let hint = status.detail.contains("正在运行")
                ? "有备份或恢复任务正在运行。等它结束后再点「重新尝试」，迁移会从断点继续，不会重复上传。"
                : status.detail
            migrationOutcome = MigrationOutcome(
                kind: .failed,
                title: "迁移未完成",
                detail: hint,
                finishedAt: finishedAt
            )
            showToast("迁移未开始：\(hint)", style: .warning)
        default:
            migrationOutcome = MigrationOutcome(
                kind: .failed,
                title: "迁移停在 \(status.phase.rawValue)",
                detail: status.detail.isEmpty ? "可以再次开始，会从断点继续。" : status.detail,
                finishedAt: finishedAt
            )
            showToast(status.detail, style: .info)
        }
        await refreshAll(silent: true)
        await reloadLogTail()
    }

    /// Reads the log tail so the Diagnostics tab can show why the last attempt
    /// stopped. Called after a migration and on demand.
    func reloadLogTail() async {
        guard let service else { return }
        recentLogLines = await service.logger.tail(lines: 60)
    }

    /// One-tap enable. Verifies the target BEFORE persisting anything; on failure
    /// the existing configuration and every existing backup stay untouched.
    @discardableResult
    func enableICloudBackup() async -> Bool {
        guard let service else { return false }
        do {
            _ = try await service.configureStorage(.iCloud)
            settings = try await service.currentSettings()
            cloudSetup = await service.cloudSetupStatus()
            showToast("已启用 iCloud 备份", style: .success)
            await refreshAll(silent: true)
            return true
        } catch {
            // Keep the previous storage target; only surface the reason.
            cloudSetup = await service.cloudSetupStatus()
            showToast(error.localizedDescription, style: .warning)
            return false
        }
    }

    /// Turns off iCloud mirroring; local snapshots, cloud objects and the local
    /// mirror path are all preserved.
    func disableICloudBackup() async {
        guard let service else { return }
        do {
            try await service.disableICloudBackup()
            settings = try await service.currentSettings()
            await refreshAll(silent: true)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    /// Opens the exact System Settings pane for iCloud Drive.
    func openICloudSystemSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings",
            "x-apple.systempreferences:com.apple.preferences.AppleIDPrefPane",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
        showToast("请打开 系统设置 → Apple 账户 → iCloud", style: .info)
    }

    /// Starts the first backup from the app model so closing or navigating away
    /// from the onboarding card does not implicitly own or cancel the work.
    func startFirstBackup() {
        guard firstBackupTask == nil else { return }
        firstBackupTask = Task { [weak self] in
            guard let self else { return }
            await self.runFirstBackup()
            self.firstBackupTask = nil
        }
    }

    func cancelFirstBackup() {
        guard firstBackup.isRunning, let firstBackupTask else { return }
        firstBackup.phase = .cancelling
        firstBackup.stageTitle = "正在安全停止"
        firstBackup.detail = "正在等待当前文件和上传任务安全结束，已确认的数据会保留。"
        firstBackupTask.cancel()
    }

    /// CT-131: the first REAL backup. Each phase reflects actual service state.
    /// Upload progress comes from the v3 engine, including scanned/completed file
    /// counts, so the UI never has to infer a fake percentage from a spinner.
    func runFirstBackup() async {
        guard let service else { return }
        let targets = projects.filter(\.enabled)
        guard !Task.isCancelled else {
            firstBackup.phase = .cancelled
            firstBackup.stageTitle = "已取消"
            firstBackup.detail = "首次备份已取消。"
            return
        }
        firstBackup = FirstBackupProgress(
            phase: .initializing,
            detail: "正在初始化本地备份仓库…",
            projectCount: targets.count,
            completedProjects: 0,
            fileCount: 0,
            stageTitle: "准备备份环境",
            fractionCompleted: targets.isEmpty ? 1 : 0.01
        )
        guard !targets.isEmpty else {
            firstBackup.phase = .done
            firstBackup.stageTitle = "无需备份"
            firstBackup.detail = "没有启用的项目。"
            return
        }

        var files = 0
        var cloudFailure: String?
        var cloudPending = false
        var firstFailure: String?
        var successfulProjects = 0
        var wasCancelled = false
        for (index, project) in targets.enumerated() {
            firstBackup.phase = .snapshot
            firstBackup.stageTitle = "扫描项目"
            firstBackup.currentProjectName = project.name
            firstBackup.detail = "正在扫描 \(project.name) 的文件…"
            do {
                let outcome = try await service.createSnapshot(
                    projectID: project.id,
                    trigger: .manual,
                    progress: { [weak self] sample in
                        Task { @MainActor [weak self] in
                            self?.applyBackupProgress(
                                sample,
                                projectIndex: index,
                                projectCount: targets.count,
                                projectName: project.name
                            )
                        }
                    }
                )
                files += outcome.snapshot.fileCount
                firstBackup.fileCount = files
                firstBackup.completedProjects = index + 1
                firstBackup.filesCompleted = files
                firstBackup.fractionCompleted =
                    Double(index + 1) / Double(targets.count)
                successfulProjects += 1
                if let cloudError = outcome.cloudError {
                    cloudFailure = cloudError
                }
                cloudPending = cloudPending || outcome.cloudPublishPending
            } catch {
                if Task.isCancelled || Self.isBackupCancellation(error) {
                    wasCancelled = true
                    break
                }
                // A failed project must not lose the ones that succeeded.
                firstFailure = firstFailure ?? error.localizedDescription
            }
        }
        await refreshAll(silent: true)

        if wasCancelled || (Task.isCancelled && successfulProjects < targets.count) {
            firstBackup.phase = .cancelled
            firstBackup.stageTitle = "已取消"
            firstBackup.detail = "首次备份已取消，已完成的数据会保留。"
            showToast("首次备份已取消，已在后台保留可用数据", style: .info)
            return
        }

        if successfulProjects == 0 {
            firstBackup.phase = .failed
            firstBackup.stageTitle = "备份未完成"
            firstBackup.detail = "首次备份失败：\(firstFailure ?? "请稍后重试")"
            showToast("首次备份失败，可以从活动记录查看原因", style: .warning)
            return
        }

        firstBackup.fractionCompleted = 1
        firstBackup.stageTitle = "完成"
        if settings.iCloudEnabled {
            if cloudPending && cloudFailure == nil && firstFailure == nil {
                firstBackup.phase = .localDoneCloudPending
                firstBackup.cloudQueuedTasks = v3Storage?.pendingTasks ?? 0
                firstBackup.cloudQueuedBytes = v3Storage?.pendingBytes ?? 0
                firstBackup.detail =
                    "本地加密快照已完成。加密对象已加入 iCloud 后台发布队列，"
                    + "Temvra 会在后台持续确认并发布云端版本，不需要停留在此页面。"
                showToast("本地备份完成，iCloud 正在后台同步", style: .success)
            } else if cloudFailure == nil && firstFailure == nil {
                firstBackup.phase = .done
                firstBackup.detail = "首次备份已完成，并已上传到 iCloud。"
                showToast("首次备份完成", style: .success)
            } else {
                firstBackup.phase = .localDoneCloudFailed
                firstBackup.detail =
                    "本地备份已完成；iCloud 同步未全部完成：\(cloudFailure ?? firstFailure ?? "请稍后重试")"
            }
        } else {
            firstBackup.phase = .done
            if let firstFailure {
                firstBackup.detail = "部分项目已备份；未完成项目：\(firstFailure)"
            } else {
                firstBackup.detail = "首次本地备份已完成。可在设置中随时启用 iCloud。"
            }
            showToast("首次备份完成", style: .success)
        }
    }

    private func applyBackupProgress(
        _ sample: BackupPhaseSample,
        projectIndex: Int,
        projectCount: Int,
        projectName: String
    ) {
        guard firstBackup.isRunning else { return }

        let stageFraction: Double
        switch sample.phase {
        case .scan:
            firstBackup.phase = .snapshot
            firstBackup.stageTitle = sample.filesScanned > 0
                ? "已发现 \(sample.filesScanned) 个文件"
                : "扫描项目文件"
            firstBackup.detail = "正在检查 \(projectName) 的目录和文件…"
            stageFraction = sample.filesScanned > 0 ? 0.10 : 0.03
        case .reusePreflight:
            firstBackup.phase = .snapshot
            firstBackup.stageTitle = "检查可复用内容"
            firstBackup.detail = "正在确认 \(projectName) 上次备份中的内容仍可安全复用…"
            stageFraction = 0.14
        case .upload:
            firstBackup.phase = .uploading
            firstBackup.stageTitle = "读取、加密并暂存文件"
            if sample.filesScanned > 0 {
                firstBackup.detail =
                    "\(projectName)：\(sample.filesCompleted)/\(sample.filesScanned) 个文件"
                stageFraction = 0.18
                    + 0.45 * min(1, Double(sample.filesCompleted) / Double(sample.filesScanned))
            } else {
                firstBackup.detail = "正在读取并加密 \(projectName) 的文件，iCloud 发布会在后台继续…"
                stageFraction = 0.18
            }
        case .merkle:
            firstBackup.phase = .verifying
            firstBackup.stageTitle = "生成目录索引"
            firstBackup.detail = "正在生成 \(projectName) 的加密目录索引…"
            stageFraction = 0.70
        case .verifyReferences:
            firstBackup.phase = .verifying
            firstBackup.stageTitle = "校验云端对象"
            firstBackup.detail = "正在确认 \(projectName) 引用的对象都已持久保存…"
            stageFraction = 0.82
        case .commitMarker:
            firstBackup.phase = .verifying
            firstBackup.stageTitle = "保存后台发布任务"
            firstBackup.detail = "正在保存 \(projectName) 的云端发布交接信息…"
            stageFraction = 0.92
        case .localIndex:
            firstBackup.phase = .verifying
            firstBackup.stageTitle = "更新本地索引"
            firstBackup.detail = "正在保存 \(projectName) 的本地恢复索引…"
            stageFraction = 0.97
        }
        firstBackup.currentProjectName = projectName
        firstBackup.filesScanned = sample.filesScanned
        firstBackup.filesCompleted = sample.filesCompleted
        let nextFraction = min(
            0.995,
            (Double(projectIndex) + stageFraction) / Double(max(1, projectCount))
        )
        firstBackup.fractionCompleted = max(firstBackup.fractionCompleted, nextFraction)
    }

    private static func isBackupCancellation(_ error: Error?) -> Bool {
        guard let error else { return false }
        if error is CancellationError { return true }
        let text = error.localizedDescription.lowercased()
        return text.contains("cancel") || text.contains("取消")
    }

    /// Retries the cloud publish for every project that has an unsynced snapshot.
    func retryCloudSyncNow() async {
        guard let service else { return }
        do {
            try await service.retryPendingCloudPublishes()
            if firstBackup.phase == .localDoneCloudFailed {
                firstBackup.phase = .localDoneCloudPending
                firstBackup.detail = "本地备份已安全保存，iCloud 正在后台同步。"
            }
            await refreshAll(silent: true)
            showToast("已重新安排云端同步", style: .info)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - Backup

    func backupNow(projectID: UUID, trigger: BackupTrigger = .manual) async {
        guard !activeProjectIDs.contains(projectID) else { return }
        activeProjectIDs.insert(projectID)
        defer { activeProjectIDs.remove(projectID) }
        do {
            guard let outcome = try await service?.createSnapshot(projectID: projectID, trigger: trigger) else { return }
            await refreshAll(silent: true)
            if selectedProjectID == projectID, selectedSection == .timeline {
                await refreshSnapshots(selectNewest: true)
            }
            if let cloudError = outcome.cloudError {
                showToast("本地备份完成，但云端同步失败：\(cloudError)", style: .warning)
            } else if outcome.cloudPublishPending {
                showToast(
                    "本地备份完成，iCloud 正在后台同步 · \(outcome.snapshot.fileCount) 个文件",
                    style: .success
                )
            } else {
                showToast("备份完成 · \(outcome.snapshot.fileCount) 个文件", style: .success)
            }
        } catch {
            if let code = error as? CodeTimeError, case .backupAlreadyRunning = code {
                // A scheduled (or other-process) backup is running: not an error,
                // and its completion will refresh the UI.
                showToast("正在备份中，完成后会自动更新", style: .info)
                await refreshAll(silent: true)
            } else {
                showToast(error.localizedDescription, style: .error)
            }
        }
    }

    func backupAll() async {
        for project in projects where project.enabled {
            await backupNow(projectID: project.id)
        }
    }

    // MARK: - Timeline workspace

    func loadWorkspace(projectID: UUID, switchSection: Bool = true) async {
        if selectedProjectID != projectID || snapshots.first.map({ $0.projectID != projectID }) == true {
            directoryTask?.cancel()
            previewTask?.cancel()
            resetSearchResults()
            previewRequest = UUID()
            snapshots = []
            selectedSnapshotID = nil
            entries = []
            selectedEntryID = nil
            preview = nil
            searchText = ""
            globalSearchResults = nil
            currentPath = ""
        }
        selectedProjectID = projectID
        if switchSection { selectedSection = .timeline }
        guard loadingHistoryFor != projectID else { return }
        await refreshSnapshots(selectNewest: true)
    }

    func refreshSnapshots(selectNewest: Bool = false) async {
        guard let projectID = selectedProjectID, let service else { return }
        let request = UUID()
        historyRequest = request
        loadingHistoryFor = projectID
        snapshotLoadError = nil
        defer { if historyRequest == request { loadingHistoryFor = nil } }
        func isCurrent() -> Bool { historyRequest == request && selectedProjectID == projectID }

        // Present SQLite history immediately, even if FileProvider is offline.
        if snapshots.first?.projectID != projectID,
           let local = try? await service.snapshots(projectID: projectID, limit: 1000),
           !local.isEmpty, isCurrent() {
            snapshots = local.sorted { $0.createdAt > $1.createdAt }
            let preferred = snapshots.first {
                $0.cloudState == .synced || $0.cloudState == .localOnly
            } ?? snapshots.first
            selectedSnapshotID = preferred?.id
            await reloadDirectory()
        }
        guard isCurrent() else { return }
        let startingSelection = selectedSnapshotID
        let startingRequest = directoryRequest
        let result = await service.snapshotQuery(projectID: projectID)
        guard isCurrent() else { return }
        snapshotLoadError = result.failureMessage
        guard result.failureMessage == nil else { return }
        let fresh = result.snapshotsOrEmpty.sorted { $0.createdAt > $1.createdAt }
        snapshots = fresh
        let untouched = selectedSnapshotID == startingSelection && directoryRequest == startingRequest
            && selectedEntryID == nil && globalSearchResults == nil && restoreContext == nil
        if (selectNewest && untouched) || !fresh.contains(where: { $0.id == selectedSnapshotID }) {
            if selectedSnapshotID != fresh.first?.id || directoryError != nil {
                selectedSnapshotID = fresh.first?.id
                await reloadDirectory()
            }
        }
    }

    func selectSnapshot(_ id: String) async {
        guard snapshots.contains(where: { $0.id == id }), id != selectedSnapshotID || directoryError != nil else { return }
        selectedSnapshotID = id
        await reloadDirectory()
    }

    func reloadDirectory() async {
        directoryTask?.cancel()
        let request = UUID()
        directoryRequest = request
        previewTask?.cancel()
        previewTask = nil
        previewRequest = UUID()
        resetSearchResults()
        directoryError = nil
        entries = []
        selectedEntryID = nil
        preview = nil
        isLoadingDirectory = false
        guard let snapshotID = selectedSnapshotID, let service else { return }
        let projectID = selectedProjectID
        let path = currentPath
        func isCurrent() -> Bool {
            directoryRequest == request && selectedProjectID == projectID &&
            selectedSnapshotID == snapshotID && currentPath == path
        }
        isLoadingDirectory = true
        let task = Task {
            try await service.timelineDirectory(snapshotID: snapshotID, path: path)
        }
        directoryTask = task
        defer {
            if directoryRequest == request {
                isLoadingDirectory = false
                directoryTask = nil
            }
        }
        do {
            let page = try await task.value
            if isCurrent() {
                entries = page
                if let updated = try? await service.snapshot(id: snapshotID),
                   let index = snapshots.firstIndex(where: { $0.id == snapshotID }),
                   snapshots[index].cloudState != updated.cloudState {
                    snapshots[index] = updated
                }
            }
        } catch {
            guard isCurrent() else { return }
            if case CloudRestoreError.pathNotFound = error {
                directoryError = "这个版本中没有该目录。可以切换时间或返回项目根目录。"
            } else if case CodeTimeError.snapshotNotFound = error {
                directoryError = "这个历史版本已不在可用备份中，可能已被保留策略清理。请刷新历史版本或选择其他时间点。"
            } else if case CodeTimeError.restoreSourceUnavailable(let detail) = error {
                directoryError = detail
            } else {
                directoryError = error.localizedDescription
            }
        }
    }

    func navigate(to path: String) async {
        currentPath = path
        searchText = ""
        await reloadDirectory()
    }

    func searchAllFiles(localOnly: Bool = false) async {
        resetSearchResults()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let snapshotID = selectedSnapshotID, let service, !query.isEmpty else { return }
        let request = searchRequest
        isSearching = true
        searchedLocalIndex = localOnly
        let task = Task {
            try Task.checkCancellation()
            if localOnly {
                return try await service.searchTimelineIndex(snapshotID: snapshotID, query: query)
            }
            return try await service.searchFiles(snapshotID: snapshotID, query: query)
        }
        searchTask = task
        defer {
            if searchRequest == request {
                searchTask = nil
                isSearching = false
            }
        }
        do {
            let result = try await task.value
            guard searchRequest == request, selectedSnapshotID == snapshotID else { return }
            globalSearchResults = result.entries
            var notes: [String] = []
            if result.truncated {
                notes.append(result.truncationReason ?? "仅显示部分匹配")
            }
            if !result.failedDirectories.isEmpty {
                notes.append(String(result.failedDirectories.count) + " 个目录无法读取")
            }
            searchNotice = notes.isEmpty ? nil : notes.joined(separator: "，")
        } catch {
            guard searchRequest == request, selectedSnapshotID == snapshotID else { return }
            searchNotice = "搜索未完成，" + error.localizedDescription
        }
    }

    func resetSearchResults() {
        searchTask?.cancel()
        searchTask = nil
        searchRequest = UUID()
        isSearching = false
        globalSearchResults = nil
        searchNotice = nil
    }

    func clearSearch() {
        searchText = ""
        resetSearchResults()
    }

    func goUp() async {
        guard !currentPath.isEmpty else { return }
        let components = pathComponents.dropLast()
        await navigate(to: components.joined(separator: "/"))
    }

    func open(_ entry: FileEntry) async {
        if entry.isDirectory {
            await navigate(to: entry.path)
        } else {
            await preview(entry)
        }
    }

    func preview(_ entry: FileEntry) async {
        guard let snapshotID = selectedSnapshotID, let service else { return }
        previewTask?.cancel()
        let request = UUID()
        previewRequest = request
        selectedEntryID = entry.id
        preview = nil
        func isCurrent() -> Bool {
            previewRequest == request && selectedSnapshotID == snapshotID && selectedEntryID == entry.id
        }
        let limit = 2 * 1024 * 1024
        if entry.size > Int64(limit) {
            preview = FilePreview(entry: entry, snapshotID: snapshotID, kind: .tooLarge,
                                  size: entry.size, modifiedAt: entry.modifiedAt, isTruncated: false)
            previewTask = nil
            return
        }
        let task = Task {
            try Task.checkCancellation()
            return try await service.readTimelineFile(
                snapshotID: snapshotID,
                path: entry.path,
                maxBytes: limit
            )
        }
        previewTask = task
        defer { if previewRequest == request { previewTask = nil } }
        do {
            let data = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    try await task.value
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(30))
                    task.cancel()
                    throw FilePreviewReadError.timedOut
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else {
                    throw CancellationError()
                }
                return first
            }
            guard isCurrent() else { return }
            preview = makePreview(entry: entry, snapshotID: snapshotID, data: data)
        } catch {
            guard isCurrent() else { return }
            if task.isCancelled {
                task.cancel()
                await service.logger.warning("时间机器预览超时：\(entry.path)")
                preview = FilePreview(
                    entry: entry,
                    snapshotID: snapshotID,
                    kind: .error(FilePreviewReadError.timedOut.localizedDescription),
                    size: entry.size,
                    modifiedAt: entry.modifiedAt,
                    isTruncated: false
                )
                return
            }
            await service.logger.warning("时间机器预览失败：\(entry.path) — \(error.localizedDescription)")
            preview = FilePreview(
                entry: entry,
                snapshotID: snapshotID,
                kind: .error(error.localizedDescription),
                size: entry.size,
                modifiedAt: entry.modifiedAt,
                isTruncated: false
            )
        }
    }

    func retryPreview() async {
        guard let entry = preview?.entry else { return }
        await preview(entry)
    }

    private func makePreview(entry: FileEntry, snapshotID: String, data: Data) -> FilePreview {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "bmp", "webp", "ico"]
        if imageExtensions.contains(ext), let image = NSImage(data: data) {
            return FilePreview(entry: entry, snapshotID: snapshotID, kind: .image(image), size: entry.size, modifiedAt: entry.modifiedAt, isTruncated: false)
        }
        let binaryHint = ext == "pdf" || ext == "zip" || ext == "gz" || ext == "png" || ext == "jpg" || ext == "sqlite"
        if let text = String(data: data, encoding: .utf8), !text.isEmpty, !binaryHint, !text.contains("\0") {
            let truncated = data.count >= 2 * 1024 * 1024
            return FilePreview(entry: entry, snapshotID: snapshotID, kind: .text(text), size: entry.size, modifiedAt: entry.modifiedAt, isTruncated: truncated)
        }
        return FilePreview(entry: entry, snapshotID: snapshotID, kind: .binary, size: entry.size, modifiedAt: entry.modifiedAt, isTruncated: false)
    }

    // MARK: - Diff

    func diffCurrentSnapshot() {
        guard let projectID = selectedProjectID,
              let current = selectedSnapshot,
              let older = previousSnapshot else {
            showToast("没有更早的快照可供比较", style: .warning)
            return
        }
        diffContext = DiffContext(projectID: projectID, from: older, to: current)
    }

    func snapshotDiff(_ context: DiffContext) async throws -> SnapshotDiff {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        return try await service.diff(projectID: context.projectID, from: context.from.id, to: context.to.id)
    }

    func fileDiff(context: DiffContext, path: String) async -> FileDiffResult {
        guard let service else {
            return FileDiffResult(path: path, state: .message("服务尚未就绪"), added: 0, removed: 0)
        }
        var fromData: Data?
        var toData: Data?
        var readErrors: [String] = []
        do {
            fromData = try await service.readFile(snapshotID: context.from.id, path: path, maxBytes: 4 * 1024 * 1024)
        } catch {
            readErrors.append("旧版本：\(error.localizedDescription)")
        }
        do {
            toData = try await service.readFile(snapshotID: context.to.id, path: path, maxBytes: 4 * 1024 * 1024)
        } catch {
            readErrors.append("新版本：\(error.localizedDescription)")
        }
        let fromText = fromData.flatMap { String(data: $0, encoding: .utf8) }
        let toText = toData.flatMap { String(data: $0, encoding: .utf8) }
        if fromText == nil, toText == nil {
            return FileDiffResult(
                path: path,
                state: .message(readErrors.isEmpty ? "二进制文件或无法解码的文本" : readErrors.joined(separator: "；")),
                added: 0,
                removed: 0
            )
        }
        if (fromData?.count ?? 0) >= 4 * 1024 * 1024 || (toData?.count ?? 0) >= 4 * 1024 * 1024 {
            return FileDiffResult(path: path, state: .message("文件超过 4 MB，无法在应用内完整比较"), added: 0, removed: 0)
        }
        let old = fromText ?? ""
        let new = toText ?? ""
        if old.components(separatedBy: .newlines).count > 1500 || new.components(separatedBy: .newlines).count > 1500 {
            return FileDiffResult(path: path, state: .message("文件超过 1500 行，无法在应用内并排比较"), added: 0, removed: 0)
        }
        let rows = LineDiff.rows(from: old, to: new)
        let added = rows.filter { $0.right?.kind == .added }.count
        let removed = rows.filter { $0.left?.kind == .removed }.count
        return FileDiffResult(path: path, state: .text(rows), added: added, removed: removed)
    }

    // MARK: - Restore

    func beginRestore(entry: FileEntry?, snapshotID: String?) {
        guard let entry, !entry.path.isEmpty, let project = currentProject,
              let snapshot = selectedSnapshot, snapshot.id == snapshotID, snapshot.projectID == project.id,
              displayEntries.contains(entry) || (preview?.snapshotID == snapshotID && preview?.entry == entry) else {
            showToast("请先选择项目和快照", style: .warning)
            return
        }
        let context = RestoreContext(
            project: project,
            snapshotID: snapshot.id,
            snapshotDate: snapshot.createdAt,
            relativePath: entry.path,
            entryName: entry.name,
            isDirectory: entry.isDirectory
        )
        restoreContext = context
    }

    func beginWholeProjectRestore() {
        guard let project = currentProject, let snapshot = selectedSnapshot, snapshot.projectID == project.id else { return }
        restoreContext = RestoreContext(
            project: project,
            snapshotID: snapshot.id,
            snapshotDate: snapshot.createdAt,
            relativePath: nil,
            entryName: project.name,
            isDirectory: true
        )
    }

    func performRestore(context: RestoreContext, mode: RestoreMode, destination: URL) async -> String? {
        guard let service else { return "服务尚未就绪" }
        do {
            let request = RestoreRequest(
                projectID: context.project.id,
                snapshotID: context.snapshotID,
                relativePath: context.relativePath,
                mode: mode,
                destination: destination
            )
            _ = try await service.restore(request)
            restoreContext = nil
            restoreJobs = (try? await service.restoreJobs(limit: 80)) ?? restoreJobs
            await refreshAll(silent: true)
            showToast("恢复完成", style: .success)
            return nil
        } catch {
            showToast(error.localizedDescription, style: .error)
            return error.localizedDescription
        }
    }

    // MARK: - Verification & cloud

    func verifySelectedSnapshot() async {
        guard let projectID = selectedProjectID, let snapshotID = selectedSnapshotID else { return }
        isBusy = true
        busyLabel = "正在校验快照…"
        defer {
            isBusy = false
            busyLabel = nil
        }
        do {
            let result = try await service?.verifySnapshot(projectID: projectID, snapshotID: snapshotID)
            if result?.outcome == .passed {
                showToast("快照校验通过", style: .success)
            } else {
                showToast(result?.details ?? "校验失败", style: .error)
            }
            await refreshAll(silent: true)
        } catch let pending as SnapshotPublicationPending {
            showToast(pending.localizedDescription, style: .info)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func verifyCloud() async {
        isBusy = true
        busyLabel = "正在校验云端版本…"
        defer {
            isBusy = false
            busyLabel = nil
        }
        do {
            let result = try await service?.verifyCloud()
            if let result {
                showToast(result.outcome == .passed ? "云端校验通过" : result.details, style: result.outcome == .passed ? .success : .error)
            } else {
                showToast("云端镜像未启用", style: .info)
            }
            await refreshAll(silent: true)
        } catch let pending as SnapshotPublicationPending {
            showToast(pending.localizedDescription, style: .info)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    /// CT-105: default is a read-only PREVIEW. Physical deletion requires an
    /// explicit user confirmation (the settings button asks first).
    func cleanupCloud(allowPhysicalDelete: Bool = false) async {
        do {
            let report = try await service?.cleanupCloud(allowPhysicalDelete: allowPhysicalDelete)
            if let report {
                if report.deletedObjects > 0 {
                    showToast("已清理 \(report.deletedObjects) 个对象", style: .success)
                } else if report.plannedDeletes > 0 {
                    showToast(
                        "可清理 \(report.plannedDeletes) 个对象（\(report.plannedGenerationDeletes) 个历史版本）；安全策略下未执行删除",
                        style: .warning
                    )
                } else if let reason = report.skippedReason {
                    showToast("清理已暂停：\(reason)", style: .warning)
                } else {
                    showToast("没有需要清理的对象", style: .success)
                }
            }
            await refreshAll(silent: true)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func loadRecoveryCandidates(
        storageRoot: URL, credential: RepositoryRecoveryCredential, knownICloudRoot: Bool
    ) async throws -> [RecoveryCandidate] {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        guard !credential.isBlank else { throw CodeTimeError.unsupported("请先输入\(credential.displayName)") }
        recoveryImportNotice = nil
        recoveryCandidates = []
        v3RecoveryCandidates = []
        var failures: [String] = []
        do {
            v3RecoveryCandidates = try await service.v3RecoveryCandidates(
                storageRoot: storageRoot, credential: credential, knownICloudRoot: knownICloudRoot
            )
        } catch {
            try Task.checkCancellation()
            failures.append("v3 备份：\(error.localizedDescription)")
        }
        // The legacy (Kopia) format only ever used an app-generated key, so a
        // passphrase or unencrypted credential cannot open it. Skipping the probe
        // is honest: the UI says so instead of reporting a decryption failure.
        if case .recoveryKey(let text) = credential {
            do {
                recoveryCandidates = try await service.cloudRecoveryCandidates(
                    storageRoot: storageRoot, recoveryKeyText: text
                )
            } catch {
                try Task.checkCancellation()
                failures.append("旧版备份：\(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            let detail = failures.joined(separator: "\n")
            if recoveryCandidates.isEmpty && v3RecoveryCandidates.isEmpty {
                throw CodeTimeError.repositoryUnavailable(detail)
            }
            recoveryImportNotice = detail
        }
        return recoveryCandidates
    }

    func verifyV3RecoveryCandidate(
        _ candidate: V3RecoveryProject, storageRoot: URL,
        credential: RepositoryRecoveryCredential, knownICloudRoot: Bool
    ) async throws {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        let candidates = try await service.v3RecoveryCandidates(
            storageRoot: storageRoot,
            credential: credential,
            knownICloudRoot: knownICloudRoot,
            verifyCandidateID: candidate.id
        )
        try Task.checkCancellation()
        guard let verified = candidates.first else {
            throw CodeTimeError.snapshotNotFound(candidate.latestSnapshotID ?? "")
        }
        if let index = v3RecoveryCandidates.firstIndex(where: { $0.id == candidate.id }) {
            v3RecoveryCandidates[index] = verified
        }
    }

    /// §9.5: restore one v3 project on this Mac. The whole project is restored
    /// from cloud chunks and registered locally; no Kopia repository is involved.
    @discardableResult
    func recoverV3Project(
        candidate: V3RecoveryProject,
        storageRoot: URL,
        credential: RepositoryRecoveryCredential,
        destination: URL,
        knownICloudRoot: Bool
    ) async throws -> UUID {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        guard !credential.isBlank else { throw CodeTimeError.unsupported("请先输入\(credential.displayName)") }
        let projectID = try await service.recoverV3Project(
            storageRoot: storageRoot,
            credential: credential,
            candidate: candidate,
            destination: destination,
            knownICloudRoot: knownICloudRoot
        )
        await refreshRecoveryKeyText()
        await refreshAll(silent: true)
        return projectID
    }

    /// Restores the chosen candidate. A previous failed attempt is resumed
    /// automatically by the service (verified objects are never re-downloaded).
    func recoverFromCloud(candidate: RecoveryCandidate, storageRoot: URL, recoveryKey: String) async throws -> Int {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        recoveryImportNotice = nil
        recoveryRestoreJob = nil
        let result = try await service.recoverFromCloud(
            candidate: candidate,
            storageRoot: storageRoot,
            recoveryKeyText: recoveryKey,
            progress: { [weak self] job in
                Task { @MainActor [weak self] in
                    self?.recoveryRestoreJob = job
                }
            }
        )
        recoveryRestoreJob = nil

        var imported = 0
        var failures: [String] = []
        for path in result.sourcePaths {
            do {
                _ = try await service.addRecoveredProject(sourcePath: path)
                imported += 1
            } catch {
                failures.append("\(path)：\(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            recoveryImportNotice = "有 \(failures.count) 个历史项目未能自动登记："
                + failures.joined(separator: "\n")
        }
        await refreshAll(silent: true)
        showToast(
            "云端仓库恢复完成，已登记 \(imported) 个项目；路径缺失的项目仍可浏览与整项目恢复",
            style: failures.isEmpty ? .success : .warning
        )
        return imported
    }

    /// Changes the encryption mode for new versions. Existing versions keep the
    /// protection they were published with.
    func setEncryptionMode(_ mode: RepositoryKeyMode, passphrase: String?) async throws {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        let settings = try await service.setEncryptionMode(mode, passphrase: passphrase)
        self.settings = settings
        await refreshRecoveryKeyText()
        await refreshAll(silent: true)
    }

    /// What this repository actually uses, read from `format.json`.
    func refreshEncryptionMode() async {
        guard let service else { return }
        if let mode = await service.repositoryEncryptionMode(), mode != settings.keyMode {
            settings.keyMode = mode
        }
    }

    func installSecretsFromCloud(storageRoot: URL, recoveryKey: String) async throws {
        guard let service else { throw CodeTimeError.repositoryUnavailable("服务尚未就绪") }
        try await service.installSecretsFromCloud(
            storageRoot: storageRoot,
            recoveryKeyText: recoveryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        secretRecoveryMode = false
        await retryStart()
    }

    func latestRecoveryRestoreJob() async throws -> CloudRestoreJob? {
        guard let service else { return nil }
        return try await service.latestCloudRestoreJob()
    }

    // MARK: - Settings

    func settingsChanged() {
        saveSettingsTask?.cancel()
        saveSettingsTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.persistSettings()
            await self.refreshAll(silent: true)
        }
    }

    /// Saves the local settings. If another process bumped `configRevision` first,
    /// the user's changed fields are re-applied on top of the latest revision
    /// instead of being silently discarded or overwriting the other change.
    private func persistSettings() async {
        guard let service else { return }
        do {
            let saved = try await service.saveSettings(settings)
            settings = saved
            persistedSettings = saved
        } catch {
            do {
                let latest = try await service.currentSettings()
                let merged = try mergeSettings(local: settings, base: persistedSettings, latest: latest)
                let saved = try await service.saveSettings(merged)
                settings = saved
                persistedSettings = saved
            } catch {
                showToast("设置保存失败：\(error.localizedDescription)", style: .error)
            }
        }
    }

    private func mergeSettings(local: AppSettings, base: AppSettings, latest: AppSettings) throws -> AppSettings {
        let encoder = JSONEncoder()
        guard let baseObject = try JSONSerialization.jsonObject(with: encoder.encode(base)) as? [String: Any],
              let localObject = try JSONSerialization.jsonObject(with: encoder.encode(local)) as? [String: Any],
              var latestObject = try JSONSerialization.jsonObject(with: encoder.encode(latest)) as? [String: Any] else {
            return latest
        }
        for (key, localValue) in localObject where !jsonEqual(baseObject[key], localValue) {
            latestObject[key] = localValue
        }
        let data = try JSONSerialization.data(withJSONObject: latestObject)
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    private func jsonEqual(_ lhs: Any?, _ rhs: Any) -> Bool {
        guard let lhs, let rhsObject = rhs as? NSObject else { return false }
        return (lhs as? NSObject)?.isEqual(rhsObject) ?? false
    }

    func completeOnboarding() async {
        do {
            try await service?.completeOnboarding()
            settings.hasCompletedOnboarding = true
            showOnboarding = false
            await refreshAll(silent: true)
        } catch {
            showToast(error.localizedDescription, style: .error)
        }
    }

    func loadRecoveryKey() async {
        await refreshRecoveryKeyText()
        showRecoveryKey = true
    }

    func refreshRecoveryKeyText() async {
        guard let service else { return }
        if let text = try? await service.takeRecoveryKeyText() {
            recoveryKeyText = text
        }
    }

    func copyRecoveryKey() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recoveryKeyText, forType: .string)
        showToast("恢复密钥已复制，请离线保存", style: .success)
    }

    // MARK: - Toast

    func showToast(_ message: String, style: Toast.Style) {
        let toast = Toast(message: message, style: style)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            self.toast = toast
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard let self, self.toast?.id == toast.id else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                self.toast = nil
            }
        }
    }
}
