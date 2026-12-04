# 真实 iCloud 验收状态

## 2026-12-04 Beta 6 签名候选单 Mac 验收

**结果：签名应用真实 iCloud 上传、驱逐、重新下载、独立目录恢复与 GC 安全场景均通过。** 本次仍为单 Mac 验收；真实双 Mac 同步与恢复继续单独记录。

| 检查 | 最新实测 |
|---|---|
| Developer ID BetaICloud 签名 | `codesign --verify --deep --strict` 通过；App Sandbox、CloudDocuments、iCloud 容器和描述文件 App ID、Team、Container 一致 |
| Provider 上传 | 主 `URLResourceValues` 路径在协调写入后持续返回瞬态 `NSCocoaErrorDomain 4355`。严格 `NSMetadataQuery` fallback 按文件名收窄 scope，并仅在精确 URL、`isUploaded=true`、`isUploading=false`、无上传错误且连续两次确认时放行 |
| 签名应用 preflight | `Scripts/icloud_preflight.sh --app <signed-app>` exit 0，`ICLOUD_SELFTEST_READY production_probe=true uploaded=true`，探测文件清理成功 |
| 单 Mac 往返 | 13 个场景全部 `passed`：上传确认、上传中断与崩溃恢复、重启、缓存清理、驱逐后重新下载、恢复中断、独立目录恢复、文件 SHA-256、权限/mtime/符号链接、空间预算和 GC |
| 驱逐与恢复 | Pack 从 `current` 驱逐为 `notDownloaded`，恢复扫描经 Provider 重新下载至 `current`；3 个文件（含隐藏文件和符号链接）恢复后 SHA-256 与源一致 |
| GC | 单设备 epoch 到 `completed`；仅删除已验证孤儿对象，保留对象与 Pack 仍存在，重试新增删除 0 |

签名包 preflight 证据位于发布 evidence 的 `icloud-metadata-query-final/icloud-preflight-final-short.stdout` 与 `.exit`，描述文件 UUID 为 `20260bfd-fdc1-4fa9-8b01-be2409cea2ba`。单 Mac 运行 `runtime.log` 的 13 个证据事件均为真实候选签名包，候选 ZIP SHA-256 为 `fb0c0b7d79050ee321a6d3fcd662982a3482e94e4e6a5633a75ae25ff158e129`。该候选由提交 `4f974c1994c2d072e6775132fb50281daf6001c8` 加本次未提交修复构建；发布时仍必须用最终提交重新构建、公证并生成同一候选的最终证据。

`NSMetadataQuery` 只在 primary provider 读取报错后惰性启动，predicate 限定 `NSMetadataItemFSNameKey == url.lastPathComponent`，随后仍执行 standardized path 精确过滤。正常上传路径不创建查询；索引未发布、结果不唯一、字段不一致或确认不稳定时继续 fail-closed。

## 2026-12-03 20:59 最终稳定化复测

诊断构建 `77ef1eb2bb48126d5b65a5492e187f77b9e12081` 的生产入口和独立最小入口均为 **BLOCKED**。两包的 Bundle ID、签名 entitlements 和 profile UUID 完全相同。两个入口均调用生产协调文件访问和上传跟踪器。

两个探针均解析到容器、原子写入 2 MiB，并被标记为容器内的 ubiquitous 文件。首次 Provider 观测均为 `isUploading=false`、`isUploaded=false`，直接返回 `NSCocoaErrorDomain 4355`。原始 NSError 的 `userInfo` 为空，没有底层 NSError。两次探针清理通过。账户、容器后端及 Provider 内部原因仍未确认。

生产探针日志摘要 `a17bc8d241ab6747f0701b024999cc112eabb8aead2ae929c907808e8fed679f`。独立入口日志摘要 `a441526d68c1a99d042f34536135066c9499973d104f1f55f8c660ad8d140d6d`。真实上传、驱逐、重新下载与独立目录恢复尚未形成通过证据。

最近一次实测为 2026-12-03 13:59（北京时间）。**开发签名已验证，真实上传 BLOCKED。**

| 单 Mac 检查 | 最新实测 |
|---|---|
| BetaICloud 开发签名 | `codesign --verify --deep --strict` 通过。签名包的 App ID、团队、容器及 `CloudDocuments` 权限通过描述文件检查。Apple API 侧 App ID 的 iCloud capability 和最新描述文件中的容器及 ubiquity entitlement 通过 `--check-only` |
| 账户与容器 | `ubiquityIdentityToken=true`，容器路径可解析 |
| Provider 上传 | 签名应用经生产 `ICloudCoordinatedFileAccess.writeAtomically` 写入 2 MiB 后，`UbiquitousUploadTracker` 返回 `NSCocoaErrorDomain 4355`。同签名与同容器的独立探针复现该错误 |
| 驱逐、重新下载与恢复 SHA-256 | **NOT RUN**，等待真实上传通过 |

签名应用探针日志 SHA-256 `ca3a34de6eb426971a59d45c6b3f346d441f338eefcdb49721c9c1ae6795d819`。独立探针日志 SHA-256 `65132dc4e3d628fe7c86cd000cba3eeab9b905ee3f765d31504e0c8986553405`。

2026-12-03 14:04（北京时间），Apple 公共状态数据中 iCloud Drive 和 iCloud 账户登录均无事件。公开状态无法确认该账户或应用容器的后端状态。 [Apple 系统状态](https://www.apple.com/support/systemstatus/)

## 2026-12-02 22:10–22:50 复测

- 原签名包：2 MiB 探针在首次 `ubiquitousItemUploadingError` 读取时即为 `NSCocoaErrorDomain 4355`，未进入上传等待。
- 在隔离源码副本中加入 `com.apple.developer.icloud-container-environment=Development` 后重新签名，`codesign --verify --deep --strict` 通过，但 2 MiB 探针仍为 4355，排除环境键缺失。
- 用同一签名包分别写入 1 KiB、256 KiB、1 MiB、2 MiB，四种大小全部在首次轮询返回 4355，排除文件大小或上传限流。
- `brctl status` 和 `brctl dump iCloud.com.codetime.app` 显示当时的 CloudDocs 队列已同步（最近一次同步 20:42）。签名 App 的探针仍在 Provider 上传受理阶段失败。
- 结论：既有证据覆盖签名、账户令牌、容器解析和本地写入。`4355` 仍可能来自账户、容器后端或服务端状态，需用生产协调写入和同签名的独立探针进一步确认。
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
- 以上操作没有改变上传结果。常规网页可达性和时钟检查不足以确认 iCloud Provider 的认证或服务状态。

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

## 4. 恢复真实验收的步骤

1. 在系统设置核对 Apple 账户的 iCloud Drive 开关及明确提示。若系统要求认证或接受条款，由账户持有人在系统设置里完成。
2. 验证签名 App：
   ```bash
   .build/DerivedData/Build/Products/BetaICloud/CodeTime.app/Contents/MacOS/CodeTime --icloud-selftest
   ```
   必须输出 `ICLOUD_SELFTEST_READY`（当前为 `NSCocoaErrorDomain 4355`）。
3. 按 [单 Mac 验收流程](../releases/SINGLE_MAC_ACCEPTANCE_TEMPLATE.md) 使用候选包核对上传、真实驱逐、重新下载、独立目录恢复和 SHA-256。
4. 双 Mac 流程另按 [跨设备验收模板](../releases/ICLOUD_ACCEPTANCE_TEMPLATE.md) 执行并归档。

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
