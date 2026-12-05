import AppKit
import OnlineUpdate
import SwiftUI

struct OnlineUpdateSettingsCard: View {
    @ObservedObject private var updater = SoftwareUpdate.shared

    var body: some View {
        SettingsCard(
            title: "在线更新",
            subtitle: "手动检查 GitHub Release，确认后下载、校验并安全安装。"
        ) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前版本")
                    Text(updater.currentVersion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("检查更新…") {
                    updater.check()
                }
                .disabled(updater.isBusy)
            }
            Text("更新包必须来自当前 Temvra 开发者、通过 Apple 公证，并在替换前再次验证；新版本启动失败时会恢复旧版本。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct SoftwareUpdateView: View {
    @ObservedObject var updater: SoftwareUpdate
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.app.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(CT.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Temvra 在线更新")
                        .font(.title2.bold())
                    Text("已安装版本 \(updater.currentVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            status

            if let release = updater.release,
               !release.notes.isEmpty,
               !updater.isBusy {
                ScrollView {
                    Text(release.notes)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 220)
            }

            Divider()
            HStack {
                Link("查看全部版本", destination: TemvraUpdateIdentity.releasesURL)
                Spacer()
                if updater.isBusy {
                    if updater.state != .installing {
                        Button("取消") {
                            updater.cancel()
                        }
                    }
                } else {
                    Button("关闭") {
                        updater.showUpdate = false
                    }
                    if updater.release != nil {
                        Button("下载并重启") {
                            updater.downloadAndInstall(
                                prepareForInstall: {
                                    try await model.prepareForOnlineUpdate()
                                },
                                cancelPreparation: {
                                    model.cancelOnlineUpdatePreparation()
                                }
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(updater.state != .available || !model.canPrepareForOnlineUpdate)
                    } else {
                        Button("重新检查") {
                            updater.check()
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(updater.isBusy)
    }

    @ViewBuilder
    private var status: some View {
        switch updater.state {
        case .idle, .checking:
            ProgressView("正在检查更新…")
        case .current:
            Label("当前已是最新版本。", systemImage: "checkmark.circle")
        case .available:
            if let release = updater.release {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Temvra \(release.version) 可用。")
                        .font(.headline)
                    Text("Temvra 会先下载并验证更新，再等待备份任务安全结束并重启。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !model.canPrepareForOnlineUpdate {
                        Text(model.onlineUpdateBlockReason)
                            .font(.caption)
                            .foregroundStyle(CT.warning)
                    }
                }
            }
        case .downloading:
            ProgressView("正在下载更新…")
        case .preparing:
            ProgressView("正在校验签名、公证和版本…")
        case .installing:
            ProgressView("正在等待任务结束并安装更新…")
        case .failed:
            Label(
                updater.errorMessage ?? "在线更新未完成。",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(CT.warning)
            .textSelection(.enabled)
        }
    }
}
