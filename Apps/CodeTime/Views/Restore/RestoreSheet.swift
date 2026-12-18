import SwiftUI
import AppKit
import SharedModels

/// Retain access to the original URLs returned by a file picker while an
/// asynchronous read, bookmark creation, or staged export is in progress.
@MainActor
func withRestoreAccess<T>(
    _ urls: [URL],
    operation: () async throws -> T
) async rethrows -> T {
    let granted = Set(urls).filter { $0.startAccessingSecurityScopedResource() }
    defer { granted.forEach { $0.stopAccessingSecurityScopedResource() } }
    return try await operation()
}

struct RestoreSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let context: RestoreContext

    @State private var mode: RestoreMode
    @State private var copyDestination: URL?
    @State private var selectedParent: URL?
    @State private var isRestoring = false
    @State private var errorMessage: String?

    init(context: RestoreContext) {
        self.context = context
        _mode = State(initialValue: context.relativePath == nil ? .wholeProject : .copy)
    }

    private var availableModes: [RestoreMode] {
        context.relativePath == nil ? [.wholeProject] : [.copy]
    }

    private var canRestore: Bool {
        !isRestoring && copyDestination != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(CT.accent)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(CT.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.relativePath == nil ? "恢复整个项目" : (context.isDirectory ? "恢复文件夹" : "恢复文件"))
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                    Text("\(context.relativePath ?? context.entryName) · \(CodeTimeFormat.dateTime(context.snapshotDate))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    CTCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("恢复方式")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)
                            Picker("", selection: $mode) {
                                ForEach(availableModes, id: \.self) { option in
                                    Text(option.displayName).tag(option)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()

                            Text(modeDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    CTCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("恢复位置")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .textCase(.uppercase)

                            HStack {
                                Image(systemName: copyDestination == nil ? "folder.badge.questionmark" : "folder")
                                    .foregroundStyle(copyDestination == nil ? .secondary : CT.accent)
                                Text(copyDestination?.path ?? "尚未选择位置")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(copyDestination == nil ? .secondary : .primary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                Spacer()
                                Button("选择…") { chooseDestination() }
                                    .controlSize(.small)
                            }

                            Text("请选择父目录。Temvra 会在此位置创建独立导出。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    CTCard(padding: 16) {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.shield")
                                .foregroundStyle(CT.success)
                            Text("恢复只写入你选择的独立位置，当前项目保持不变。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(CT.danger)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(CT.danger.opacity(0.08)))
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Text(context.project.rootPath)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    performRestore()
                } label: {
                    if isRestoring {
                        HStack { ProgressView().controlSize(.small); Text("恢复中…") }
                    } else {
                        Text("开始恢复")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(CT.accent)
                .disabled(!canRestore)
            }
            .padding(18)
        }
        .frame(width: 620, height: 620)
        .onChange(of: mode) { _ in
            errorMessage = nil
        }
    }

    private var modeDescription: String {
        switch mode {
        case .preview:
            return "只查看历史内容，不写入磁盘。"
        case .copy:
            return context.isDirectory
                ? "只导出所选文件夹及其内容，保留相对路径。"
                : "把历史版本写入你选择的新位置，项目中的当前文件保持不变。"
        case .overwrite:
            return "已禁用：Temvra 对原始项目永久只读，不会覆盖项目中的任何文件。"
        case .wholeProject:
            return "在所选位置创建独立目录，恢复历史版本中的文件与目录结构。"
        }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择恢复位置"
        panel.message = "选择父目录，Temvra 会在其中创建独立导出"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        selectedParent = parent
        let exportID = UUID().uuidString.prefix(8)
        let name = URL(fileURLWithPath: context.entryName).lastPathComponent
        let suffix = mode == .copy && !name.isEmpty && name.utf8.count < 160 ? "-\(name)" : ""
        copyDestination = parent.appendingPathComponent(
            "Temvra-恢复-\(exportID)\(suffix)", isDirectory: mode == .wholeProject
        )
    }

    private func performRestore() {
        guard let destination = copyDestination else { return }
        isRestoring = true
        errorMessage = nil
        let parent = selectedParent
        Task {
            let error = await withRestoreAccess([parent ?? destination]) {
                await model.performRestore(context: context, mode: mode, destination: destination)
            }
            isRestoring = false
            if let error {
                errorMessage = error
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([destination])
                dismiss()
            }
        }
    }
}

struct RestoreHistoryView: View {
    @EnvironmentObject var model: AppModel

    private var projects: [UUID: String] {
        Dictionary(uniqueKeysWithValues: model.projects.map { ($0.id, $0.name) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "恢复记录", subtitle: "选择时间机器中的历史版本，恢复到独立位置。") {
                Button("浏览与恢复") {
                    if let id = model.selectedProjectID ?? model.projects.first?.id {
                        Task { await model.loadWorkspace(projectID: id) }
                    } else {
                        model.selectedSection = .projects
                    }
                }
                .buttonStyle(.borderedProminent)
                Button {
                    Task { await model.refreshAll() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, CT.pagePadding)
            .padding(.top, CT.pagePadding)

            if model.restoreJobs.isEmpty {
                EmptyStateView(
                    symbol: "arrow.down.doc",
                    title: "还没有恢复任务",
                    message: "从时间机器恢复文件或整个项目后，记录会出现在这里。"
                )
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(model.restoreJobs) { job in
                            CTCard(padding: 14) {
                                HStack(spacing: 12) {
                                    Image(systemName: job.status == .completed ? "checkmark.circle.fill" : (job.status == .failed ? "xmark.octagon.fill" : "clock"))
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(job.status.color)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 8) {
                                            Text(job.mode.displayName)
                                                .font(.callout.weight(.semibold))
                                            if let name = projects[job.projectID] {
                                                TagChip(text: name, tint: CT.accent)
                                            }
                                            StatusPill(text: job.status.displayName, color: job.status.color)
                                        }
                                        Text(job.targetPath)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if let error = job.errorMessage {
                                            Text(error)
                                                .font(.caption)
                                                .foregroundStyle(CT.danger)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 2) {
                                        Text(CodeTimeFormat.relative(job.createdAt))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(CodeTimeFormat.time(job.createdAt))
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, CT.pagePadding)
                    .padding(.bottom, CT.pagePadding)
                }
            }
        }
    }
}
