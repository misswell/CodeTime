# v3 有界内存、iCloud 单 Mac 闭环与发布任务书

## 当前基线

- `ad26ec6` 保留 SQLite v5，旧索引存在时才删除。应用容器内的历史仓库和远端 v3 数据仍按现有格式读取。迁移测试覆盖旧索引保留文件记录，新增并发测试覆盖持有写事务时打开已升级的数据库。
- 本地镜像测量显示百万文件峰值 RSS 为 2.15 GB，增量完成时数据库目录为 1.80 GB，复用全部文件且上传 0 B。10 万文件峰值 RSS 约 458 MB，高于 350 MB 目标。 [性能基线](PERFORMANCE.md)
- 已签名的 BetaICloud 能定位容器，Provider 上传仍返回 `NSCocoaErrorDomain 4355`。后续 Stable 需要单 Mac 候选包往返证据。 [iCloud 验收状态](ICLOUD_ACCEPTANCE_STATUS.md)
- CI 与 Release 工作流为每次运行生成回归 JSON 和日志。`TEST_REPORT.md` 作为历史归档可引用祖先提交。候选包验收单独核对本次运行的归档。 [回归门禁](../../Scripts/regression_gate.sh) · [报告生成](../../Scripts/check_test_report.py)

## 1. 验证真实 iCloud 单 Mac 往返

**改动范围**涵盖 `SingleMacICloudAcceptance`、上传确认相关服务、验收脚本和状态文档。使用带生产目标 entitlement 的签名候选包，在隔离测试项目和测试命名空间运行验收。

1. 预检签名、描述文件、容器访问和 Provider 上传。记录错误域、代码和退出状态。账户授权由账户持有人在系统界面完成。
2. 在 Provider 明确确认前保持任务未提交。注入上传拒绝、取消和进程终止，确认远端 Commit Marker 不可见。恢复运行后重试未完成工作，校验无重复发布。
3. 确认上传后驱逐本地副本，记录 Provider 的文件状态。随后从云端重新下载，在新目录恢复，比较清单和每个文件的 SHA-256。
4. 归档候选提交、安装包 SHA-256、macOS 版本、每阶段结果和原始日志。签名或上传预检失败时记录实际失败阶段，后续未执行项保持未验收。跨 Mac 单独记录。

**验收入口**使用 `Scripts/single_mac_acceptance.sh` 和 `Scripts/require_single_mac_acceptance.sh`。 [证据模板](../releases/SINGLE_MAC_ACCEPTANCE_TEMPLATE.md)

## 2. 实现磁盘辅助的备份管线

**兼容边界**保留 v3 文件与目录节点、规范化编码、节点 ID、加密上下文、对象及 Pack 语义、Manifest 和 Commit Marker。原始项目全程只读，恢复写入独立目的地。用旧版本生成的仓库验证新版本恢复，用现有读取器验证新管线生成的仓库。

| 阶段 | 实现要求 | 回归测试 |
|---|---|---|
| 扫描和历史索引 | 为 `ProjectScanner` 增加逐项输出，由单次运行的本地暂存索引接收。历史按稳定路径游标读取，匹配时保持 Unicode 路径、符号链接和删除语义 | 空目录、排除规则、路径排序、扫描不完整、文件读取期间被替换 |
| 分批处理和对象索引 | 引擎按固定批次读取暂存记录，通过唯一键记录对象事实。限定排队任务、同批文件和未提交的 Pack 字节数 | 同一对象并发写入、共享 Pack、冲突重试、临时磁盘写满 |
| 远端持久性验证 | 按不同的最终对象位置分页检查，并分别记录独立对象与 Pack。复用已确认的修订。对象缺失、损坏、修订变化或状态未知时拦截提交 | 增量上传 0 B 时仍验证引用；模拟提交前删除、损坏及读权限丢失 |
| Merkle 构建 | 从 SQLite 读取同一目录的记录，自底向上生成节点。父目录只消费子节点 ID 和汇总。已完成节点编码后按现有协议发布，并释放内存 | 固定输入与现有构建器逐节点对比规范化哈希，覆盖改名、空目录、嵌套、Unicode 与极宽目录 |
| SQLite 与收尾 | 暂存按运行隔离，批量写入有界事务，记录 WAL 用量。取消后清理本次暂存，异常重启只清理确认失效的运行。保留原子索引替换和远端 Commit 最后发布的顺序 | 旧 v5 数据库、重复启动和并发打开、提交前后崩溃、同一项目重试、旧快照可恢复 |

**首个技术验证**用同一目录包含大量文件的夹具验证节点输出。当前 `DirectoryNode` 内嵌文件数组，编码和现有 `CryptoBox.seal` 都可能物化整个节点。验证兼容的分段实现能否在保持规范化字节和现有加密语义时控制 RSS。未验证前保留该场景的容量限制，并将其列为有界内存验收的必测项。

**完成条件**在固定机器、同一 Release 工具链和固定夹具下分开记录首次、增量及恢复。10 万文件峰值 RSS ≤ 350 MB，数据库目录 ≤ 250 MB。百万文件峰值 RSS ≤ 600 MB，数据库目录 ≤ 1 GB。在普通目录分布和极宽目录下验证各阶段的缓冲上限。保留首次备份、增量 0 B、完整恢复、取消、写盘失败和远端失败的日志。

## 3. 把性能和测试证据绑定到候选提交

1. PR 和推送执行 10 万文件 Release 性能检查。百万文件每周执行，并保留手动入口。候选提交检查两种规模和逐文件恢复，使用第 2 节的阈值。
2. 工作流生成报告，记录完整 SHA、Run ID、Attempt、工具链、夹具规模、测试通过和跳过数、性能指标，以及日志的 SHA-256。GitHub 证据校验从对应的实际成功运行取回工件，逐项比较候选 SHA、运行标识和日志摘要。
3. 发布前同时检查同一候选 SHA 的测试及性能证据。候选性能报告缺失、过期或 SHA 不匹配时，触发对应提交的测试。旧 `TEST_REPORT.md` 保留历史用途，当前发布判定读取本次自动生成的归档。
4. 回归覆盖旧 SHA 报告、错误 Run ID、错误 Attempt、摘要被改写、报告缺失和测试被跳过。GitHub `main` 的必需检查可以在拥有仓库管理权限并确认既有直接推送流程之后配置。

## 4. 发布检查

Beta 6 发布要求候选提交完整 CI、两种规模性能与恢复，以及同一候选包的真实 iCloud 单 Mac 证据。实际安装包应包含 ZIP、SHA-256 sidecar 和 DMG，核对双架构、嵌套签名、只读挂载与公证状态。当前 iCloud 上传返回 `4355`，Beta 6 保持未发布。 [发布检查清单](RELEASE_CHECKLIST.md)

## 5. 实现与验证记录

| 问题 | 原因及处理 | 涉及文件 |
|---|---|---|
| 大项目内存随文件数增加 | 扫描、历史 FileNode、对象位置和所有目录曾同时驻留。现在用 512 行分页、磁盘暂存、分批对象持久性校验和逐目录构建降低驻留 | `ProjectScanner.swift`、`ProjectScanStaging.swift`、`CloudFirstBackupEngine.swift`、`ObjectLifecycle.swift`、`Protocols.swift`、`Package.swift` |
| 本地数据库写放大 | 文件与块记录有重复 JSON，增量每次重写全部索引。现在压缩文件索引，并从块索引现有列读取新记录。原子导入跳过相同内容，SQLite 在安全重用 WAL 时限制保留量 | `LocalIndexPayload.swift`、`CloudIndexV3.swift`、`SQLiteStore.swift` |
| 当前证据无法绑定发布候选 | 历史报告记录祖先提交。候选流程重算本次报告，校验 SHA、Run ID、Attempt 和摘要。Beta 从实际完成性能检查的候选运行下载原安装包，核对真实单 Mac 证据后发布 | `.github/workflows/ci.yml`、`.github/workflows/v3-performance.yml`、`.github/workflows/release.yml`、`check_test_report.py`、`check_v3_performance.py`、`publish_verified_beta.sh`、`package_beta.sh` |
| iCloud 签名检查与 Provider 不一致 | 已签名应用可进入容器且可读取账户 token，真实 Provider 上传仍报 `4355`。预检使用指定应用校验签名、容器 entitlement 和嵌入描述文件，再单独检查实际上传 | `icloud_preflight.sh`、`ICLOUD_ACCEPTANCE_STATUS.md` |

本地工作树完整回归使用 `KOPIA_PATH="$PWD/Resources/Kopia/kopia" Scripts/regression_gate.sh`，共 426 项，423 项通过，3 项跳过，0 项失败。跳过项为真实单 Mac 往返、百万文件扫描上限的专项压力测试和磁盘满专项测试。另有 87 项针对扫描、目录树、索引、上传与恢复的定向测试通过。新增测试在 `CloudFirstBackupEngineTests.swift`、`CloudIndexV3Tests.swift` 和 `PackBufferRegressionTests.swift`。这些工作树记录不作为 GitHub 候选 SHA 的放行证据。 [性能命令与记录](PERFORMANCE.md) · [历史与 CI 记录](TEST_REPORT.md)
