# Temvra 在线更新

在线更新采用应用内手动检查、用户确认后安装的方式。Temvra 不会在启动时自动联网检查，也不会静默下载或自动安装。

实现参考本机 ClipNest 的 macOS 在线更新方案，并针对 Temvra 的 Sandbox、LaunchAgent 和共享生命周期锁增加安全门禁。

## 用户流程

1. 从应用菜单或“设置 → 通用 → 在线更新”选择“检查更新”。
2. Temvra 通过 GitHub Releases API 获取 `misswell/CodeTime` 的版本列表。
3. 预发布安装可升级到更新的 beta/rc 或 stable；stable 安装只接受 stable。
4. 用户查看版本和 Release Notes，选择“下载并重启”。
5. ZIP 下载完成后，Temvra 校验 GitHub SHA-256、精确资产名、版本、应用标识、双架构、Developer ID、Hardened Runtime、公证票据和 Gatekeeper。
6. UI 停止接受新任务，并等待应用调度器、恢复任务和 Kopia 子进程安全结束。
7. LaunchAgent 收到独立更新停止请求，释放生命周期共享锁后退出。
8. 独立、非 Sandbox 的 `TemvraUpdater.app` 等待 UI 退出，取得同一生命周期文件的独占锁，确认没有 Temvra 进程仍持有数据。
9. 更新器在同一卷内原子交换应用包，启动新版本并观察其存活；启动失败时原子换回旧版本并重新打开。
10. 更新器作为非 Sandbox 进程，在新版本或回滚后的旧版本通过启动观察后，重启已注册的 LaunchAgent。

## 信任边界

- 更新资产必须命名为 `Temvra-<release-version>-macos-universal.zip`，且下载 URL 必须与对应 GitHub Release 精确一致。
- GitHub 必须返回 `sha256` asset digest；更新同时校验响应中记录的文件大小。
- 当前安装的 Team ID 是信任锚。新包必须带有 Apple Developer ID 证书、相同 Team ID、匹配 Bundle ID `com.codetime.app` 和可执行的 `TemvraUpdater`。
- 更新包中的 `TemvraReleaseVersion` 必须等于 Release tag 的版本，不能用仅含市场营销版本的包冒充 beta/rc。
- ZIP 解压前检查绝对路径、`..`、符号链接和展开大小；解压后再次检查完整应用签名和嵌套代码。
- 更新器不请求管理员权限。应用位于 `/AppTranslocation/`、符号链接路径或不可写目录时拒绝安装。
- 旧版安装没有 `TemvraUpdater.app` 时无法在线自更新。首个包含在线更新功能的版本仍需用户手动安装一次。
- Beta 8 会在启动更新器之前使用旧式 `lipo -verify_arch arm64 x86_64` 校验 universal App。当前 macOS 要求每次只校验一个架构，因此 Beta 8 和 Beta 9 必须手动安装 Beta 10；远端 Release 或后续版本无法修复已经安装的旧客户端。
- 在线更新兼容性验收必须从上一已发布安装包启动，通过完整 UI 流程执行“检查更新 → 下载 → 校验 → 替换”，不能直接调用新版更新器来替代客户端侧预检。

## 并发与数据安全

- 更新停止请求位于可替换数据根之外的 `~/Library/Application Support/.codetime-lifecycle/online-update-request`。
- UI 与 LaunchAgent 都持有 `lifecycle.lock` 共享锁。更新器只在取得独占锁后交换应用，避免备份或恢复写入期间替换二进制。
- UI 先调用调度器 drain 和 `LifecycleCoordinator.prepareForExit`，未确认安全时不会退出。
- 更新失败标记写入 `~/Library/Application Support/CodeTime/update-failure.txt`，下次正常启动时显示；旧版本恢复失败时保留隐藏备份路径。
- 设置保存继续使用 SQLite 配置修订号。存储模式切换在遇到并发修订变更时会重新读取最新记录并重试字段级修改，不能把本地预增量误当成 CAS 期望值。

## 发布门禁

- `TemvraUpdater.app` 位于 `Temvra.app/Contents/Library/LoginItems/`，主程序和更新器都必须包含 `arm64`、`x86_64`。
- `package_beta.sh` 和 `package_release.sh` 从 tag 写入 `TEMVRA_RELEASE_VERSION`，并生成 ZIP/DMG 两份 SHA-256 sidecar。
- `verify_release.sh` 必须验证下载的 ZIP 内更新器存在、签名有效且为 universal。
- `publish_verified_beta.sh` 必须验证 ZIP/DMG sidecar、更新器架构以及 ZIP/DMG 内更新器逐字节一致。
- 发布前在临时安装目录验证：检查更新、拒绝降级、校验失败不替换、安装成功、启动失败回滚、LaunchAgent 停止与重启。
