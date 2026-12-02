# 真实 iCloud 验收状态

最近一次实测为 2026-12-02 22:50。**开发签名已验证，单 Mac 上传受阻。**

| 单 Mac 检查 | 最新实测 |
|---|---|
| BetaICloud 开发签名 | 使用匹配的 Apple Development 描述文件，App 包含 `iCloud.com.codetime.app` 与 `CloudDocuments` 权限 |
| 账户与容器 | `ubiquityIdentityToken=true`，容器路径可解析 |
| Provider 上传 | 22:10 和 22:45 两次复测（含 `icloud-container-environment=Development` 构建）均在首次状态轮询返回 `NSCocoaErrorDomain 4355`；1 KiB、256 KiB、1 MiB、2 MiB 探针结果相同，探针已清理 |
| 驱逐、重新下载与恢复 SHA-256 | 等待上传确认，未执行候选包往返验收 |

## 2026-12-02 22:10–22:50 复测

- 原签名包：2 MiB 探针在首次 `ubiquitousItemUploadingError` 读取时即为 `NSCocoaErrorDomain 4355`，未进入上传等待。
- 在隔离源码副本中加入 `com.apple.developer.icloud-container-environment=Development` 后重新签名，`codesign --verify --deep --strict` 通过，但 2 MiB 探针仍为 4355，排除环境键缺失。
- 用同一签名包分别写入 1 KiB、256 KiB、1 MiB、2 MiB，四种大小全部在首次轮询返回 4355，排除文件大小或上传限流。
- `brctl status`/`brctl dump iCloud.com.codetime.app` 显示 CloudDocs 已 caught-up（最后同步 20:42），可用配额 1,665,958,728,875 B，无待上传项，`uploadError`/`syncUpError` 均为 none。系统 iCloud Drive 正常，失败发生在第三方 App ubiquity 容器的上传受理阶段。
- 结论：本地代码、签名、容器路径和账户令牌均已验证；剩余阻塞只能由账户持有人处理，不能通过修改代码绕过。
- 原始日志：`TestArtifacts/stage3-icloud-selftest-retry-20261202T2210.log`、`TestArtifacts/stage3-icloud-selftest-dev-env-20261202T2245.log`、`TestArtifacts/icloud-selftest-size-sweep-20261202T2255.log`。

Beta 6 和 Stable 按[单 Mac 验收模板](../releases/SINGLE_MAC_ACCEPTANCE_TEMPLATE.md)验证实际签名候选包。跨 Mac 验收单独记录，可在单 Mac 闭环后执行。本地镜像测试作为独立结果归档。 [开发签名与探测记录](KNOWN_LIMITATIONS.md)

## 2026-11-11 历史诊断与双 Mac 流程

以下前置条件表保留当时各次排查的原始结论。签名与上传的当前状态见上表。

> 接受 Apple Developer Program License Agreement 是 Account Holder 的法律行为，
> Agent 不得代为接受。以下阻塞必须由用户本人完成。

本文件记录真实环境验收的前置条件、已执行检查与原始证据。任何前置条件未满足时，
不得将本项标记为通过，也不得用本地镜像/模拟环境替代。

## 1. 前置条件检查

| 前置条件 | 当前结果 | 证据 |
|---|---|---|
| 本机有 Apple 代码签名身份 | 通过：Apple Development、Apple Distribution、Developer ID 三条有效身份 | `security find-identity -v -p codesigning` |
| Xcode 可见开发团队 | 部分：`com.apple.dt.Xcode` 可见 team `U8U443D7ZL` | `defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier` |
| Xcode 命令行有可用账号 | **失败**：`xcodebuild -allowProvisioningUpdates` 报 `No Accounts` | `xcodebuild-automatic-signing-blocked-20261111.log` |
| 带 iCloud feature 的 provisioning profile | **失败**：无 `com.codetime.app` 的 Mac Development/Developer ID profile；BetaICloud 构建报 “requires a provisioning profile with the iCloud feature” | `betaicloud-provisioning-blocked-20261111.log` |
| Apple Developer Program License Agreement | **通过**：2026-11-11T13:52Z 后 `asc bundle-ids list` 可用 | `asc bundle-ids list` |
| Bundle ID `com.codetime.app` | **通过**：已创建，resource `33UYTPSVJB` | `asc bundle-ids` |
| ICLOUD capability | **通过**：已启用 `ICLOUD_VERSION=XCODE_6` | `asc bundle-ids capabilities list` |
| Mac Development provisioning profile | **部分**：profile ACTIVE，但 container 数组为空 | `Scripts/configure_icloud_signing.sh --check-only` |
| iCloud Container `iCloud.com.codetime.app` | **通过**：已在 Developer Portal 创建并关联 | `configure_icloud_signing.sh` 输出 |
| BetaICloud 签名 | **通过**：`ICLOUD_SIGNING_READY`，profile/App entitlement 均含容器 | `icloud-signing-ready-20261111.log` |
| 签名 App 容器访问 | **通过**：容器路径可解析，`ubiquityIdentityToken=true` | `icloud-selftest-upload-4355-20261111.log` |
| 签名 App 真实上传 | **失败**：`NSCocoaErrorDomain 4355` | `icloud-selftest-upload-4355-20261111.log` |
| 真实 iCloud Drive 可上传 | **失败**：对 iCloud Drive 的探测文件返回 `NSCocoaErrorDomain 4355` “Couldn't access your iCloud account” | `icloud-preflight-blocked-20261111.log`、`v3icloud-single-mac-blocked-20261111.log` |
| 第二台 Mac（同一 Apple ID） | **未提供** | 无第二台设备证据 JSON |

结论：本机连“单机真实 iCloud 上传”都未通过，双机验收不具备执行条件。

## 2. 已尝试的本机修复

- 对 `bird` 发送 `SIGHUP`：无变化。
- 终止 `bird` 并由 launchd 重启（新 PID）：无变化，仍为 `NSCocoaErrorDomain 4355`。
- 网络检查：`www.icloud.com`、`www.apple.com` 均 200；`appleid.apple.com` 可达。
- 时钟检查：系统 UTC 时间与 Apple HTTP `Date` 头相差约 8 分钟，不足以解释认证失败。
- 结论：不是同步进程卡死、网络不通或时钟严重漂移；仍需用户重新认证 iCloud 账户/接受相关条款。

## 3. 已执行的真实检查

```bash
security find-identity -v -p codesigning
defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier
asc bundle-ids list
xcodebuild ... -configuration BetaICloud -allowProvisioningUpdates ...
Packages/CodeTimeKit/.build/out/Products/Release/V3Acceptance icloud \
  "$HOME/Library/Mobile Documents/com~apple~CloudDocs"
Scripts/icloud_preflight.sh
```

`V3Acceptance icloud` 使用独立命令行进程、真实 `NSFileCoordinator` 与
`UbiquitousUploadTracker`，在 iCloud Drive 中创建唯一测试目录；失败发生在
“等待 iCloud 确认上传”阶段，未发布 commit，未产生通过报告。

## 4. 解除阻塞所需的外部操作（只能由用户/Account Holder 完成）

1. 修复本机 iCloud 账户状态（系统设置 → Apple ID → iCloud Drive），
   确认 iCloud Drive 已开启、没有待接受条款/账户警告；必要时退出并重新登录
   iCloud。由账户持有人直接在系统设置中完成认证。
2. 验证签名 App：
   ```bash
   .build/DerivedData/Build/Products/BetaICloud/CodeTime.app/Contents/MacOS/CodeTime --icloud-selftest
   ```
   必须输出 `ICLOUD_SELFTEST_READY`（当前为 `NSCocoaErrorDomain 4355`）。
3. 准备第二台 Mac，登录同一 Apple ID，确认 iCloud Drive 同步正常。
6. 两台 Mac 都运行：
   ```bash
   Scripts/icloud_acceptance.sh preflight
   ```
   必须返回 `ICLOUD_PRECHECK_READY`。
7. 按 `Docs/releases/ICLOUD_ACCEPTANCE_TEMPLATE.md` 执行上传、驱逐、重新下载、
   跨设备发现，并用 `Scripts/icloud_acceptance.sh prepare/verify/report` 归档
   原始 JSON 与日志。只有最终报告 `verified=true` 才能写 PASS。

## 5. 不得替代的证据

以下结果不能作为本项通过证据：

- 本地镜像目录/内存 Fake 对象存储的跨设备测试（CT-170 仅为模拟）。
- 单机真实 iCloud Drive 探测成功（即使未来恢复，也只覆盖上传/恢复，不覆盖双机发现）。
- 只构建成功、只跑通测试、只有计划或模板。
- 没有第二台 Mac 的 host 证据、或 B 侧 `verified != true`。

## 6. 原始日志

- `Docs/Engineering/TestArtifacts/icloud-preflight-blocked-20261111.log`
- `Docs/Engineering/TestArtifacts/v3icloud-single-mac-blocked-20261111.log`
- `Docs/Engineering/TestArtifacts/betaicloud-provisioning-blocked-20261111.log`
- `Docs/Engineering/TestArtifacts/xcodebuild-automatic-signing-blocked-20261111.log`
- `Docs/Engineering/TestArtifacts/icloud-preflight-recheck-20261111T1348Z.log`
- `Docs/Engineering/TestArtifacts/icloud-preflight-after-bird-restart-20261111.log`（重启 bird 后仍 4355）
- `Docs/Engineering/TestArtifacts/icloud-signing-ready-20261111.log`（签名链 READY）
- `Docs/Engineering/TestArtifacts/icloud-selftest-upload-4355-20261111.log`（签名 App 上传仍 4355）
- 签名配置脚本：`Scripts/configure_icloud_signing.sh`
- 交互式 Container 创建脚本：`Scripts/create_icloud_container.command`
