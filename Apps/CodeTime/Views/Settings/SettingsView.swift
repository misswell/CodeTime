import SwiftUI
import AppKit
import SharedModels
import BackupEngine
import CodeTimeCore
import Diagnostics

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHeader(title: "设置", subtitle: "云端、加密、性能与诊断")
                .padding(.horizontal, CT.pagePadding)
                .padding(.top, CT.pagePadding)
                .padding(.bottom, 12)

            TabView(selection: $tab) {
                GeneralSettingsView()
                    .tabItem { Label("通用", systemImage: "gearshape") }
                    .tag(0)
                CloudSettingsView()
                    .tabItem { Label("云端", systemImage: "icloud") }
                    .tag(1)
                SecuritySettingsView()
                    .tabItem { Label("安全", systemImage: "lock.shield") }
                    .tag(2)
                PerformanceSettingsView()
                    .tabItem { Label("性能", systemImage: "speedometer") }
                    .tag(3)
                DiagnosticsSettingsView()
                    .tabItem { Label("诊断", systemImage: "stethoscope") }
                    .tag(4)
            }
            .padding(.horizontal, CT.pagePadding)
            .padding(.bottom, CT.pagePadding)
        }
    }
}

struct SettingsCard<Content: View>: View {
    var title: String
    var subtitle: String?
    @ViewBuilder var content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        CTCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                content
            }
        }
    }
}

private struct GeneralSettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                OnlineUpdateSettingsCard()

                SettingsCard(title: "自动备份", subtitle: "后台调度使用“下次应执行时间 + 串行任务”，不会在唤醒后反复补跑。") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("新项目默认频率")
                            Text("添加项目时可单独修改。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: binding(\.globalIntervalMinutes)) {
                            ForEach([15, 30, 60, 120, 240, 480], id: \.self) { minutes in
                                Text(CodeTimeFormat.interval(minutes)).tag(minutes)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                    }
                    Divider()
                    Toggle("启动 Temvra 后检查是否需要补跑", isOn: binding(\.autoBackupOnLaunch))
                    Toggle("使用后台代理（LaunchAgent）", isOn: Binding(
                        get: { model.settings.launchAgentEnabled },
                        set: { value in
                            Task { await model.setLaunchAgent(enabled: value) }
                        }
                    ))
                    Text("代理与主应用通过文件锁选主，同一时刻只有一个进程创建快照。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "校验与诊断") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("周期校验")
                            Text("对最新的云端版本执行完整性校验。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Stepper(value: binding(\.periodicVerificationDays), in: 0...90) {
                            Text(model.settings.periodicVerificationDays == 0 ? "关闭" : "每 \(model.settings.periodicVerificationDays) 天")
                                .font(.callout)
                                .frame(width: 90, alignment: .trailing)
                        }
                    }
                    Toggle("在排除编辑器中显示文件预览", isOn: binding(\.showExcludedPreview))
                }

                SettingsCard(title: "Beta 数据迁移", subtitle: "导入 v1.0.0-beta.1 的数据库与本地仓库；旧目录只读，不会删除。") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("仅在新安装且没有项目时可导入")
                            Text("迁移在下次启动、数据库打开前执行；目标已有数据库会先改名备份。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("选择旧数据目录…") {
                            chooseLegacyData()
                        }
                        .controlSize(.small)
                    }
                    if let notice = model.migrationNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(CT.success)
                    }
                }

                SettingsCard(title: "关于") {
                    HStack {
                        Label(
                            "Temvra \(SoftwareUpdate.shared.currentVersion)",
                            systemImage: "clock.arrow.circlepath"
                        )
                        Spacer()
                    }
                    if let version = model.bootstrap?.kopiaVersion {
                        Text("Kopia：\(version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let repository = model.bootstrap?.repository {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("本机仓库 ID")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(repository.id.uuidString)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { model.settings[keyPath: keyPath] = $0; model.settingsChanged() }
        )
    }

    private func chooseLegacyData() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "选择旧数据目录"
        panel.message = "选择 Beta 版本的 Application Support/CodeTime 数据目录（Temvra 继续沿用）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.requestLegacyMigration(source: url) }
    }
}

private struct CloudSettingsView: View {
    /// CT-105: gates the destructive cloud-cleanup confirmation.
    @State private var showCleanupConfirmation = false
    /// CT-134: advanced options are collapsed for ordinary users.
    @State private var showAdvanced = false
    @State private var isWorking = false
    @State private var migrationPrompt: MigrationPrompt?

    /// One confirmation covers the whole migration, including releasing the old
    /// local repository: a second "release?" question would ask something the
    /// user already decided when they chose to move backups into the cloud.
    private enum MigrationPrompt: String, Identifiable {
        case start
        var id: String { rawValue }
    }

    @EnvironmentObject var model: AppModel

    private var iconState: (symbol: String, color: Color) {
        switch model.cloudSetup.state {
        case .ready: return ("checkmark.circle.fill", CT.success)
        case .checking: return ("arrow.triangle.2.circlepath", .secondary)
        case .unsupportedBuild: return ("exclamationmark.triangle.fill", .secondary)
        default: return ("exclamationmark.triangle.fill", CT.warning)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // MARK: 备份位置（普通用户只需要这一块）
                SettingsCard(
                    title: "备份位置",
                    subtitle: "Temvra 自动管理目录、加密与同步，无需手动选择文件夹。"
                ) {
                    HStack(spacing: 10) {
                        Image(systemName: iconState.symbol)
                            .foregroundStyle(iconState.color)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.backupDestination.displayName)
                                .font(.callout.weight(.semibold))
                            Text(model.settings.iCloudEnabled
                                 ? (model.cloudSetup.isReady
                                    ? "位置：iCloud Drive / CodeTime · 同步：自动"
                                    : model.cloudSetup.detail)
                                 : "加密备份保存在这台 Mac 上")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }

                    if model.cloudSetup.uploadCheck != .notChecked {
                        Text(model.cloudSetup.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !model.settings.iCloudEnabled {
                        HStack(spacing: 8) {
                            Button("启用 iCloud 备份") {
                                Task {
                                    isWorking = true
                                    _ = await model.enableICloudBackup()
                                    isWorking = false
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isWorking || !model.cloudSetup.isReady)
                            Button("检测 iCloud 上传") {
                                Task { await model.refreshCloudSetup(verifyUpload: true) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.cloudSetup.isChecking)
                            if model.cloudSetup.requiresSystemSettings {
                                Button("打开系统设置") { model.openICloudSystemSettings() }
                                    .buttonStyle(.bordered)
                            }
                            Spacer()
                        }
                        if !model.cloudSetup.isReady {
                            Text(model.cloudSetup.title + "：" + model.cloudSetup.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        HStack(spacing: 8) {
                            Button("立即同步") {
                                Task { await model.retryCloudSyncNow() }
                            }
                            .buttonStyle(.bordered)
                            Button("检测 iCloud 上传") {
                                Task { await model.refreshCloudSetup(verifyUpload: true) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(model.cloudSetup.isChecking)
                            if !model.cloudSetup.isReady, model.cloudSetup.requiresSystemSettings {
                                Button("打开系统设置") { model.openICloudSystemSettings() }
                                    .buttonStyle(.bordered)
                            }
                            Spacer()
                            Button("停止使用 iCloud") {
                                Task {
                                    isWorking = true
                                    await model.disableICloudBackup()
                                    isWorking = false
                                }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isWorking)
                        }
                        Text("上传确认并发布版本清单后才会显示「已上传到 iCloud」。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                // MARK: 本机备份
                SettingsCard(
                    title: "本机备份",
                    subtitle: model.settings.engineMode == .cloudFirst
                        ? "云端优先引擎：完整历史在 iCloud，本地只保留索引、有界缓存与受保护的待上传数据。"
                        : "本地仓库始终保留完整副本，云端失败不影响本地数据。"
                ) {
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(CodeTimeFormat.bytes(
                                model.settings.engineMode == .cloudFirst
                                    ? (model.v3Storage?.localTotalBytes ?? 0)
                                    : (model.repositoryBytes ?? 0)
                            ))
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                            Text(model.settings.engineMode == .cloudFirst ? "本地占用（含 iCloud 本地副本）" : "本机仓库占用")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(model.projects.count)")
                                .font(.system(size: 22, weight: .bold, design: .rounded))
                            Text("受保护项目")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("从云端恢复…") { model.showCloudRecovery = true }
                            .buttonStyle(.bordered)
                    }
                }

                if model.settings.engineMode == .cloudFirst {
                    SettingsCard(
                        title: "本地空间与缓存",
                        subtitle: "下载缓存可以安全清理；待上传数据是唯一副本，任何情况下都不会因缓存上限被删除。"
                    ) {
                        if let storage = model.v3Storage {
                            HStack(spacing: 24) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(CodeTimeFormat.bytes(storage.cacheBytes) + " / " + CodeTimeFormat.bytes(storage.cacheBudgetBytes))
                                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    Text("下载缓存")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(CodeTimeFormat.bytes(storage.pendingBytes))
                                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    Text("待上传数据（\(storage.pendingTasks) 个任务）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if storage.pendingSnapshotPublishes > 0 {
                                        Text("\(storage.pendingSnapshotPublishes) 个快照正在同步")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(CodeTimeFormat.bytes(storage.metadataBytes))
                                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    Text("元数据索引")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(CodeTimeFormat.bytes(storage.localCloudBytes))
                                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    Text("iCloud 本地副本（\(storage.localCloudFiles) 个文件）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(CodeTimeFormat.bytes(storage.indexedChunkBytes))
                                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    Text("云端备份大小")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            HStack(spacing: 10) {
                                Picker("缓存策略", selection: Binding(
                                    get: { model.settings.cachePreset },
                                    set: { preset in
                                        Task { await model.applyCachePreset(preset) }
                                    }
                                )) {
                                    ForEach(AppSettings.CachePreset.allCases, id: \.self) { preset in
                                        Text(preset.displayName).tag(preset)
                                    }
                                }
                                .pickerStyle(.menu)
                                .frame(maxWidth: 260)
                                Button("清理下载缓存") {
                                    Task { await model.clearDownloadCache() }
                                }
                                .disabled(storage.cacheBytes == 0)
                                if model.hasCloudSyncFailure {
                                    Button("重新同步") {
                                        Task { await model.retryCloudSyncNow() }
                                    }
                                } else if model.hasActiveCloudSync {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.small)
                                        Text("iCloud 正在后台同步")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } else {
                                    Button("继续同步") {
                                        Task { await model.resumePendingUploads() }
                                    }
                                    .disabled(storage.pendingTasks == 0 && storage.pendingSnapshotPublishes == 0)
                                }
                                Button("释放本地备份副本…") {
                                    Task { await model.releaseLocalCloudCopies() }
                                }
                                .disabled(model.isReleasingLocalCloudCopies)
                                Spacer()
                            }
                            Divider()
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("自动回收本地副本")
                                    Text("仅在 iCloud 备份空闲时释放已确认上传的本地副本，云端版本保留。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Stepper(value: binding(\.scheduler.localReclaimIntervalHours), in: 0...24) {
                                    Text(model.settings.scheduler.localReclaimIntervalHours == 0
                                        ? "关闭"
                                        : "每 \(model.settings.scheduler.localReclaimIntervalHours) 小时")
                                        .font(.callout)
                                        .frame(width: 90, alignment: .trailing)
                                }
                            }
                            Text("释放只作用于 iCloud 已确认上传的备份包，云端副本保留；未上传的数据不会被删除。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let release = model.lastLocalCopyRelease {
                                Text(
                                    "上次释放：释放 \(CodeTimeFormat.bytes(release.releasedBytes))，"
                                    + "\(release.released) 个文件；等待系统释放 \(release.awaitingRelease) 个。"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            }
                            if storage.isSpoolOversized {
                                Text("待上传数据已达到上限，Temvra 会先上传并释放已有批次，再继续写入；只有连不上 iCloud 时才会暂停。这些数据不会被删除。")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        } else {
                            Text("本地空间统计暂不可用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let migration = model.migrationStatus, migration.phase != .complete {
                    SettingsCard(
                        title: "迁移旧备份",
                        subtitle: "旧历史继续保留在 Cloud Format v2；新格式基线验证通过后，一次迁移就会释放旧本地仓库，只保留索引与有界缓存。"
                    ) {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: migration.phase == .blocked
                                  ? "exclamationmark.triangle.fill"
                                  : "clock.arrow.circlepath")
                                .foregroundStyle(migration.phase == .blocked ? CT.warning : CT.accent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(migration.phase.rawValue)
                                    .font(.callout.weight(.semibold))
                                Text(migration.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let estimate = model.migrationEstimate {
                                    Text(estimate.detail)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if migration.legacyLocalBytes > 0 {
                                    Text("旧本地仓库占用：\(CodeTimeFormat.bytes(migration.legacyLocalBytes))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                // The spinner disappears as soon as the attempt ends,
                                // so the card keeps the verdict. Without this the user
                                // comes back to a window that looks untouched and has no
                                // way to tell success from failure.
                                if let outcome = model.migrationOutcome {
                                    MigrationOutcomeRow(outcome: outcome)
                                }
                            }
                            Spacer()
                            if migration.phase == .blocked {
                                Button("重新尝试…") {
                                    migrationPrompt = .start
                                }
                                .buttonStyle(.bordered)
                            } else if migration.phase == .legacyLocalCleanupPending {
                                // Only reachable from a build that stopped to ask a
                                // second time; resuming finishes the cleanup.
                                Button("继续迁移…") {
                                    migrationPrompt = .start
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button("开始迁移…") {
                                    migrationPrompt = .start
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        .confirmationDialog(
                            "开始迁移到云端优先引擎？",
                            isPresented: Binding(
                                get: { migrationPrompt != nil },
                                set: { if !$0 { migrationPrompt = nil } }
                            ),
                            titleVisibility: .visible
                        ) {
                            Button("开始迁移") {
                                migrationPrompt = nil
                                Task { await model.runMigration() }
                            }
                            Button("取消", role: .cancel) { migrationPrompt = nil }
                        } message: {
                            Text(model.migrationEstimate?.detail
                                 ?? "迁移后新备份只保存在 iCloud，本机仅保留索引与有界缓存；旧本地仓库会被释放，旧版本仍可从 iCloud 恢复。")
                        }
                    }
                }

                // MARK: 高级设置
                SettingsCard(title: "高级设置", subtitle: "本地镜像、保留策略、校验与诊断。") {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        VStack(alignment: .leading, spacing: 14) {
                            Divider()
                            mirrorSection
                            Divider()
                            retentionSection
                            Divider()
                            diagnosticsSection
                        }
                        .padding(.top, 6)
                    } label: {
                        Text("展开高级选项")
                            .font(.callout)
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .onAppear {
            Task { await model.refreshCloudSetup() }
        }
    }

    // MARK: Advanced sections

    private var mirrorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本地镜像")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("用于开发与灾难恢复演练；选择本地镜像会停止向 iCloud 发布，但不会删除任何已有备份。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(model.settings.localMirrorPath ?? "未选择")
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("选择…") { chooseMirror() }
                    .controlSize(.small)
                if model.settings.localMirrorPath != nil {
                    Button("清除") {
                        Task { await model.setLocalMirror(nil) }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var retentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("云端容量与保留")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(CodeTimeFormat.bytes(model.cloudSummary?.byteSize ?? 0))
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("\(model.cloudSummary?.objectCount ?? 0) 个不可变对象")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.cloudSummary?.generationCount ?? 0)")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("已发布版本")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            Stepper(value: binding(\.cloudGracePeriodDays), in: 1...365) {
                Text("清理宽限期：\(model.settings.cloudGracePeriodDays) 天")
                    .font(.callout)
                    .frame(width: 160, alignment: .trailing)
            }
            Stepper(value: binding(\.minimumCloudGenerations), in: 2...20) {
                Text("至少保留：\(model.settings.minimumCloudGenerations) 代")
                    .font(.callout)
                    .frame(width: 160, alignment: .trailing)
            }
            HStack(spacing: 10) {
                Button("校验云端版本") { Task { await model.verifyCloud() } }
                    .buttonStyle(.bordered)
                Button("立即清理") { showCleanupConfirmation = true }
                    .buttonStyle(.bordered)
                    .confirmationDialog(
                        "确认物理删除云端旧对象？",
                        isPresented: $showCleanupConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("仅预览（安全）", role: .cancel) {}
                        Button("确认删除", role: .destructive) {
                            Task { await model.cleanupCloud(allowPhysicalDelete: true) }
                        }
                    } message: {
                        Text("iCloud 无法证明其他设备已经看到这些旧版本。删除不可恢复，仅在确认所有设备都不再需要历史版本时执行。")
                    }
                Spacer()
            }
        }
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("iCloud 诊断")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LabeledContent("构建能力") {
                Text(model.buildSupportsICloud ? "支持 iCloud" : "不支持（Beta/Debug 构建）")
                    .font(.caption)
            }
            LabeledContent("容器") {
                Text(CloudSetupService.containerIdentifier)
                    .font(.system(size: 11, design: .monospaced))
            }
            LabeledContent("检测结果") {
                Text(model.cloudSetup.title).font(.caption)
            }
            if !model.cloudDiagnosticSummary.isEmpty {
                Text(model.cloudDiagnosticSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Divider().padding(.vertical, 4)
            HStack {
                Text("最近日志")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("刷新") {
                    Task { await model.reloadLogTail() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if model.recentLogLines.isEmpty {
                Text("暂无日志。迁移或备份后这里会显示最近记录。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                // Monospaced and selectable: this is the only place a sandboxed
                // install can show why a migration stopped.
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.recentLogLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(line.contains("[ERROR]") ? CT.danger : .secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 160)
            }
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { model.settings[keyPath: keyPath] = $0; model.settingsChanged() }
        )
    }

    private func chooseMirror() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "使用此目录"
        panel.message = "选择一个本地镜像目录（建议为空目录）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.setLocalMirror(url) }
    }
}

private struct SecuritySettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                EncryptionModeCard()
                SettingsCard(title: "恢复密钥", subtitle: "恢复密钥等同于云端备份的最高访问凭据，请离线保存。") {
                    HStack {
                        Image(systemName: "key.horizontal.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(CT.warning)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("在全新 Mac 上，只需要恢复密钥与 iCloud 中的 CodeTime 数据目录即可重建仓库。")
                                .font(.callout)
                            Text("恢复密钥保存在本机 Keychain；云端清单使用独立派生的 AES-256-GCM 密钥。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("查看恢复密钥") {
                            Task { await model.loadRecoveryKey() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                SettingsCard(title: "加密模型") {
                    SecurityFact(symbol: "lock.fill", title: "内容加密", detail: "Kopia 使用 AES-256-GCM 加密仓库内容，Temvra 不替换其算法。")
                    SecurityFact(symbol: "key.fill", title: "密钥派生", detail: "云端清单密钥通过 HKDF-SHA256 从恢复密钥与独立 Salt 派生。")
                    SecurityFact(symbol: "checkmark.seal.fill", title: "清单认证", detail: "清单 AAD 绑定仓库 ID 与版本 ID，无法跨版本重放。")
                    SecurityFact(symbol: "externaldrive.badge.checkmark", title: "本地凭据", detail: "Kopia 仓库密码与恢复密钥存入 macOS Keychain（AfterFirstUnlock）。")
                }

                SettingsCard(title: "安全边界", subtitle: "请确认理解以下限制。") {
                    Text("如果恢复密钥丢失，且本机 Keychain 也不可用，Temvra 无法找回 Kopia 仓库密码与备份内容。")
                        .font(.callout)
                        .foregroundStyle(CT.warning)
                    Text("iCloud 报告“已上传”只代表同步完成的信号，不等于异机恢复一定成功；Temvra 需要额外的完整性校验与恢复演练。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Encryption mode for the cloud repository. Three sources are supported:
/// an app-generated key (default), a passphrase the user remembers, and no
/// encryption at all. Switching is lossless: published versions keep the
/// protection they were written with, and only new versions use the new mode.
private struct EncryptionModeCard: View {
    @EnvironmentObject var model: AppModel

    @State private var selection: RepositoryKeyMode = .generated
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var isApplying = false
    @State private var errorMessage: String?
    @State private var showUnencryptedWarning = false

    private var currentMode: RepositoryKeyMode { model.settings.keyMode }
    private var needsConfirmation: Bool { selection != currentMode }

    private var canApply: Bool {
        guard needsConfirmation, !isApplying else { return false }
        if selection == .passphrase {
            let text = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && text == confirmation.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return true
    }

    var body: some View {
        SettingsCard(
            title: "加密方式",
            subtitle: "决定之后新版本如何加密。已发布的版本保持原有保护，不会被重写。"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(RepositoryKeyMode.allCases, id: \.self) { mode in
                    Button {
                        selection = mode
                        errorMessage = nil
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: selection == mode ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selection == mode ? CT.accent : Color.secondary)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(mode.displayName)
                                        .font(.callout.weight(.medium))
                                    if mode == currentMode {
                                        Text("当前")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(CT.accent.opacity(0.15)))
                                            .foregroundStyle(CT.accent)
                                    }
                                }
                                Text(explanation(for: mode))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isApplying)
                }

                if selection == .passphrase && selection != currentMode {
                    VStack(alignment: .leading, spacing: 6) {
                        SecureField("备份口令", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                        SecureField("再次输入口令", text: $confirmation)
                            .textFieldStyle(.roundedBorder)
                        Text("口令只保存在本机 Keychain，用于自动备份时派生密钥。忘记口令且本机 Keychain 不可用时，备份无法解密。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if selection == .none && selection != currentMode {
                    Text("不加密后，任何能访问 iCloud Drive 中 Temvra 目录的人都能直接读取备份内容。已有的加密版本仍受原密钥保护。")
                        .font(.caption)
                        .foregroundStyle(CT.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if needsConfirmation {
                    Text("切换只影响之后创建的版本；旧版本仍用当时的密钥加密，读取时会自动使用对应密钥。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(CT.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Spacer()
                    if isApplying {
                        ProgressView().controlSize(.small)
                    }
                    Button("应用加密方式") {
                        if selection == .none {
                            showUnencryptedWarning = true
                        } else {
                            Task { await apply() }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canApply)
                }
            }
            .alert("确认切换为不加密？", isPresented: $showUnencryptedWarning) {
                Button("取消", role: .cancel) {}
                Button("切换为不加密", role: .destructive) {
                    Task { await apply() }
                }
            } message: {
                Text("之后的新版本会以明文存放，任何能访问 iCloud Drive 中 Temvra 目录的人都能读取。已发布的加密版本不受影响。")
            }
            .onAppear {
                selection = currentMode
            }
            .onChange(of: model.settings.keyMode) { _, newValue in
                if !isApplying { selection = newValue }
            }
        }
    }

    private func explanation(for mode: RepositoryKeyMode) -> String {
        switch mode {
        case .generated:
            return "程序生成 256 位密钥并给出恢复密钥。安全性最高，需要妥善保存恢复密钥。"
        case .passphrase:
            return "用你自己的口令派生密钥。换机时只需记住口令，口令越复杂越安全。"
        case .none:
            return "不加密，只做压缩与完整性校验。适合备份内容本身不敏感、更在意可读性的情况。"
        }
    }

    private func apply() async {
        isApplying = true
        errorMessage = nil
        defer { isApplying = false }
        do {
            try await model.setEncryptionMode(
                selection,
                passphrase: selection == .passphrase ? passphrase : nil
            )
            passphrase = ""
            confirmation = ""
            model.showToast("加密方式已切换为「\(selection.displayName)」", style: .success)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct SecurityFact: View {
    var symbol: String
    var title: String
    var detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(CT.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

private struct PerformanceSettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                SettingsCard(title: "性能模式", subtitle: "并发数只是设计目标，实际吞吐仍取决于磁盘与网络。") {
                    Picker("", selection: binding(\.performance)) {
                        ForEach(PerformanceProfile.allCases, id: \.self) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack(spacing: 18) {
                        PerformanceStat(title: "备份读取并发", value: "\(model.settings.performance.backupParallelism)")
                        PerformanceStat(title: "云端上传并发", value: "\(model.settings.performance.uploadParallelism)")
                        PerformanceStat(title: "开发时干扰", value: model.settings.performance == .eco ? "最低" : (model.settings.performance == .balanced ? "较低" : "较高"))
                    }
                    Toggle("低电量模式下暂停自动备份", isOn: binding(\.pauseOnBattery))
                    Text("节能模式适合笔记本电池供电时使用；自动备份按项目频率由后台调度器轮询执行，睡眠唤醒后只补跑一次，不会为每次写入触发完整扫描。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "本地仓库") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("完整数据副本")
                            Text(model.repositoryBytes.map { "本地 Kopia 仓库占用 \(CodeTimeFormat.bytes($0))，不能视为零本地占用的云备份。" } ?? "暂时无法统计本地仓库占用；这不代表仓库为空。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { model.settings[keyPath: keyPath] = $0; model.settingsChanged() }
        )
    }
}

private struct PerformanceStat: View {
    var title: String
    var value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.035)))
    }
}

private struct DiagnosticsSettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                SettingsCard(title: "系统检查") {
                    ForEach(model.diagnostics.checks, id: \.name) { check in
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: check.passed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(check.passed ? CT.success : CT.warning)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(check.name)
                                    .font(.callout.weight(.medium))
                                Text(check.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                    }
                }

                SettingsCard(title: "维护操作") {
                    HStack(spacing: 10) {
                        Button("校验当前快照") {
                            Task { await model.verifySelectedSnapshot() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.selectedSnapshotID == nil)
                        Button("校验云端") {
                            Task { await model.verifyCloud() }
                        }
                        .buttonStyle(.bordered)
                        Button("清理云端") {
                            Task { await model.cleanupCloud() }
                        }
                        .buttonStyle(.bordered)
                        Button("打开日志目录") {
                            if let url = model.service?.paths.logs {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("校验会读取并验证快照对象；云端清理仅在保留版本引用完整时执行。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "路径") {
                    if let service = model.service {
                        PathRow(title: "应用数据", path: service.paths.root.path)
                        PathRow(title: "任务数据库", path: service.paths.database.path)
                        PathRow(title: "备份仓库", path: model.bootstrap?.repository.path)
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 10)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct PathRow: View {
    var title: String
    var path: String?

    var body: some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)
            Text(path ?? "—")
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer()
        }
    }
}
