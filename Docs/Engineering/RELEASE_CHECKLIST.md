# 发布检查清单

## 0. 发布分类

| 标签 | 渠道 | 要求 |
|---|---|---|
| `v1.0.0-beta.11` | 预发布 | 全量回归、候选提交性能及资源报告、Developer ID 签名与公证、同一候选包的真实单 Mac iCloud 往返、在线更新安装与回滚 |
| `v1.0.0-beta.10` | 预发布 | 全量回归、候选提交性能及资源报告、Developer ID 签名与公证、同一候选包的真实单 Mac iCloud 往返、在线更新安装与回滚 |
| `v1.0.0-beta.9` | 预发布 | 全量回归、候选提交性能及资源报告、Developer ID 签名与公证、同一候选包的真实单 Mac iCloud 往返、在线更新安装与回滚 |
| `v1.0.0-beta.8` | 预发布 | 全量回归、候选提交性能及资源报告、Developer ID 签名与公证、同一候选包的真实单 Mac iCloud 往返、在线更新安装与回滚 |
| `v1.0.0-rc.*` | 预发布 | beta 门禁 + Release 构建 + 真实环境验收记录 |
| `v1.0.0` | 正式版 | 全部门禁 + Developer ID + 公证 + stapling + 单 Mac iCloud 验收 |

`Scripts/package_release.sh` 只接受 stable 渠道（`CODETIME_RELEASE_CHANNEL=stable`），要求 tag 与版本一致，并发布阶段校验与候选 ZIP 绑定的单 Mac iCloud 运行证据；手动 workflow 需填写 `version`（beta/rc 还需 `prerelease`），工作流会用解析后的 tag。

Beta 构建运行归档候选包。真实单 Mac 验收通过后，在 `release-acceptance` 归档与候选 ZIP 摘要一致的报告和证据。发布运行手动提供候选构建的 `candidate_run_id`，工作流校验同一提交的两份性能报告并下载原候选安装包。ZIP 中的应用和 DMG 均需通过签名、公证票据和 Gatekeeper 核验。

发布动作只由 `publish-beta` 作业执行（`workflow_dispatch` + `publish_release` + `candidate_run_id`），它跑完 `Scripts/publish_verified_beta.sh` 的整条校验链后才创建 Release。**不要在本机用 `gh release create` / `gh release upload` 手工发布**：那样会绕过签名、公证票据、Gatekeeper、双包二进制一致性和候选包摘要校验，等于把已经验证过的产物换成"看起来一样"的产物。若 `publish-beta` 失败，修脚本后重跑该作业，而不是降级为手工上传。

## 1. 代码与测试门禁

- [ ] `swift build --package-path Packages/CodeTimeKit` 无错误、无新增警告。
- [ ] `Scripts/regression_gate.sh` 输出 `regression gate: PASS`。
- [ ] `Scripts/test.sh` 汇总为 `with 0 failures`。
- [ ] CT-001…CT-044 全部存在（门禁脚本会检查编号）。
- [ ] Schema 迁移（MIG-001/002）通过。
- [ ] 工作区差异已审查，无未提交的调试代码、临时文件或凭据。
- [ ] `git status` 中只包含本任务相关改动。

## 2. 构建

- [ ] Debug 构建通过：`xcodebuild -project CodeTime.xcodeproj -scheme Temvra -configuration Debug build`。
- [ ] Release（未签名/本地签名）构建通过。
- [ ] Release 使用 App Sandbox + Hardened Runtime。
- [ ] `Resources/Kopia/kopia` 为固定版本、universal、已签名。
- [ ] LaunchAgent plist 被打包到 `Contents/Library/LaunchAgents`。
- [ ] `TemvraUpdater.app` 被打包到 `Contents/Library/LoginItems`，主程序与更新器均为 universal。

## 3. Entitlements 与签名

```bash
Scripts/validate_entitlements.sh
Scripts/validate_entitlements.sh path/to/Temvra.app
```

- [ ] Release entitlements 含 iCloud 容器、Keychain Access Group、用户选择文件读写。
- [ ] 普通 Beta 不声明 iCloud；BetaICloud 任务使用专用 Target、Developer ID 描述文件并提供真实 Provider 证据。
- [ ] Kopia entitlements 与嵌套签名有效。
- [ ] `codesign --verify --deep --strict` 通过。
- [ ] Developer ID Application 签名（stable）。
- [ ] `codesign -dv --verbose=4` 显示 Hardened Runtime。
- [ ] `spctl --assess` 通过。

## 4. 公证与 Stapling（stable）

公证凭据任选一种：

- App Store Connect API Key：`APPLE_API_KEY_PATH`（或 `APPLE_API_KEY_BASE64`）+ `APPLE_API_KEY_ID` + `APPLE_API_ISSUER`
- Apple ID：`APPLE_ID` + `NOTARY_PASSWORD`（app-specific password）
- 本机已实测的 `notarytool` profile：`NOTARY_PROFILE`，默认 `codetime-notary`

签名还需要 `DEVELOPMENT_TEAM`。

流程：

```bash
Scripts/package_release.sh
Scripts/verify_release.sh dist/Temvra-<version>.zip
```

- [ ] `notarytool submit --wait` 返回 Accepted。
- [ ] `xcrun stapler staple` 成功。
- [ ] `xcrun stapler validate` 成功。
- [ ] 重新压缩后的 zip 生成 SHA-256 sidecar。
- [ ] `verify_release.sh` 通过（zip 哈希、解压、entitlements、`spctl`、stapler、Kopia 可运行且为 universal）。
- [ ] `verify_release.sh` 通过嵌入更新器存在、签名有效且为 universal。
- [ ] 缺少公证凭据时脚本必须失败，不允许默认放行。

## 5. Kopia 二进制

```bash
Scripts/fetch_kopia.sh
```

- [ ] 固定版本 0.23.1。
- [ ] 下载包 SHA-256 与脚本中固定值一致。
- [ ] 解压后验证版本、架构（arm64 + x86_64）。
- [ ] 已有二进制可用时，验证版本/架构/签名/sidecar；不匹配则重新获取。
- [ ] `Resources/Kopia/kopia.sha256` 与实际文件一致。
- [ ] 未经验证的二进制不得进入 Release。

## 6. CI

- [ ] `Build` 通过。
- [ ] `Unit Tests` 通过。
- [ ] `Integration Tests` 通过。
- [ ] `CloudMirrorStore Tests` 通过。
- [ ] `Recovery Tests` 通过。
- [ ] `Concurrency Tests` 通过。
- [ ] `Security Tests` 通过。
- [ ] `Release Build` 通过。
- [ ] `Entitlements Validation` 通过。
- [ ] `Regression Gate` 通过。
- [ ] 同一候选 SHA 的 10 万文件 Release 性能报告通过，含首次和增量备份的 SQLite 主库、WAL、回滚日志、临时数据库、Spool、Pack 和卷占用采样高水位。涉及备份、恢复、索引或存储性能的改动，或手动开启 `full_performance` 时，还必须包含百万文件报告。
- [ ] 任一关键测试失败都阻止发布。

## 7. 真实环境验收（Stable）

- [ ] 使用签名候选包在一台 Mac 上完成真实上传、Provider 确认、驱逐、重下载和完整恢复 SHA-256 校验。
- [ ] 验证上传与恢复中断、应用重启、GC 与空间预算。
- [ ] 用 [单 Mac 验收流程](../releases/SINGLE_MAC_ACCEPTANCE_TEMPLATE.md) 生成证据包，`Scripts/require_single_mac_acceptance.sh <tag>` 通过。
- [ ] 验证真实 Keychain 跨签名迁移、旧版升级与回退、重装和目录授权。
- [ ] 用启用 App Sandbox 的签名包和测试项目验证换机恢复。通过选择器选取应用容器外的备用存储目录，等待快速发现和完整校验完成。保存配置后退出并重新打开，再从同一目录读取历史。
- [ ] 分别将单文件和整个项目导出到通过选择器授权的应用容器外父目录。确认异步任务结束后导出内容的 SHA-256 与原始数据一致，且原始目录未被修改。
- [ ] 单独记录跨 Mac 同步与恢复实测。

保存设备、macOS 版本、构建号及运行日志。按实际结果标记每项状态。

## 8. 发布后

- [ ] 附上 SHA-256 sidecar 与签名/公证验证结果。
- [ ] 发布说明列出已知限制（见 `KNOWN_LIMITATIONS.md`）。
- [ ] 保留上一版本安装包与校验值，支持回退。
- [ ] 监控启动失败、迁移失败、iCloud 同步失败日志。

## 9. 在线更新

- [ ] “检查更新…”只由用户触发，不执行后台自动检查、静默下载或自动安装。
- [ ] beta 安装可发现更新 beta/rc/stable，stable 安装只发现更新 stable。
- [ ] 从上一已发布安装包启动并走完整客户端 UI 路径完成更新；不得只直接调用新版更新器。
- [ ] 在线更新算法变更时核对旧客户端是否能跨越该版本；客户端已固化缺陷无法远端修复时，在 Release Notes 明确手动迁移步骤。
- [ ] GitHub Release asset 必须包含精确的名称、大小和 `sha256` digest。
- [ ] 错误名称、错误 URL、缺失 digest、降级版本和修改后的签名均在替换前拒绝。
- [ ] 下载后验证应用标识、`TemvraReleaseVersion`、arm64/x86_64、Developer ID、Hardened Runtime、公证票据和 Gatekeeper。
- [ ] 客户端预检在 App Sandbox 内通过（带沙盒 entitlement 的 harness 或真实应用）；非沙盒命令行复现不计。
- [ ] 更新器从已安装 App 的 `Contents/Library/LoginItems/` 原位启动。沙盒写入的副本会被系统隔离、转置并拒绝执行，不能用容器内的副本代替。
- [ ] 交接后应用在更新器的等待时限（45 秒）内真正退出。更新面板未收起时 AppKit 拒绝终止应用，验收时确认日志中没有 “App termination blocked by modal sheet”。
- [ ] 更新器经系统启动后拿得到任务。沙盒客户端的启动参数不会被转发，任务描述通过生命周期目录里的文件交接；`open --args` 能传参，不能代替真实流程。
- [ ] 更新包由沙盒客户端真实解压，安装后的新包不含 `com.apple.quarantine`；命令行解压的包不携带隔离标记，不能替代该项验收。
- [ ] 安装前等待应用任务、Kopia 子进程和 LaunchAgent 安全退出，并取得生命周期独占锁。
- [ ] 新版本启动失败时恢复旧应用；恢复失败时保留旧版本隐藏备份并显示路径。
- [ ] 在临时安装副本验证成功更新、启动失败回滚和设置修订冲突重试。


## 第六轮门禁（CT-100 / CT-114）

- [ ] `Scripts/regression_gate.sh` 通过（索引 CT-001…CT-116，required 不可跳过，CrashChild 已构建）。
- [ ] `CI` 工作流的 10 个检查步骤全部通过，并归档同一次运行自动生成的 `codetime-regression.json`。报告的 SHA 与候选提交相符。
- [ ] Candidate 构建不依赖验收报告（`Scripts/package_release.sh` 不再调用 `require_icloud_acceptance.sh`）。
- [ ] 验收报告提交在 **`release-acceptance` 分支**（不在发布 tag 的源 commit 中）。
- [ ] Acceptance 作业下载**同一个不可变 Candidate**，`EXPECTED_ARTIFACT_SHA` 与报告 SHA-256 精确匹配。
- [ ] `publish-stable` 先 checkout 再读取 `Docs/releases/<tag>.md`（CT-100）。
- [ ] 手动 `workflow_dispatch` 必须提供存在的 `release_tag`，且指向本次构建 commit（`validate_release_tag.sh`）。
