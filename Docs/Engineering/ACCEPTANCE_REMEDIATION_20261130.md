# CodeTime 整改验收 2026-11-30

本次验证使用 `4ee197d` 之后的本地工作树。Stable 的真机范围为单 Mac + iCloud Drive。

## 恢复与发布门禁

- v3 换机发现使用协调读取和显式下载。候选清单经 Commit 哈希认证后，逐目录检查节点身份，校验 Pack、数据块和文件 SHA-256。目录协调失败与版本不可读分别显示。
- 空安装恢复完成后使用备份密钥和存储位置继续读取历史。现有项目、快照或待上传数据时，恢复要求沿用已配置的存储位置及密钥。
- 启动前和 Commit 前均检查远端引用的持久化状态。SQLite 记录带存储位置、密钥和修订标识的内容校验结果，有效期 24 小时。提供者没有稳定修订标识或修订变化时重新读取校验。后台完整性巡检直接读取远端内容。
- 单 Mac 门禁从签名候选程序的运行日志生成场景记录，并核对提供者确认、恢复和 SHA-256 等实测字段、候选 ZIP SHA-256、构建提交与证据包 SHA-256。验收分支是日志的信任来源。运行证据尚需可用的签名产物及 iCloud 账户。

## 自动化与构建

| 检查 | 结果 |
|---|---|
| 本机全量回归门禁，含规模开关 | 420 项，417 通过、0 失败、3 跳过。回归索引 CT-001 至 CT-320。[原始门禁摘要](TestArtifacts/regression-gate-20261130.log) |
| 最后补充的换机密钥与存储绑定 | 独立钥匙串、本地无预设镜像的换机场景通过。恢复、跨设备、云设置定向回归共 26 项，0 失败 |
| 整项目恢复 UI 修复后的引擎与目标边界回归 | 12 项，0 失败 |
| macOS Debug App | 编译通过 |

全量门禁跳过真实单 Mac iCloud、磁盘满故障注入及 CT-037 百万文件扫描截断测试。本机验证日志保留在 `/tmp/codetime-full-scale-suite-20261130.log`、`/tmp/codetime-regression-gate-20261130.log` 和 `/tmp/codetime-ct164-focused-tests-20261130.log`。

## 本地镜像性能

测试程序与应用使用同一套上传队列及复用完整性校验器。表中的「远端重读」指读取本地镜像对象或 Pack 的完整内容，上传字节为引擎计量。

| 数据集 | 首次备份 | 增量备份 | 增量上传 | 增量远端重读 / 持久记录命中 | 峰值 RSS |
|---|---:|---:|---:|---:|---:|
| 100,000 文件，约 1 KiB / 文件 | 28.35 秒 | 13.01 秒 | 0 B | 0 / 54 | 477,298,688 B |
| 10 GiB 逻辑大小，1% 随机数据的稀疏文件 | 121.83 秒 | 54.67 秒 | 3,779 B | 1 / 166 | 438,337,536 B |
| 1,000,000 文件，约 1 KiB / 文件 | 372.36 秒 | 207.07 秒 | 0 B | 0 / 522 | 2,322,907,136 B |

10 万文件 RSS 高于 350 MB 目标。10 GiB 结果采于流式读缓冲改动后、后续文件元数据内存优化前。历史报告的 10 GiB 数据随机比例不同，耗时不直接横向比较。百万文件基准使用 1,001,000 个扫描条目的基准上限，包含额外的 1,000 个目录。它覆盖全量与增量提交，现有 CT-037 覆盖的截断路径单独计量。

复测入口，从仓库根目录构建 Release harness 并传入全新的工作目录：

```bash
swift build --package-path Packages/CodeTimeKit -c release --product V3Acceptance
BIN="$(swift build --package-path Packages/CodeTimeKit -c release --show-bin-path)/V3Acceptance"
SMALL_FIXTURE="$(mktemp -d)"
"$BIN" perf "$SMALL_FIXTURE" small 100000 1024
"$BIN" restore-perf "$SMALL_FIXTURE" "$SMALL_FIXTURE/restored"
"$BIN" perf "$(mktemp -d)" large 10737418240 0.01
"$BIN" perf "$(mktemp -d)" small 1000000 1024
```

原始输出见 [10 万文件](TestArtifacts/v3-perf-small-100k-20261130.log)、[10 GiB 稀疏文件](TestArtifacts/v3-perf-sparse-10g-20261130.log) 与 [100 万文件](TestArtifacts/v3-perf-small-1m-20261130.log)。

从本地镜像向全新目录恢复 100,000 个文件用时 **40.31 秒**，峰值 RSS **35,897,344 B**，读取 27 个 Pack，校验 100,000 个数据块，文件元数据失败 0。 [恢复基准原始输出](TestArtifacts/v3-restore-perf-100k-20261130.log)

## 本机界面与进程验证

使用隔离的 Debug App、独立钥匙串、临时数据目录和两个合成 v3 版本。

| 界面 | 实测 |
|---|---|
| Dashboard | 示例项目、两个历史快照、最近活动和容量卡片可见。存储卡准确标出本地镜像 |
| Timeline | 可切换两个版本。仅新版包含 `NOTES.txt` |
| Diff | 准确显示 `NOTES.txt` 新增和 `Sources/Greeter.swift` 修改 |
| Restore | 复现了已有空目录被 v3 拒绝的问题。修复后从所选父目录创建独立导出，恢复记录显示已完成 |
| Settings | 打开备份和云端设置，确认隔离预览关闭系统代理及 iCloud |

恢复后的旧版 `Greeter.swift` SHA-256 为 `a9b3c71fdcab9389722b1bb45a0802eefe49479f5e9712592326026fabc6c72e`。源目录仍保有新版文件及 `NOTES.txt`，新版 Swift 文件 SHA-256 为 `42020a44e14a8f715f7de0fe7973055ec7adb492a3c16bd1578db2f1f7e8bd8c`。
退出后重开可访问两个历史版本，并完成旧版本导出。关闭 GUI 后在同一隔离环境执行 `--agent --once`，退出码为 0。由 macOS 实际注册和唤醒 LaunchAgent 的验收另待签名环境。

## 真实环境阻塞

- 2 MiB iCloud Drive 探测在实际 provider 上传时返回 `NSCocoaErrorDomain 4355`。探测文件已清理。 [探测原始输出](TestArtifacts/icloud-provider-probe-4355-20261130.log)

2026-12-02 复测使用带目标容器权限的 Apple Development 签名包。容器可解析且账户 token 存在，实际 Provider 上传仍返回 `4355`。驱逐、重下载和恢复未执行。本文其余结果保留 11 月 30 日的基线口径。 [当前 iCloud 验收状态](ICLOUD_ACCEPTANCE_STATUS.md) · [当前性能验收](PERFORMANCE.md)
- 本次 BetaICloud 构建缺少匹配 `com.codetime.app` 且含 `iCloud.com.codetime.app` 的 Mac Development provisioning profile，未进入签名 App 上传。签名候选的单 Mac 上传、驱逐、重下载、恢复和中断场景仍为 **BLOCKED**。
- 全随机 100 GB 全量备份为 **NOT RUN**。内部卷约 28–30 GiB 可用，外接卷约 45 GiB 且根目录 ACL 拒绝新增文件与目录。实际随机数据与备份对象需要更大的可写卷。
