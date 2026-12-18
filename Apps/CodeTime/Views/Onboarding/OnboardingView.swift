import SwiftUI
import AppKit
import SharedModels
import CodeTimeCore

/// CT-133: the zero-configuration first-run wizard.
///
/// 保护你的代码项目 → 选择存储位置（自动检测 iCloud）→ 选择项目 → 保存恢复密钥
/// → 首次备份（真实执行，本地与云端状态分开）。
struct OnboardingView: View {
    @EnvironmentObject var model: AppModel

    private enum Step: Int, CaseIterable {
        case storage, projects, encryption, recoveryKey, firstBackup
    }

    @State private var step: Step = .storage
    @State private var acknowledged = false
    @State private var encryptionMode: RepositoryKeyMode = .generated
    @State private var passphrase = ""
    @State private var passphraseConfirmation = ""
    @State private var encryptionError: String?
    @State private var isWorking = false
    @State private var storageError: String?
    @State private var refreshTick = 0

    private var key: String { model.recoveryKeyText }

    private var encryptionChoiceIsValid: Bool {
        switch encryptionMode {
        case .generated, .none:
            return true
        case .passphrase:
            let text = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty
                && text == passphraseConfirmation.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [CT.accent.opacity(0.14), Color(nsColor: .windowBackgroundColor), CT.mint.opacity(0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                Divider()
                Group {
                    switch step {
                    case .storage: storageStep
                    case .projects: projectsStep
                    case .encryption: encryptionStep
                    case .recoveryKey: recoveryStep
                    case .firstBackup: firstBackupStep
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                footer
            }
            .frame(width: 760, height: 700)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.18), radius: 30, y: 14)
        }
        .onAppear {
            if key.isEmpty {
                Task { await ensureKey() }
            }
            Task { await model.refreshCloudSetup() }
        }
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [CT.accent, CT.mint], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 36, height: 36)
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text("Temvra")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                Text("macOS 原生代码时间机器")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.rawValue) { item in
                    Capsule()
                        .fill(item == step ? CT.accent : Color.secondary.opacity(0.2))
                        .frame(width: item == step ? 22 : 7, height: 7)
                        .animation(.spring(response: 0.3), value: step)
                }
            }
        }
        .padding(22)
    }

    private var footer: some View {
        HStack {
            if step == .firstBackup, model.firstBackup.isRunning {
                Button("取消备份") {
                    model.cancelFirstBackup()
                }
                .disabled(model.firstBackup.phase == .cancelling)
            } else if step.rawValue > 0, !isWorking {
                Button("上一步") { step = Step(rawValue: step.rawValue - 1) ?? .storage }
            }
            Spacer()
            if isWorking {
                ProgressView().controlSize(.small)
            }
            Button(primaryTitle) {
                Task { await advance() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(primaryDisabled)
        }
        .padding(20)
    }

    private var primaryTitle: String {
        switch step {
        case .storage: return "继续"
        case .projects: return "继续"
        case .encryption: return "继续"
        case .recoveryKey: return "继续"
        case .firstBackup:
            return model.firstBackup.isRunning ? "在后台继续" : "进入 Temvra"
        }
    }

    private var primaryDisabled: Bool {
        if isWorking { return true }
        switch step {
        case .storage:
            return model.cloudSetup.isChecking
        case .projects:
            return model.projects.isEmpty
        case .encryption:
            return !encryptionChoiceIsValid
        case .recoveryKey:
            return !key.isEmpty && !acknowledged
        case .firstBackup:
            return false
        }
    }

    // MARK: Step 1 — storage

    private var storageStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("保护你的代码项目")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                    Text("Temvra 自动保存项目历史版本，即使误删文件、改错代码或更换 Mac，也能找回之前的版本。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.cloudSetup.isChecking {
                    CTCard(padding: 16) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在检测 iCloud…")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    iCloudCard
                }

                CTCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Image(systemName: "internaldrive")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(CT.accent)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(CT.accent.opacity(0.12)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("仅使用本机备份")
                                    .font(.callout.weight(.semibold))
                                Text("加密备份保存在这台 Mac 上，之后可以随时切换到云端。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("使用本机") {
                                Task { await chooseLocalOnly() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isWorking)
                        }
                    }
                }

                if let storageError {
                    Text(storageError)
                        .font(.caption)
                        .foregroundStyle(CT.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 16) {
                    OnboardingFeature(symbol: "camera", title: "自动快照", detail: "按计划创建，不依赖 Git 提交")
                    OnboardingFeature(symbol: "clock.arrow.circlepath", title: "时间机器", detail: "浏览任意时间点的文件内容")
                    OnboardingFeature(symbol: "icloud", title: "云端灾难恢复", detail: "换机后凭恢复密钥重建仓库")
                }
            }
            .padding(28)
        }
    }

    @ViewBuilder
    private var iCloudCard: some View {
        let status = model.cloudSetup
        CTCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "icloud.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(status.isReady ? CT.accent : .secondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill((status.isReady ? CT.accent : Color.secondary).opacity(0.12)))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("iCloud 云端备份")
                                .font(.callout.weight(.semibold))
                            Text("推荐")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(CT.accent.opacity(0.14)))
                                .foregroundStyle(CT.accent)
                        }
                        Text(status.isReady ? (status.storageRoot?.path ?? "iCloud Drive / CodeTime") : status.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if status.isReady {
                        Button("启用 iCloud 备份") {
                            Task { await chooseICloud() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking)
                    }
                }

                if !status.isReady {
                    if !status.passedChecks.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(status.passedChecks, id: \.self) { check in
                                Label(check, systemImage: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(CT.success)
                            }
                            Label(status.title, systemImage: "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(CT.warning)
                        }
                    }
                    Text(status.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("检测 iCloud 上传") {
                            Task { await model.refreshCloudSetup(verifyUpload: true) }
                        }
                        .controlSize(.small)
                        if status.requiresSystemSettings {
                            Button("打开系统设置") { model.openICloudSystemSettings() }
                                .controlSize(.small)
                        }
                        Text("系统设置 → Apple 账户 → iCloud → iCloud Drive")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    Text("备份位置与目录会自动创建，加密后才同步；无需手动选择文件夹。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: Step 2 — projects

    @State private var suggested: [URL] = []
    @State private var selectedSuggestions: Set<String> = []

    private var projectsStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("选择要保护的代码项目")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                    Text("只读取你选择的目录，不会修改 Git 工作区，也不会要求提交代码。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if !suggested.isEmpty {
                    CTCard(padding: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("在这台 Mac 上发现的项目")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(suggested, id: \.self) { url in
                                let selected = selectedSuggestions.contains(url.path)
                                let added = model.projects.contains { $0.rootPath == url.path }
                                Button {
                                    if selected { selectedSuggestions.remove(url.path) }
                                    else { selectedSuggestions.insert(url.path) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: added ? "checkmark.circle.fill"
                                              : (selected ? "checkmark.square.fill" : "square"))
                                            .foregroundStyle(added ? CT.success : (selected ? CT.accent : .secondary))
                                        Text(url.lastPathComponent)
                                            .font(.callout)
                                        Text(url.path)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        if added {
                                            Text("已添加").font(.caption2).foregroundStyle(CT.success)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(added)
                            }
                            if !selectedSuggestions.isEmpty {
                                Button("添加选中的 \(selectedSuggestions.count) 个项目") {
                                    let urls = suggested.filter { selectedSuggestions.contains($0.path) }
                                    Task {
                                        await model.addProjects(urls: urls)
                                        selectedSuggestions.removeAll()
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                CTCard(padding: 16) {
                    VStack(spacing: 10) {
                        if model.projects.isEmpty {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("还没有添加项目")
                                .font(.callout.weight(.medium))
                        }
                        Button("选择文件夹…（可多选）") {
                            Task { await model.addProject() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, model.projects.isEmpty ? 22 : 6)
                }

                if !model.projects.isEmpty {
                    CTCard(padding: 0) {
                        VStack(spacing: 0) {
                            ForEach(model.projects) { project in
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill").foregroundStyle(CT.accent)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(project.name).font(.callout.weight(.semibold))
                                        Text(project.rootPath)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(CT.success)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                if project.id != model.projects.last?.id { Divider() }
                            }
                        }
                    }
                }

                Text("默认排除 node_modules、构建产物、缓存、日志与 .env 等敏感文件；可在项目设置中查看与调整排除规则。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(28)
        }
        .onAppear {
            if suggested.isEmpty {
                suggested = model.suggestedProjectDirectories()
            }
        }
    }

    // MARK: Step 3 — encryption mode

    private var encryptionStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("选择备份加密方式")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                    Text("这决定备份内容在 iCloud 中的保护方式。之后可以在设置中切换，已发布的版本保持原有保护。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 8) {
                    ForEach(RepositoryKeyMode.allCases, id: \.self) { mode in
                        Button {
                            encryptionMode = mode
                            encryptionError = nil
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: encryptionMode == mode ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 16))
                                    .foregroundStyle(encryptionMode == mode ? CT.accent : Color.secondary)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(mode.displayName)
                                            .font(.callout.weight(.semibold))
                                        if mode == .generated {
                                            Text("推荐")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Capsule().fill(CT.accent.opacity(0.15)))
                                                .foregroundStyle(CT.accent)
                                        }
                                    }
                                    Text(modeExplanation(mode))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(encryptionMode == mode ? CT.accent.opacity(0.08) : Color.primary.opacity(0.03))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(
                                        encryptionMode == mode ? CT.accent.opacity(0.5) : Color.primary.opacity(0.08)
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isWorking)
                    }
                }

                if encryptionMode == .passphrase {
                    CTCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("设置备份口令")
                                .font(.callout.weight(.semibold))
                            SecureField("备份口令", text: $passphrase)
                                .textFieldStyle(.roundedBorder)
                            SecureField("再次输入口令", text: $passphraseConfirmation)
                                .textFieldStyle(.roundedBorder)
                            if !passphrase.isEmpty && passphrase != passphraseConfirmation {
                                Text("两次输入的口令不一致。")
                                    .font(.caption)
                                    .foregroundStyle(CT.danger)
                            }
                            Text("口令不能为空。忘记口令且本机 Keychain 不可用时，云端备份将无法解密。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if encryptionMode == .none {
                    Text("不加密时，任何能访问 iCloud Drive 中 Temvra 目录的人都能读取备份内容。")
                        .font(.caption)
                        .foregroundStyle(CT.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let encryptionError {
                    Text(encryptionError)
                        .font(.caption)
                        .foregroundStyle(CT.danger)
                }
            }
            .padding(28)
        }
    }

    private func modeExplanation(_ mode: RepositoryKeyMode) -> String {
        switch mode {
        case .generated:
            return "程序生成 256 位密钥，并给出恢复密钥。换机时凭恢复密钥恢复。"
        case .passphrase:
            return "用你记得住的口令派生密钥，换机时只需输入同一口令。"
        case .none:
            return "不加密，只压缩并校验完整性。速度最快，但内容对能访问云端目录的人可见。"
        }
    }

    // MARK: Step 4 — recovery key

    private var recoveryStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("保存备份恢复密钥")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                    Text("恢复密钥用于在新的 Mac 上恢复加密备份。建议保存到密码管理器；它不会自动上传到 iCloud。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                CTCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("恢复密钥", systemImage: "key.horizontal.fill")
                                .font(.callout.weight(.semibold))
                            Spacer()
                            Button {
                                if model.recoveryKeyText.isEmpty { model.recoveryKeyText = key }
                                model.copyRecoveryKey()
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Text(key.isEmpty ? "无法读取恢复密钥" : key)
                            .font(.system(size: 14, weight: .medium, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
                        Text("丢失它且本机 Keychain 凭据不可用时，云端备份将无法解密。")
                            .font(.caption)
                            .foregroundStyle(CT.warning)
                    }
                }

                Button {
                    acknowledged.toggle()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: acknowledged ? "checkmark.square.fill" : "square")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(acknowledged ? CT.accent : Color.secondary)
                        Text("我已将恢复密钥保存到安全的位置")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(acknowledged ? CT.accent.opacity(0.10) : Color.primary.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(acknowledged ? CT.accent.opacity(0.55) : Color.primary.opacity(0.10))
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !acknowledged {
                    Text("勾选确认后才能继续（按钮在窗口右下角）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(28)
        }
    }

    // MARK: Step 5 — first backup

    private var firstBackupStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("首次备份")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                    Text(model.settings.iCloudEnabled
                         ? "先创建本地加密快照，再上传到 iCloud。只有上传确认并发布版本清单后才算云端完成。"
                         : "创建本地加密快照。之后可在设置中随时启用 iCloud 备份。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                CTCard(padding: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.firstBackup.phase != .idle {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack {
                                    Text(model.firstBackup.stageTitle)
                                        .font(.callout.weight(.semibold))
                                    Spacer()
                                    Text("\(model.firstBackup.progressPercent)%")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                ProgressView(value: model.firstBackup.fractionCompleted)
                                    .progressViewStyle(.linear)
                                    .tint(CT.accent)
                                    .accessibilityLabel("首次备份进度")
                                    .accessibilityValue("\(model.firstBackup.progressPercent)%")
                            }
                        }
                        progressRow(
                            "本地加密备份",
                            done: [.done, .localDoneCloudPending, .localDoneCloudFailed]
                                .contains(model.firstBackup.phase),
                            active: [.initializing, .snapshot, .uploading, .verifying, .cancelling]
                                .contains(model.firstBackup.phase)
                        )
                        if model.settings.iCloudEnabled {
                            progressRow(
                                "上传到 iCloud 并发布版本",
                                done: model.firstBackup.phase == .done,
                                active: [
                                    .uploading, .verifying, .cancelling,
                                    .localDoneCloudPending,
                                ]
                                    .contains(model.firstBackup.phase)
                            )
                        }
                        if !model.firstBackup.detail.isEmpty {
                            Text(model.firstBackup.detail)
                                .font(.caption)
                                .foregroundStyle(
                                    model.firstBackup.phase == .localDoneCloudFailed
                                        ? CT.warning
                                        : .secondary
                                )
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if [.localDoneCloudPending, .localDoneCloudFailed]
                    .contains(model.firstBackup.phase) {
                    Button("重新同步 iCloud") {
                        Task { await model.retryCloudSyncNow() }
                    }
                    .buttonStyle(.bordered)
                }

                if !model.firstBackup.isRunning,
                   [.idle, .cancelled, .failed].contains(model.firstBackup.phase) {
                    Button("开始首次备份") {
                        model.startFirstBackup()
                    }
                    .buttonStyle(.borderedProminent)
                }

                Text("首次备份会在后台继续。你可以随时进入 Temvra 使用其他功能，也可以安全退出；中断的任务会保留恢复记录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(28)
        }
        .onAppear {
            if model.firstBackup.phase == .idle {
                model.startFirstBackup()
            }
        }
    }

    private func progressRow(_ title: String, done: Bool, active: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(CT.success)
                } else if active {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .frame(width: 18)
            Text(title)
                .font(.callout)
                .foregroundStyle(done ? .primary : .secondary)
            Spacer()
        }
    }

    // MARK: Actions

    private func chooseICloud() async {
        isWorking = true
        storageError = nil
        defer { isWorking = false }
        let ok = await model.enableICloudBackup()
        if ok {
            step = .projects
        } else {
            storageError = "iCloud 未启用：\(model.cloudSetup.detail)"
        }
    }

    private func chooseLocalOnly() async {
        isWorking = true
        storageError = nil
        defer { isWorking = false }
        if model.settings.iCloudEnabled {
            await model.disableICloudBackup()
        }
        step = .projects
    }

    private func advance() async {
        switch step {
        case .storage:
            // "继续" without an explicit choice prefers iCloud when it is ready.
            if model.cloudSetup.isReady && !model.settings.iCloudEnabled {
                await chooseICloud()
            } else {
                step = .projects
            }
        case .projects:
            guard !model.projects.isEmpty else { return }
            step = .encryption
        case .encryption:
            guard encryptionChoiceIsValid else { return }
            await applyEncryptionChoice()
        case .recoveryKey:
            guard acknowledged || key.isEmpty else { return }
            step = .firstBackup
        case .firstBackup:
            if model.firstBackup.phase == .idle {
                model.startFirstBackup()
            }
            await model.completeOnboarding()
        }
    }

    private func ensureKey() async {
        await model.refreshRecoveryKeyText()
    }

    /// Applies the chosen mode before any snapshot exists. On a fresh install
    /// the repository may not have been created yet; the mode is still recorded
    /// so the first backup writes with the chosen key.
    private func applyEncryptionChoice() async {
        isWorking = true
        encryptionError = nil
        defer { isWorking = false }
        do {
            try await model.setEncryptionMode(
                encryptionMode,
                passphrase: encryptionMode == .passphrase ? passphrase : nil
            )
            await model.refreshRecoveryKeyText()
            step = .recoveryKey
        } catch {
            encryptionError = error.localizedDescription
        }
    }
}

struct FirstBackupBackgroundBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let progress = model.firstBackup
        let cloudPhase = model.cloudSyncPhase
        let cloudFailed: Bool = {
            if case .failed = cloudPhase { return true }
            return progress.phase == .localDoneCloudFailed
        }()
        let cloudSyncing: Bool = {
            if case .syncing = cloudPhase { return true }
            return progress.phase == .localDoneCloudPending
        }()
        let showCloudState = !progress.isRunning && (cloudSyncing || cloudFailed)
        let pendingTasks = model.v3Storage?.pendingTasks ?? 0
        let pendingBytes = model.v3Storage?.pendingBytes ?? 0
        let pendingSnapshots = model.v3Storage?.pendingSnapshotPublishes ?? 0
        let queuedTasks = progress.cloudQueuedTasks
        let cloudFraction = queuedTasks > 0
            ? max(0, min(1, 1 - Double(pendingTasks) / Double(queuedTasks)))
            : 0
        let statusText: String = {
            if showCloudState && cloudFailed { return "同步未完成" }
            if showCloudState {
                if queuedTasks > 0 && pendingTasks > 0 {
                    return "\(Int((cloudFraction * 100).rounded()))% · 同步中"
                }
                if pendingTasks > 0 {
                    return "\(pendingTasks) 个对象同步中"
                }
                if pendingSnapshots > 0 {
                    return "\(pendingSnapshots) 个版本同步中"
                }
                return "正在同步"
            }
            return "\(progress.progressPercent)%"
        }()
        let title: String = {
            if showCloudState && cloudFailed { return "iCloud 同步未完成" }
            if showCloudState {
                return progress.phase == .localDoneCloudPending
                    ? "首次本地备份已完成，iCloud 正在后台同步"
                    : "iCloud 正在后台同步"
            }
            if progress.phase == .cancelling { return "正在安全停止首次备份" }
            return "首次备份正在后台运行"
        }()
        let detail: String = {
            if showCloudState && cloudFailed {
                if progress.phase == .localDoneCloudFailed, !progress.detail.isEmpty {
                    return progress.detail
                }
                return "本地备份已安全保存，iCloud 同步尚未完成，可以重新同步。"
            }
            if showCloudState {
                if pendingBytes > 0 {
                    return "已安全暂存 \(CodeTimeFormat.bytes(pendingBytes))，"
                        + "iCloud 正在后台上传并确认云端版本，完成后会自动更新，你可以继续使用 Temvra。"
                }
                if pendingSnapshots > 0 || pendingTasks > 0 {
                    return "本地快照已安全保存，iCloud 正在后台上传并确认云端版本，"
                        + "完成后会自动更新，你可以继续使用 Temvra。"
                }
                return "正在与 iCloud 确认上传状态，完成后会自动更新，你可以继续使用 Temvra。"
            }
            return "\(progress.stageTitle)。\(progress.detail)"
        }()
        let accentColor: Color = showCloudState && cloudFailed ? CT.warning : CT.accent
        let iconName: String = showCloudState && cloudFailed
            ? "exclamationmark.icloud.fill"
            : (showCloudState
               ? "icloud.and.arrow.up.fill"
               : (progress.phase == .cancelling
                  ? "stop.circle.fill"
                  : "arrow.triangle.2.circlepath.circle.fill"))

        let effectiveAccent = showCloudState
            ? accentColor
            : (progress.phase == .cancelling ? CT.warning : CT.accent)

        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(effectiveAccent.opacity(0.13))
                    .frame(width: 30, height: 30)
                Image(systemName: iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(effectiveAccent)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(statusText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(showCloudState && cloudFailed ? CT.warning : .secondary)
                        .lineLimit(1)

                    if showCloudState && cloudFailed {
                        Button("重新同步") {
                            Task { await model.retryCloudSyncNow() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else if !showCloudState {
                        Button("停止") {
                            model.cancelFirstBackup()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(progress.phase == .cancelling)
                    }
                }

                HStack(spacing: 10) {
                    if showCloudState && !cloudFailed {
                        if queuedTasks > 0 && pendingTasks > 0 {
                            ProgressView(value: cloudFraction)
                                .progressViewStyle(.linear)
                                .tint(CT.accent)
                                .frame(width: 150)
                                .accessibilityLabel("iCloud 后台同步进度")
                                .accessibilityValue(
                                    "\(Int((cloudFraction * 100).rounded()))%，"
                                        + "\(pendingTasks) 个加密对象待确认"
                                )
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(CT.accent)
                                .frame(width: 150)
                                .accessibilityLabel("iCloud 后台同步进度")
                        }
                    } else if !showCloudState {
                        ProgressView(value: progress.fractionCompleted)
                            .progressViewStyle(.linear)
                            .tint(effectiveAccent)
                            .frame(width: 150)
                            .accessibilityLabel("首次备份进度")
                            .accessibilityValue("\(progress.progressPercent)%")
                    }

                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(showCloudState && cloudFailed ? CT.warning : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(detail)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.thinMaterial)
    }
}

private struct OnboardingFeature: View {
    var symbol: String
    var title: String
    var detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(CT.accent)
                .frame(width: 28, height: 28)
                .background(Circle().fill(CT.accent.opacity(0.12)))
            Text(title)
                .font(.caption.weight(.semibold))
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
    }
}

struct RecoveryKeySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Label("恢复密钥", systemImage: "key.horizontal.fill")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(model.recoveryKeyText.isEmpty ? "无法读取恢复密钥" : model.recoveryKeyText)
                .font(.system(size: 14, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
            Text("恢复密钥可以解密云端版本清单，并取回 Kopia 仓库密码。请离线保存，不要保存在同一台 Mac 上。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("复制恢复密钥") {
                    model.copyRecoveryKey()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 560)
        .task {
            if model.recoveryKeyText.isEmpty {
                await model.refreshRecoveryKeyText()
            }
        }
    }
}

struct CloudRecoverySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    /// The repository decides which credential it accepts; the sheet lets the
    /// user supply either one and reports a mismatch instead of guessing.
    @State private var credentialKind: CredentialKind = .recoveryKey
    @State private var key = ""
    @State private var passphrase = ""
    @State private var storageRoot: URL?
    @State private var knownICloudRoot = false
    @State private var scanTask: Task<Void, Never>?
    @State private var isVerifying = false
    @State private var isDetecting = false
    @State private var detectMessage = ""
    @State private var didAutoDetect = false
    @State private var isScanning = false
    @State private var hasScanned = false
    @State private var selectedCandidateID: UUID?
    @State private var selectedV3ID: String?
    @State private var isRestoring = false
    @State private var restoreAttempts = 0
    @State private var errorMessage: String?

    private var selectedCandidate: RecoveryCandidate? {
        model.recoveryCandidates.first { $0.id == selectedCandidateID }
    }

    private var selectedV3Candidate: V3RecoveryProject? {
        model.v3RecoveryCandidates.first { $0.id == selectedV3ID }
    }

    private enum CredentialKind: String, CaseIterable {
        case recoveryKey = "恢复密钥"
        case passphrase = "备份口令"
    }

    private var credentialText: String {
        credentialKind == .recoveryKey ? key : passphrase
    }

    private var credential: RepositoryRecoveryCredential {
        credentialKind == .recoveryKey ? .recoveryKey(key) : .passphrase(passphrase)
    }

    private var canScan: Bool {
        storageRoot != nil
            && !credentialText.trimmingCharacters(in: .whitespaces).isEmpty
            && !isRestoring && !isScanning && !isDetecting
    }

    private var canRestore: Bool {
        guard storageRoot != nil, !isRestoring, !isScanning, !isDetecting else { return false }
        if let selectedV3Candidate { return selectedV3Candidate.restorable }
        return selectedCandidate?.isRestorable == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("从云端恢复仓库")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                    Text("用于 Mac 损坏、重装或更换设备后的灾难恢复。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(isScanning ? "停止" : "取消") {
                    if isScanning { scanTask?.cancel() } else { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isRestoring || isDetecting)
            }

            CTCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("iCloud 备份位置")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if isDetecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: storageRoot == nil ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(storageRoot == nil ? CT.warning : CT.success)
                        }
                        Text(storageRoot?.path
                             ?? (detectMessage.isEmpty ? "正在查找 iCloud 备份…" : detectMessage))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(storageRoot == nil ? .secondary : .primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Spacer()
                        Button("重新检测") { Task { await autoDetectStorage() } }
                            .controlSize(.small)
                            .disabled(isRestoring || isScanning || isDetecting)
                    }
                    HStack(spacing: 8) {
                        Text("Temvra 会自动使用 iCloud Drive / CodeTime 数据目录，无需手动选择文件夹。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Button("选择其他目录…") { chooseStorageRoot() }
                            .controlSize(.small)
                            .buttonStyle(.link)
                            .disabled(isRestoring || isScanning || isDetecting)
                    }
                }
            }

            CTCard {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("", selection: $credentialKind) {
                        ForEach(CredentialKind.allCases, id: \.self) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isRestoring || isScanning)

                    if credentialKind == .recoveryKey {
                        TextField("CT1-XXXXX-XXXXX-…", text: $key)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .disabled(isRestoring || isScanning)
                    } else {
                        SecureField("备份口令", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isRestoring || isScanning)
                    }
                    Text(credentialKind == .recoveryKey
                         ? "云端优先备份恢复到独立目录。旧版备份会先重建 Kopia 仓库。"
                         : "口令派生的备份使用你的口令解密；口令不正确时不会读取任何数据。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if hasScanned || isScanning {
                candidateSection
            }

            if let job = model.recoveryRestoreJob {
                restoreProgressCard(job)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(CT.danger)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(CT.danger.opacity(0.08)))
            }

            if let notice = model.recoveryImportNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(CT.warning)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(CT.warning.opacity(0.10)))
            }

            HStack {
                if isScanning {
                    ProgressView().controlSize(.small)
                    Text(isVerifying ? "正在校验数据…" : "正在读取云端版本清单…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !hasScanned {
                    Button("查找可恢复备份") { scan() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canScan)
                } else {
                    if let candidate = selectedV3Candidate, candidate.verification != .unreadable {
                        Button("完整性检查") { verify(candidate) }
                            .disabled(isRestoring || isScanning || isDetecting)
                    }
                    Button(restoreAttempts > 0 ? "重试恢复（续传已验证对象）" : "恢复所选备份") {
                        restore()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canRestore)
                }
            }
        }
        .padding(22)
        .frame(width: 640)
        .onAppear {
            guard !didAutoDetect else { return }
            didAutoDetect = true
            Task { await autoDetectStorage() }
        }
        .onDisappear { scanTask?.cancel() }
        .onChange(of: key) { _, _ in
            if hasScanned { resetCandidates() }
        }
        .onChange(of: passphrase) { _, _ in
            if hasScanned { resetCandidates() }
        }
        .onChange(of: credentialKind) { _, _ in
            if hasScanned { resetCandidates() }
        }
    }

    @ViewBuilder
    private var candidateSection: some View {
        CTCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("可恢复备份")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if hasScanned {
                        Button("重新查找") { scan() }
                            .controlSize(.small)
                            .disabled(isRestoring || !canScan)
                    }
                }

                if isScanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(isVerifying ? "正在下载并校验所选版本…" : "正在校验目录树和数据引用…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if model.recoveryCandidates.isEmpty && model.v3RecoveryCandidates.isEmpty {
                    if errorMessage == nil {
                        Text("没有找到能用此恢复密钥解密的备份。请确认目录与密钥来自同一账号。")
                        .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(model.recoveryCandidates) { candidate in
                                candidateRow(candidate)
                            }
                            ForEach(model.v3RecoveryCandidates) { candidate in
                                v3CandidateRow(candidate)
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                }

                Text("恢复始终选择一份历史版本；对象在恢复时会逐个校验 SHA-256，不会混用不同设备的数据。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func candidateRow(_ candidate: RecoveryCandidate) -> some View {
        let isSelected = candidate.id == selectedCandidateID
        return Button {
            selectedCandidateID = candidate.id
            selectedV3ID = nil
            errorMessage = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? CT.accent : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(candidate.deviceName.isEmpty ? "未命名设备" : candidate.deviceName)
                            .font(.system(size: 12.5, weight: .semibold))
                        if candidate.integrityOK {
                            Label("清单与对象齐全", systemImage: "checkmark.seal.fill")
                                .font(.caption2)
                                .foregroundStyle(CT.success)
                        } else {
                            Label("候选不完整", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(CT.warning)
                        }
                    }
                    Text(candidateSubtitle(candidate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !candidate.projectPaths.isEmpty {
                        // CT-139: "设备 / 时间 / 项目" before anything is downloaded.
                        Text("项目：" + candidate.projectPaths
                            .map { URL(fileURLWithPath: $0).lastPathComponent }
                            .joined(separator: "、"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    if let blocked = candidate.blockedReason {
                        Text(blocked)
                            .font(.caption2)
                            .foregroundStyle(CT.danger)
                    }
                }
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? CT.accent.opacity(0.10) : Color.primary.opacity(0.03))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(isRestoring || !candidate.isRestorable)
        .opacity(candidate.isRestorable ? 1 : 0.65)
    }

    private func candidateSubtitle(_ candidate: RecoveryCandidate) -> String {
        var parts: [String] = []
        if let date = candidate.latestBackupAt {
            parts.append("最近备份 \(CodeTimeFormat.relative(date))")
        } else {
            parts.append("没有可读备份版本")
        }
        parts.append("可读版本 \(candidate.readableGenerationCount)/\(candidate.generationCount)")
        parts.append(CodeTimeFormat.bytes(candidate.repositoryBytes))
        if let version = candidate.kopiaVersion {
            parts.append("Kopia \(version)")
        }
        return parts.joined(separator: " · ")
    }

    /// §9.5: a v3 project can be restored directly, without downloading any
    /// repository. The row is deliberately separate from the Kopia candidates so
    /// the two formats are never mixed.
    private func v3CandidateRow(_ candidate: V3RecoveryProject) -> some View {
        let isSelected = candidate.id == selectedV3ID
        return Button {
            selectedV3ID = candidate.id
            selectedCandidateID = nil
            errorMessage = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? CT.accent : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("云端优先项目 \(candidate.projectID.uuidString.prefix(8))")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("v3")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(CT.accent.opacity(0.14)))
                    }
                    Text(v3Subtitle(candidate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(candidate.detail)
                        .font(.caption2)
                        .foregroundStyle(candidate.restorable ? CT.success : CT.danger)
                }
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? CT.accent.opacity(0.10) : Color.primary.opacity(0.03))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(isRestoring || isScanning || candidate.verification == .unreadable)
        .opacity(candidate.restorable ? 1 : 0.65)
    }

    private func v3Subtitle(_ candidate: V3RecoveryProject) -> String {
        var parts: [String] = []
        if let date = candidate.latestBackupAt {
            parts.append("最近备份 \(CodeTimeFormat.relative(date))")
        }
        parts.append("\(candidate.snapshotCount) 个版本")
        parts.append("\(CodeTimeFormat.count(candidate.latestFileCount)) 个文件")
        parts.append(CodeTimeFormat.bytes(candidate.latestBytes))
        return parts.joined(separator: " · ")
    }

    private func restoreProgressCard(_ job: CloudRestoreJob) -> some View {
        CTCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("恢复进度")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(job.state.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: job.progress)
                HStack {
                    Text("已恢复 \(CodeTimeFormat.count(job.completedFiles)) / \(CodeTimeFormat.count(job.totalFiles)) 个对象")
                    Spacer()
                    Text("\(CodeTimeFormat.bytes(job.completedBytes)) / \(CodeTimeFormat.bytes(job.totalBytes))")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                if let current = job.currentObject {
                    Text(current)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let lastError = job.lastError {
                    Text(lastError)
                        .font(.caption2)
                        .foregroundStyle(CT.danger)
                }
                if job.retryCount > 0 {
                    Text("已续传 \(job.retryCount) 次；已验证的对象不会重复下载。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// CT-136: find the legacy CodeTime data folder in iCloud automatically.
    /// build/account/container cannot be used do we ask the user for a folder.
    private func autoDetectStorage() async {
        isDetecting = true
        defer { isDetecting = false }
        let status = await CloudSetupService.detect(provision: false)
        if status.isReady, let root = status.storageRoot {
            if storageRoot != root || !knownICloudRoot {
                resetCandidates()
            }
            storageRoot = root
            knownICloudRoot = true
            detectMessage = "已找到 iCloud 备份位置"
        } else {
            detectMessage = "\(status.title)：\(status.detail)"
        }
    }

    private func chooseStorageRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "选择 CodeTime 数据目录"
        panel.message = "选择 iCloud Drive 或本地镜像中的 CodeTime 数据文件夹（Temvra 继续沿用）"
        if panel.runModal() == .OK {
            storageRoot = panel.url
            knownICloudRoot = false
            resetCandidates()
        }
    }

    private func resetCandidates() {
        hasScanned = false
        selectedCandidateID = nil
        selectedV3ID = nil
        errorMessage = nil
        model.recoveryCandidates = []
        model.v3RecoveryCandidates = []
        model.recoveryImportNotice = nil
    }

    /// v3 restore writes a fresh project folder; the user picks where it lands.
    private func restoreV3(_ candidate: V3RecoveryProject, storageRoot: URL) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择恢复位置"
        panel.message = "选择恢复项目的父文件夹；Temvra 会在其中创建项目目录"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let destination = parent.appendingPathComponent("Temvra-恢复-\(candidate.projectID.uuidString.prefix(8))")
        isRestoring = true
        errorMessage = nil
        Task {
            do {
                try await withRestoreAccess([storageRoot, parent]) {
                    _ = try await model.recoverV3Project(
                        candidate: candidate,
                        storageRoot: storageRoot,
                        credential: credential,
                        destination: destination,
                        knownICloudRoot: knownICloudRoot
                    )
                }
                isRestoring = false
                dismiss()
            } catch {
                isRestoring = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func scan() {
        guard canScan, let storageRoot else { return }
        resetCandidates()
        isScanning = true
        hasScanned = true
        scanTask = Task {
            defer { isScanning = false }
            do {
                let candidates = try await withRestoreAccess([storageRoot]) {
                    try await model.loadRecoveryCandidates(
                        storageRoot: storageRoot, credential: credential, knownICloudRoot: knownICloudRoot
                    )
                }
                try Task.checkCancellation()
                selectedCandidateID = candidates.first(where: { $0.isRestorable })?.id
                if selectedCandidateID == nil {
                    selectedV3ID = model.v3RecoveryCandidates.first(where: { $0.restorable })?.id
                }
            } catch where Task.isCancelled {
                hasScanned = false
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func verify(_ candidate: V3RecoveryProject) {
        guard canScan, let storageRoot else { return }
        isScanning = true
        isVerifying = true
        errorMessage = nil
        scanTask = Task {
            defer {
                isScanning = false
                isVerifying = false
            }
            do {
                try await withRestoreAccess([storageRoot]) {
                    try await model.verifyV3RecoveryCandidate(
                        candidate, storageRoot: storageRoot, credential: credential,
                        knownICloudRoot: knownICloudRoot
                    )
                }
            } catch where Task.isCancelled {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func restore() {
        guard let storageRoot else { return }
        if let candidate = selectedV3Candidate, candidate.restorable {
            restoreV3(candidate, storageRoot: storageRoot)
            return
        }
        guard let candidate = selectedCandidate, candidate.isRestorable else { return }
        isRestoring = true
        restoreAttempts += 1
        errorMessage = nil
        Task {
            do {
                try await withRestoreAccess([storageRoot]) {
                    if model.secretRecoveryMode {
                        try await model.installSecretsFromCloud(storageRoot: storageRoot, recoveryKey: key)
                    } else {
                        _ = try await model.recoverFromCloud(candidate: candidate, storageRoot: storageRoot, recoveryKey: key)
                    }
                }
                isRestoring = false
                dismiss()
            } catch {
                isRestoring = false
                errorMessage = "恢复未完成：\(error.localizedDescription)。可点击“重试恢复”从已校验的对象继续，无需重新下载。"
                // Refresh persisted counters so the retry card reflects what survived.
                do {
                    if let job = try await model.latestRecoveryRestoreJob() {
                        model.recoveryRestoreJob = job
                    }
                } catch {
                    errorMessage = (errorMessage ?? "") + "\n无法读取上次恢复进度：\(error.localizedDescription)"
                }
            }
        }
    }
}
