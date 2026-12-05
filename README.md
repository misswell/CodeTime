# Temvra

**macOS 原生代码时间机器，原名 CodeTime。** 选择代码目录，Temvra 会像 Time Machine 一样自动保存历史版本，把加密后的不可变对象同步到 iCloud Drive，并允许你回到任意一个保留的时间点。

不依赖 Git 提交，不修改 Git 工作区，不使用第三方云服务。

Temvra 默认使用**云端优先引擎（Cloud Format v3）**：

```
项目目录 ──▶ FastCDC 内容分块 ──▶ 压缩+AEAD 加密 ──▶ 待上传 spool ──▶ iCloud Drive/CodeTime/v3
             (流式/去重)          (内容寻址对象)      (确认后释放)      (不可变对象+加密树+Commit)
                                                                              │
本地：SQLite 索引 + 有界下载缓存 + 未上传数据 ◀── 按需恢复（只下载所需数据块）┘
```

旧版 Kopia / Cloud Format v2 继续保留为只读兼容路径；迁移会先发布并校验旧数据、再创建并校验 v3 基线，
只有用户明确同意后才释放旧本地仓库。

## 当前状态

| 能力 | 状态 | 验证方式 |
| --- | --- | --- |
| 云端优先 v3 引擎、FastCDC 分块、内容寻址、AEAD | 已实现 | CT-147…CT-164 自动化测试 |
| 不可变 Merkle 树、加密节点、Commit Marker | 已实现 | v3 存储与引擎测试 |
| 持久待上传队列、软上限暂停、断网续传 | 已实现 | CT-159（内存云 + 本地镜像） |
| 按需恢复（单文件/目录/项目）、新 Mac 发现 | 已实现 | CT-155、CT-160、CT-164 |
| 两阶段云端 GC、整包引用保护 | 已实现 | CT-163 |
| v2→v3 迁移、旧历史保留、显式释放旧仓库 | 已实现 | CT-158、CT-162 |
| 有界下载缓存与 iCloud 本地副本驱逐 | 已实现并通过签名包单 Mac 往返 | CT-156、CT-321…CT-326；真实 iCloud 驱逐后由 Provider 重新下载并通过 SHA-256 校验 |
| Kopia 仓库、定时/手动快照、排除规则、保留策略（兼容模式） | 已实现 | 原有回归测试 |
| SwiftUI 主界面、项目设置、时间机器、恢复、设置、菜单栏 | 已实现并编译通过 | 构建验证；未逐屏人工验收 |
| 手动在线更新 | 已实现 | GitHub Release digest、Developer ID、公证、原子替换及启动失败回滚测试 |
| LaunchAgent 后台代理、唤醒补跑、文件锁选主 | 已实现 | `--agent --once` 冒烟通过 |
| Beta 6 单 Mac + iCloud Drive | Developer ID 签名候选通过 | 真实 Provider 上传确认、驱逐、重下载、独立目录恢复、SHA-256 与 GC 证据 |
| 多设备历史发现 | 单机命名空间模拟通过 | 双 Mac 实测独立记录 |
| FSEvents 实时触发 | 已实现（优化项） | CT-167；事件丢失仍由周期完整扫描兜底 |

当前提交的测试数量与跳过项由 GitHub Actions 生成。历史统计和真实验收分别记录在 [测试报告](Docs/Engineering/TEST_REPORT.md) 与 [iCloud 验收状态](Docs/Engineering/ICLOUD_ACCEPTANCE_STATUS.md)。

## 功能

- **无感备份**：按 15 分钟到 8 小时的可配置间隔创建加密快照；关闭主窗口后仍由后台代理继续。
- **时间机器**：三栏布局浏览快照目录树、文件内容与历史时间轴；支持键盘 ↑↓ 切换版本。
- **安全恢复**：预览、恢复副本、整项目恢复；原始项目永久只读，恢复只写独立目录，覆盖模式已禁用。
- **开发者排除规则**：Node.js / Java / Python / Swift / 通用模板，自定义规则，排除预览（文件数、容量、示例）。
- **Git 上下文**：只读采集分支、HEAD、dirty/untracked 状态，绝不执行 commit/stash/checkout/reset。
- **iCloud 灾难恢复**：v3 数据块按 HMAC 内容寻址。Commit 在加密清单及其所有引用确认上传后发布。换机后使用恢复密钥校验和恢复历史项目。
- **存储治理**：v3 提供版本保留策略、两阶段云端清理、引用检查与 30 天宽限期，至少保留两代。
- **可诊断**：任务日志、完整性校验、恢复校验等级（本地校验 / 异机验证）。
- **在线更新**：应用内手动检查 GitHub Release，用户确认后下载并验证签名与公证，原子替换并在新版本启动失败时恢复旧版本。

## 环境要求

- macOS 14 或更高（开发环境为 macOS 27 / Xcode 27）
- Apple Silicon 或 Intel（内置 Kopia universal 二进制）
- Xcode 16+、Swift 6 工具链（工程以 Swift 5 语言模式编译）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：`brew install xcodegen`
- 首次构建前确认 `Resources/Kopia/kopia` 存在；缺失时运行 `Scripts/fetch_kopia.sh`

## 快速开始

```bash
# 1. 生成工程并构建（Debug，ad-hoc 签名）
./Scripts/build.sh

# 2. 运行
open .build/DerivedData/Build/Products/Debug/Temvra.app

# 3. 运行核心测试（真实 Kopia + 云端镜像 + 换机恢复）
./Scripts/test.sh
```

Kopia 二进制（97 MB）不进入 Git 历史；`build.sh` / CI 会在缺失时自动运行
`Scripts/fetch_kopia.sh` 按固定 SHA-256 下载。

### Beta 发布

```bash
./Scripts/package_beta.sh
```

本地脚本生成 ZIP、DMG 及两份 SHA-256 文件，默认开发预览使用本地镜像。发布候选由 GitHub Actions 构建，需要带 iCloud entitlement 的 Developer ID 签名包、同一提交的性能报告及候选 ZIP 的真实单 Mac 往返证据。当 `URLResourceValues` 在协调写入后持续返回瞬态 `4355` 时，上传确认只会在同一 iCloud Documents scope、精确文件 URL、Provider 已上传且无上传错误的稳定 `NSMetadataQuery` 结果上放行；其余状态继续失败关闭。 [发布检查清单](Docs/Engineering/RELEASE_CHECKLIST.md)

首个包含在线更新功能的版本仍需手动安装。后续版本可在应用菜单或“设置 → 通用 → 在线更新”手动检查；Temvra 不会后台自动检查或静默安装。实现与安全边界见 [在线更新](Docs/Engineering/ONLINE_UPDATES.md)。

首次启动会生成恢复密钥并写入 macOS Keychain。**请立即离线保存恢复密钥**；它用于换机后解密 v3 历史。旧版恢复也用它解密 Kopia 仓库密码。

### 使用 iCloud 镜像

Debug 构建不启用 App Sandbox 与 iCloud entitlement，因此只能使用“本地镜像”模式（设置 → 云端 → 本地镜像）。要使用真实 iCloud：

1. 在 Apple Developer 账号中注册容器 `iCloud.com.codetime.app`。
2. 配置 `Apps/CodeTime/CodeTime.entitlements` 与 `project.yml` 中的 Team / provisioning。
3. 使用 Developer ID 签名构建（`Scripts/package_release.sh`），并在设置中启用 iCloud。

## 数据位置

| 内容 | 路径 |
| --- | --- |
| 应用数据 | `~/Library/Application Support/CodeTime/` |
| SQLite（WAL） | `.../database/codetime.sqlite` |
| 本地 Kopia 仓库（旧版兼容） | `.../repositories/<repository-id>/repo` |
| 日志 | `.../logs/codetime.log` |
| 覆盖前保护副本 | `.../recovery/<时间戳>/<项目>/<文件>` |
| iCloud 镜像 | `iCloud Drive/CodeTime/` |

## 从 CodeTime 改名

Temvra 是对外产品名。为避免已有安装、Keychain、后台代理和 iCloud 备份失去关联，以下内部标识继续沿用 CodeTime：

- Bundle ID：`com.codetime.app`
- iCloud 容器：`iCloud.com.codetime.app`
- 应用数据：`~/Library/Application Support/CodeTime/`
- iCloud 数据目录：`iCloud Drive/CodeTime/`
- SQLite、App Group、Keychain 和 LaunchAgent 标识

安装 `Temvra.app` 后可以直接继续使用原有项目和备份。确认新版本正常后，再手动移除旧 `CodeTime.app`。

SQLite 用于本地索引与任务状态。新备份使用 [Cloud Format v3](Docs/CLOUD_FORMAT_V3.md)，旧版 Kopia 备份使用 [v2 格式](Docs/CLOUD_FORMAT.md)。

## 工程结构

```
CodeTime/
├── Apps/CodeTime/                 SwiftUI 应用 + 菜单栏 + agent 模式
├── Apps/TemvraUpdater/            非 Sandbox 在线更新安装器
├── Packages/CodeTimeKit/          Swift Package（9 个模块）
│   ├── Sources/SharedModels       模型、协议、错误、格式化
│   ├── Sources/Persistence        SQLite WAL + 版本迁移
│   ├── Sources/Security           Keychain、AES-256-GCM、HKDF、恢复密钥
│   ├── Sources/BackupEngine       v3 备份/恢复/校验、旧版 Kopia、排除规则
│   ├── Sources/CloudMirrorStore   不可变对象、加密清单、恢复、清理
│   ├── Sources/GitIntegration     只读 Git 采集
│   ├── Sources/Diagnostics        文件日志与诊断
│   ├── Sources/OnlineUpdate       版本、Release、包校验与原子安装
│   └── Sources/CodeTimeCore       服务、调度、备份/恢复/云编排
├── Resources/Kopia/               内置 Kopia 0.23.1 universal + 许可证
├── Resources/LaunchAgents/        com.codetime.agent.plist
├── Scripts/                       构建、测试、Kopia 拉取、发布
└── Docs/                          架构、云端格式、安全、恢复、测试计划
```

## 设计取舍

- **不使用独立代理可执行文件启动后台任务。** LaunchAgent 以 `--agent` 模式运行主应用二进制。这样 UI 与代理共享同一签名与 Keychain ACL，避免两个二进制互相触发 Keychain 授权弹窗。调度仍由独立进程完成，通过 SQLite + `flock` 文件锁选主。
- **不使用 XPC。** v1 通过共享 SQLite、`repository.lock`、`scheduler.lock` 与 `DistributedNotificationCenter` 协调；崩溃恢复由持久化任务记录保证。XPC 可在不改变数据模型的前提下后续加入。
- **v3 云端历史保存在 iCloud。** 本地保留 SQLite 索引、未确认上传的加密 spool、有界下载缓存及恢复暂存。完整的本地 Kopia 仓库仅用于旧版。
- **排除规则不实现 `!` 取反。** Kopia 的忽略列表不支持取反（已实测），预览与真实备份必须保持同一语义。
- **iCloud 的“已上传”只是信号。** 跨 Mac 恢复仍需要完整性校验与恢复演练，Temvra 将两者分开记录。

## 已知限制

- Stable 发布验收以签名候选包在单 Mac 上完成真实 iCloud 往返为准。详情见 [已知限制](Docs/Engineering/KNOWN_LIMITATIONS.md)。
- FSEvents 用于变更触发（2 秒合并、5 秒去抖）；进程退出期间的变更由启动后完整扫描发现。
- 旧版 Kopia 对备份期间持续变化的文件通过 的 `errorCount` / `numFailed` 标记为“不完整”，没有做逐文件前后指纹比对。
- 尚未实现“无变化项目跳过快照”：到达间隔仍会生成一次快照（Kopia 仍会扫描源目录）。
- 旧版云端发布每次都会枚举并哈希本地仓库文件（带 mtime 哈希缓存），仓库很大时发布会偏慢。
- 后台代理注册（SMAppService）需要 Developer 签名；ad-hoc 开发构建可能注册失败并给出提示。
- 云端恢复一次恢复一个设备的仓库（设备隔离设计）；多设备历史不会自动合并。

## 许可

Apache License 2.0。内置 Kopia 二进制同样以 Apache-2.0 分发，许可证见 `Resources/Kopia/LICENSE`，第三方声明见 `NOTICE`。
