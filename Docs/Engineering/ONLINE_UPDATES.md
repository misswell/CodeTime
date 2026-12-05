# Temvra 在线更新

在线更新采用应用内手动检查、用户确认后安装的方式。Temvra 不会在启动时自动联网检查，也不会静默下载或自动安装。

实现参考本机 ClipNest 的 macOS 在线更新方案，并针对 Temvra 的 Sandbox、LaunchAgent 和共享生命周期锁增加安全门禁。

## 用户流程

1. 从应用菜单或“设置 → 通用 → 在线更新”选择“检查更新”。
2. Temvra 通过 GitHub Releases API 获取 `misswell/CodeTime` 的版本列表。
3. 预发布安装可升级到更新的 beta/rc 或 stable；stable 安装只接受 stable。
4. 用户查看版本和 Release Notes，选择“下载并重启”。
5. ZIP 下载完成后，沙盒内的 Temvra 校验 GitHub SHA-256、精确资产名、ZIP 条目、版本、应用标识、双架构和 Developer ID 签名。
6. UI 停止接受新任务，并等待应用调度器、恢复任务和 Kopia 子进程安全结束。
7. LaunchAgent 收到独立更新停止请求，释放生命周期共享锁后退出。
8. 客户端把任务描述写入生命周期目录的 `online-update-job.json`，从已安装 App 包内原位启动独立、非 Sandbox 的 `TemvraUpdater.app`，随后收起更新面板并退出。更新器读取任务描述，等待 UI 退出，取得同一生命周期文件的独占锁，确认没有 Temvra 进程仍持有数据。
9. 更新器重新校验应用标识、版本、双架构、Developer ID 签名、公证票据和 Gatekeeper，清除新包上的隔离标记，在同一卷内原子交换应用包，启动新版本并观察其存活；启动失败时原子换回旧版本并重新打开。
10. 更新器作为非 Sandbox 进程，在新版本或回滚后的旧版本通过启动观察后，重启已注册的 LaunchAgent。

## 信任边界

- 更新资产必须命名为 `Temvra-<release-version>-macos-universal.zip`，且下载 URL 必须与对应 GitHub Release 精确一致。
- GitHub 必须返回 `sha256` asset digest；更新同时校验响应中记录的文件大小。
- 当前安装的 Team ID 是信任锚。新包必须带有 Apple Developer ID 证书、相同 Team ID、匹配 Bundle ID `com.codetime.app` 和可执行的 `TemvraUpdater`。
- 更新包中的 `TemvraReleaseVersion` 必须等于 Release tag 的版本，不能用仅含市场营销版本的包冒充 beta/rc。
- ZIP 解压前检查绝对路径、`..`、符号链接和展开大小；解压后再次检查完整应用签名和嵌套代码。
- 更新器不请求管理员权限。应用位于 `/AppTranslocation/`、符号链接路径或不可写目录时拒绝安装。
- 更新器收到无效参数时，日志会写明被拒绝的检查项和涉及的本地路径，便于定位交接失败。
- 旧版安装没有 `TemvraUpdater.app` 时无法在线自更新。首个包含在线更新功能的版本仍需用户手动安装一次。
- 客户端预检运行在 App Sandbox 内，只能使用沙盒允许的手段：沙盒对解压到容器内的文件一律拒绝 `access(X_OK)`，`/usr/bin/lipo` 和 `xcrun stapler` 在沙盒内无法执行。因此客户端用权限位和进程内解析 Mach-O 头判断可执行文件与双架构，`stapler validate` 和 `spctl --assess` 只由非沙盒更新器在替换前执行。
- Beta 8 至 Beta 11 的客户端预检在沙盒内必然以“更新包中的应用标识、版本或架构不正确”失败：它用 `isExecutableFile` 判断解压后的主程序和更新器，而沙盒对容器内文件恒定返回不可执行，尚未走到架构检查。这些版本必须手动安装首个修正该预检的版本；远端 Release 无法修复已经安装的旧客户端。
- 沙盒给它创建的每个文件加上 `com.apple.quarantine`（`LSQuarantineTypeSandboxed`），与文件是否来自下载无关。内核拒绝执行这类文件，LaunchServices 启动带隔离标记的 App 时会先转置到随机只读路径，`FileManager.copyItem` 还会把标记带到副本上。因此客户端不把更新器复制到容器再启动，而是从已安装 App 的 `Contents/Library/LoginItems/` 原位启动；更新器的路径校验要求它必须位于目标 App 内。Beta 8 至 Beta 11 仍然复制后启动，即使预检通过，系统也会以 “TemvraUpdater.app could not be launched” 拒绝。
- 更新器把客户端解压的新包复制到安装位置时，隔离标记随副本进入新包，新 App 及其内置的 `kopia` 都会受影响。更新器在签名、公证票据和 Gatekeeper 校验全部通过之后、原子交换之前清除新包上的 `com.apple.quarantine`。
- 沙盒应用经 LaunchServices 启动另一个 App 时，系统通过 CoreServicesUIAgent 代为启动，并且不转发启动参数：更新器收到的参数个数是 0。因此客户端把任务描述写入生命周期目录，更新器在没有启动参数时读取它，读取后立即删除；超过 10 分钟的任务描述视为过期。启动参数只保留为直接调用更新器时的兼容方式，不能用 `open --args` 的结果代替真实流程的验证。
- 更新器以同一开发者团队签名并经系统启动，才能访问沙盒容器里的更新包和生命周期文件；作为终端子进程直接运行时归属为终端，会被系统拒绝。
- 更新面板在安装期间禁止交互式关闭，而 AppKit 在这类面板未收起时会拒绝终止应用。更新器只等待 UI 进程 45 秒，所以客户端在交接后必须先收起面板再退出；退出仍被拒绝时在数秒内直接结束进程，因为此时任务已经排空、生命周期锁已经释放。
- 在线更新兼容性验收必须从上一已发布安装包启动，通过完整 UI 流程执行“检查更新 → 下载 → 校验 → 替换”，不能直接调用新版更新器来替代客户端侧预检。

## 并发与数据安全

- 更新停止请求位于可替换数据根之外的 `~/Library/Application Support/.codetime-lifecycle/online-update-request`。沙盒应用经 LaunchServices 启动更新器时启动参数不会被转发，所以任务描述也写入同一目录的 `online-update-job.json`，更新器读取后立即删除，超过 10 分钟未被读取即视为过期。
- UI 与 LaunchAgent 都持有 `lifecycle.lock` 共享锁。更新器只在取得独占锁后交换应用，避免备份或恢复写入期间替换二进制。
- 进程退出后 LaunchServices 仍会把它报告为运行中一小段时间。更新器确认 UI 进程已经退出之后，「没有 Temvra 进程在运行」的检查不再计入这个父进程，其他进程最多等待 10 秒，否则会把刚刚退出的父进程误判为仍在运行并放弃更新。
- UI 先调用调度器 drain 和 `LifecycleCoordinator.prepareForExit`，未确认安全时不会退出。
- 更新失败标记写入 `~/Library/Application Support/CodeTime/update-failure.txt`，下次正常启动时显示；旧版本恢复失败时保留隐藏备份路径。
- 设置保存继续使用 SQLite 配置修订号。存储模式切换在遇到并发修订变更时会重新读取最新记录并重试字段级修改，不能把本地预增量误当成 CAS 期望值。

## 发布门禁

- `TemvraUpdater.app` 位于 `Temvra.app/Contents/Library/LoginItems/`，主程序和更新器都必须包含 `arm64`、`x86_64`。
- `package_beta.sh` 和 `package_release.sh` 从 tag 写入 `TEMVRA_RELEASE_VERSION`，并生成 ZIP/DMG 两份 SHA-256 sidecar。
- `verify_release.sh` 必须验证下载的 ZIP 内更新器存在、签名有效且为 universal。
- `publish_verified_beta.sh` 必须验证 ZIP/DMG sidecar、更新器架构以及 ZIP/DMG 内更新器逐字节一致。
- 发布前在临时安装目录验证：检查更新、拒绝降级、校验失败不替换、安装成功、启动失败回滚、LaunchAgent 停止与重启。
- 客户端预检必须在 App Sandbox 内验证（带沙盒 entitlement 的 harness 或真实应用）。非沙盒命令行复现无法暴露沙盒内的 `access(X_OK)` 与 `xcrun` 限制，不能作为依据。
- 更新包必须先由沙盒客户端真实解压，再交给真实更新器替换。直接用命令行解压的包不带隔离标记，无法暴露更新器启动被拒和新包被转置的问题；验收时确认安装后的新包不含 `com.apple.quarantine`。
