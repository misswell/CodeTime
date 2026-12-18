import SwiftUI
import SharedModels

struct DashboardView: View {
    @EnvironmentObject var model: AppModel

    private var protectedCount: Int {
        model.projects.filter(\.enabled).count
    }

    private var lastBackup: Date? {
        model.projects.compactMap(\.lastBackupAt).max()
    }

    private var recentActivity: [ActivityEvent] {
        Array(model.activity.prefix(7))
    }

    private var projectNames: [UUID: String] {
        Dictionary(uniqueKeysWithValues: model.projects.map { ($0.id, $0.name) })
    }

    // MARK: - Storage metrics
    //
    // The cards used to read `v3Storage` alone, so on the legacy Kopia engine
    // every byte figure rendered as "—" even though the numbers existed. Each
    // metric now resolves through `StorageMetrics`, which picks the best source
    // for the running engine and labels it.

    private var cloudConfigured: Bool {
        model.settings.iCloudEnabled || !(model.settings.localMirrorPath ?? "").isEmpty
    }

    private var newestSnapshotTotals: (files: Int, bytes: Int64)? {
        let complete = model.allSnapshots
            .filter { $0.status == .complete }
            .map { (projectID: $0.projectID, createdAt: $0.createdAt, fileCount: $0.fileCount, totalSize: $0.totalSize) }
        return StorageMetrics.newestSnapshotTotals(from: complete)
    }

    private var localUsage: StorageMetric {
        StorageMetrics.local(
            cloudFirstTotal: model.v3Storage?.localTotalBytes,
            legacyRepositoryBytes: model.repositoryBytes
        )
    }

    private var cloudUsage: StorageMetric {
        StorageMetrics.cloud(
            cloudFirstChunkBytes: model.v3Storage?.indexedChunkBytes,
            publishedBytes: model.cloudSummary?.byteSize,
            cloudConfigured: cloudConfigured
        )
    }

    private var contentUsage: StorageMetric {
        let totals = newestSnapshotTotals
        return StorageMetrics.content(
            cloudFirstBytes: model.v3Storage?.backupContentBytes,
            cloudFirstFiles: model.v3Storage?.backupContentFiles,
            newestSnapshotFiles: totals?.files,
            newestSnapshotBytes: totals?.bytes
        )
    }

    /// A figure that has not been measured yet reads as text, never as a dash
    /// that looks like a rendering failure.
    private func metricValue(_ metric: StorageMetric) -> String {
        guard let bytes = metric.bytes else { return "—" }
        return CodeTimeFormat.bytes(bytes)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                PageHeader(
                    title: "备份概览",
                    subtitle: "所有项目的备份状态、云端容量与最近活动"
                ) {
                    HStack(spacing: 10) {
                        Button {
                            Task { await model.addProject() }
                        } label: {
                            Label("添加项目", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            Task { await model.backupAll() }
                        } label: {
                            Label("全部备份", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.projects.isEmpty)
                    }
                }

                HealthBanner()

                BackupSafetyOverview()

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: 4), spacing: 14) {
                    MetricCard(
                        title: "本地占用",
                        value: metricValue(localUsage),
                        caption: localUsage.caption,
                        symbol: "internaldrive",
                        tint: CT.accent
                    )
                    MetricCard(
                        title: "iCloud 占用",
                        value: metricValue(cloudUsage),
                        caption: cloudUsage.caption,
                        symbol: "icloud.and.arrow.up",
                        tint: CT.mint
                    )
                    MetricCard(
                        title: "备份版本",
                        value: CodeTimeFormat.count(model.totalSnapshotCount),
                        caption: "跨全部项目",
                        symbol: "clock.arrow.circlepath",
                        tint: CT.violet
                    )
                    MetricCard(
                        title: "备份内容",
                        value: metricValue(contentUsage),
                        caption: contentUsage.caption,
                        symbol: "doc.on.doc",
                        tint: CT.success
                    )
                }

                HStack(alignment: .top, spacing: 16) {
                    CTCard {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("项目")
                                    .font(.headline)
                                Spacer()
                                Button("管理项目") {
                                    model.selectedSection = .projects
                                }
                                .buttonStyle(.link)
                            }
                            if model.projects.isEmpty {
                                VStack(spacing: 12) {
                                    Image(systemName: "folder.badge.plus")
                                        .font(.system(size: 30, weight: .light))
                                        .foregroundStyle(.secondary)
                                    Text("添加第一个代码目录")
                                        .font(.callout.weight(.medium))
                                    Text("Temvra 不会修改你的 Git 工作区，也不会要求提交代码。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                    Button("选择目录…") {
                                        Task { await model.addProject() }
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 28)
                            } else {
                                ForEach(model.projects.prefix(8)) { project in
                                    ProjectStatusRow(project: project) {
                                        Task { await model.loadWorkspace(projectID: project.id) }
                                    }
                                    if project.id != model.projects.prefix(8).last?.id {
                                        Divider().opacity(0.6)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)

                    CTCard {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("最近活动")
                                    .font(.headline)
                                Spacer()
                                Button("全部") {
                                    model.selectedSection = .activity
                                }
                                .buttonStyle(.link)
                            }
                            if recentActivity.isEmpty {
                                Text("暂无活动")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 40)
                            } else {
                                ForEach(recentActivity) { event in
                                    ActivityRow(
                                        event: event,
                                        showsProject: true,
                                        projectName: event.projectID.flatMap { projectNames[$0] }
                                    )
                                    if event.id != recentActivity.last?.id {
                                        Divider().opacity(0.5)
                                    }
                                }
                            }
                        }
                    }
                    .frame(width: 390)
                }

                StorageSummaryCard()
            }
            .padding(CT.pagePadding)
        }
        .scrollIndicators(.automatic)
    }
}

struct StorageSummaryCard: View {
    @EnvironmentObject var model: AppModel

    /// Same single confirmation as the Settings card: one "yes" covers the whole
    /// migration, including releasing the old local repository. The upload is
    /// many gigabytes, so it must never start from a stray click.
    @State private var confirmMigration = false

    private var isV3: Bool { model.settings.engineMode == .cloudFirst }

    private var storageLocation: String? {
        if model.settings.iCloudEnabled { return "iCloud Drive" }
        if let path = model.settings.localMirrorPath, !path.isEmpty { return "本地镜像" }
        return nil
    }

    private var storageDescription: String {
        // Legacy engine: this Mac still holds a complete copy because the
        // migration has not run yet. Say that plainly instead of presenting it
        // as the intended design — the target is backups in the cloud and only
        // an index here.
        guard isV3 else { return "尚未迁移：本机仍保存完整加密副本。迁移后只保留索引与有界缓存。" }
        guard let storageLocation else { return "请在设置中选择 iCloud Drive 或本地镜像。" }
        return "备份历史保存在\(storageLocation)。应用数据目录保留索引、下载缓存和受保护的待上传数据。"
    }

    var body: some View {
        CTCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 14) {
                    Image(systemName: isV3 ? "icloud.and.arrow.up" : "internaldrive")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(CT.accent)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(CT.accent.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(isV3 ? "云端优先 · 本地只保留必要数据" : "旧版引擎 · 尚未迁移")
                            .font(.subheadline.weight(.semibold))
                        Text(storageDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isV3 {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(CodeTimeFormat.bytes(model.v3Storage?.localTotalBytes ?? 0))
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                            Text("本地占用 · 含 iCloud 本地副本")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(model.repositoryBytes.map(CodeTimeFormat.bytes) ?? "无法统计")
                                .font(.system(size: 16, weight: .semibold, design: .rounded))
                            Text("去重后占用")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Button("存储设置") {
                        model.selectedSection = .settings
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if let storage = model.v3Storage {
                    let pendingValue = storage.pendingBytes > 0
                        ? CodeTimeFormat.bytes(storage.pendingBytes)
                        : (storage.pendingSnapshotPublishes > 0 ? "确认中" : CodeTimeFormat.bytes(0))
                    let pendingCaption: String = {
                        if storage.pendingTasks > 0 {
                            return "\(storage.pendingTasks) 个任务 · 不可删除"
                        }
                        if storage.pendingSnapshotPublishes > 0 {
                            return "\(storage.pendingSnapshotPublishes) 个版本同步中"
                        }
                        return "没有待上传任务"
                    }()
                    HStack(spacing: 18) {
                        storageItem(
                            "元数据索引",
                            CodeTimeFormat.bytes(storage.metadataBytes),
                            "重建即可恢复"
                        )
                        storageItem(
                            "下载缓存",
                            CodeTimeFormat.bytes(storage.cacheBytes),
                            "可安全清理"
                        )
                        storageItem(
                            "待上传数据",
                            pendingValue,
                            pendingCaption
                        )
                        storageItem(
                            "iCloud 本地副本",
                            CodeTimeFormat.bytes(storage.localCloudBytes),
                            storage.localCloudFiles == 0
                                ? "已全部释放，云端保留"
                                : "\(storage.localCloudFiles) 个文件 · 可释放"
                        )
                        storageItem(
                            "云端备份大小",
                            CodeTimeFormat.bytes(storage.indexedChunkBytes),
                            storageLocation ?? "尚未设置存储位置"
                        )
                        Spacer()
                        if storage.cacheBytes > 0 {
                            Button("清理下载缓存") {
                                Task { await model.clearDownloadCache() }
                            }
                            .controlSize(.small)
                        }
                        if model.hasCloudSyncFailure {
                            Button("重新同步") {
                                Task { await model.retryCloudSyncNow() }
                            }
                            .controlSize(.small)
                        } else if model.hasActiveCloudSync {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("iCloud 同步中")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if storage.pendingTasks > 0 || storage.pendingSnapshotPublishes > 0 {
                            Button("继续同步") {
                                Task { await model.resumePendingUploads() }
                            }
                            .controlSize(.small)
                        }
                    }
                    if storage.isSpoolOversized {
                        Label(
                            "待上传数据已达到软上限。存储位置恢复可用后，Temvra 会继续处理待上传数据。",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                } else if model.repositoryBytes ?? 0 > 0 {
                    // The old local repository is the whole reason this Mac is
                    // holding gigabytes. Offer the migration here, with the size
                    // and the one click that finishes it, instead of a footnote
                    // that sends the user hunting through Settings tabs.
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "arrow.triangle.2.circlepath.icloud")
                            .foregroundStyle(CT.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("本机仍保留旧版完整仓库（\(CodeTimeFormat.bytes(model.repositoryBytes ?? 0))）")
                                .font(.subheadline.weight(.semibold))
                            Text("迁移会把旧历史上传到 iCloud 并校验，然后释放本机仓库，只保留索引与有界缓存。旧版本仍可从 iCloud 恢复。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("开始迁移…") {
                            confirmMigration = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(model.isBusy)
                        .confirmationDialog(
                            "开始迁移到云端优先引擎？",
                            isPresented: $confirmMigration,
                            titleVisibility: .visible
                        ) {
                            Button("开始迁移") {
                                Task { await model.runMigration() }
                            }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text(model.migrationEstimate?.detail
                                 ?? "迁移会把旧历史上传到 iCloud 并校验，然后释放本机仓库，只保留索引与有界缓存；旧版本仍可从 iCloud 恢复。上传期间请不要退出应用。")
                        }
                    }
                }
            }
        }
    }

    private func storageItem(_ title: String, _ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 13, weight: .semibold, design: .rounded))
            Text(caption).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// CT-135: the honest one-glance summary. Local backup, iCloud upload and cloud
/// verification are separate rows — a green local row never implies cloud safety.
private struct BackupSafetyOverview: View {
    @EnvironmentObject var model: AppModel

    private enum RowTone {
        case success
        case progress
        case warning
        case danger
        case secondary

        var color: Color {
            switch self {
            case .success: return CT.success
            case .progress: return CT.accent
            case .warning: return CT.warning
            case .danger: return CT.danger
            case .secondary: return .secondary
            }
        }
    }

    private var localLine: (text: String, tone: RowTone) {
        let enabled = model.projects.filter(\.enabled)
        guard !enabled.isEmpty else { return ("尚未添加项目", .secondary) }
        if enabled.contains(where: { $0.status == .failed }) { return ("有项目备份失败", .danger) }
        if model.hasRunningBackup { return ("正在备份", .progress) }
        if enabled.contains(where: { $0.status == .warning && $0.lastError != nil }) {
            return ("有项目需要关注", .warning)
        }
        if let latest = enabled.compactMap(\.lastBackupAt).max() {
            return ("正常 · 最近 \(CodeTimeFormat.relative(latest))", .success)
        }
        return ("等待首次备份", .secondary)
    }

    private var cloudLine: (text: String, tone: RowTone) {
        guard model.settings.iCloudEnabled else {
            return ("未启用（本地备份不受影响）", .secondary)
        }
        if !model.cloudSetup.isReady {
            return ("\(model.cloudSetup.title) · \(model.cloudSetup.detail)", .secondary)
        }
        let total = model.projects.filter(\.enabled).count
        guard total > 0 else { return ("尚未添加项目", .secondary) }
        let synced = model.projects.filter { $0.enabled && $0.lastCloudState == .synced }.count
        switch model.cloudSyncPhase {
        case .syncing:
            let active = max(1, min(total, total - synced))
            return ("正在同步 iCloud · \(active) 个项目", .progress)
        case .failed(let count):
            return ("iCloud 同步失败 · \(count) 个项目", .warning)
        case .inactive:
            if synced == total { return ("已同步 · \(synced)/\(total) 个项目", .success) }
            if synced == 0 { return ("尚未同步 · 0/\(total) 个项目", .secondary) }
            return ("部分同步 · \(synced)/\(total) 个项目", .warning)
        }
    }

    private var unsyncedProjects: [Project] {
        model.projects.filter {
            $0.enabled && $0.lastCloudState != nil && $0.lastCloudState != .synced
        }
    }

    private var failedCloudCount: Int {
        if case .failed(let count) = model.cloudSyncPhase { return count }
        return 0
    }

    var body: some View {
        CTCard(padding: 16) {
            HStack(alignment: .top, spacing: 24) {
                row(symbol: "internaldrive", title: "本地备份", line: localLine)
                Divider().frame(height: 34)
                row(symbol: "icloud", title: "iCloud", line: cloudLine)
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    if model.settings.iCloudEnabled, model.cloudSetup.isReady {
                        if model.hasActiveCloudSync {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("后台自动同步中")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if model.hasCloudSyncFailure {
                            Text("\(failedCloudCount) 个项目同步失败")
                                .font(.caption)
                                .foregroundStyle(CT.warning)
                            Button("重新同步") {
                                Task { await model.retryCloudSyncNow() }
                            }
                            .controlSize(.small)
                        } else if !unsyncedProjects.isEmpty {
                            Text("\(unsyncedProjects.count) 个项目尚未同步")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("同步 iCloud") {
                                Task { await model.retryCloudSyncNow() }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func row(symbol: String, title: String, line: (text: String, tone: RowTone)) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(line.tone.color)
                .frame(width: 28, height: 28)
                .background(Circle().fill(line.tone.color.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(line.text)
                    .font(.callout)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
    }
}
