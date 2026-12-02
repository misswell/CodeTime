# CodeTime V3 Stabilization 验收报告

基线提交 `5ec0559dd1cb3eb64cf78d56b4dd60c631ae333e`。以下区分 GitHub 基线、开发工作树测试和签名候选的真实验收。所列 MB 和 GB 使用十进制。

## 阶段 0 · GitHub 基线

| 检查 | 状态 | 实测 |
|---|---|---|
| 完整 CI | PASS | Run `46872622394` Attempt `1`。426 项中 423 项通过、3 项跳过、0 项失败。归档日志 SHA-256 `81dc4641e8c3144a693bb8f10899d5d73dac6dbeff115fe09413fa164c689f0e` |
| 10 万文件 Release | PASS | Run `46872622161` Attempt `1`。峰值 RSS 210,976,768 B。持久目录 116,301,824 B，主库 82,550,784 B，WAL 33,554,432 B。首次 96.27 秒，增量 46.20 秒，0 B 上传。完整恢复 100,000 个文件，用时 75.92 秒，元数据失败 0 |
| 百万文件 Release | PASS | Run `46878063467` Attempt `1`。峰值 RSS 235,290,624 B。持久目录 861,908,992 B，主库 826,716,160 B，WAL 33,554,432 B。首次 830.93 秒，增量 488.64 秒，0 B 上传。完整恢复 1,000,000 个文件，用时 493.61 秒，元数据失败 0 |

三份归档的 SHA、Run ID、Attempt 和日志摘要均核对一致。10 万与百万性能日志摘要分别为 `21b7fc8d59338fe170c2b4c5aef2eaf47a2c8dc542445636c7e94e0ab45dd93a` 和 `d7f85ff06915f9c5c3bb864829d5107044636cf1895a1e8c255b8caa70b10826`。真实单 Mac 往返、百万扫描上限专项与真实磁盘写满专项是 CI 的 3 个跳过项。 [CI](https://github.com/misswell/CodeTime/actions/runs/46872622394) · [10 万性能](https://github.com/misswell/CodeTime/actions/runs/46872622161) · [百万性能](https://github.com/misswell/CodeTime/actions/runs/46878063467)

## 阶段 1 · 备份与索引恢复

| 问题 | 原因与修复 |
|---|---|
| 远端 Commit 后 SQLite 失败 | 旧实现先更新快照状态，再独立导入文件和块索引。现在远端确认后，状态与索引写入同一事务。失败保留已有的待完成本地记录，启动时验证同设备的 Provider Commit、清单和目录哈希后重建索引。恢复较旧记录时保留已安装的较新索引 |
| 未确认的 Commit 文件可被读到 | 原读取信任本地文件存在。面向用户的读取检查 Provider，严格枚举遇到未确认标记时失败关闭，GC 不以不完整枚举为清理依据 |
| 缺少发布各阶段故障证据 | 回归向独立对象、Pack、节点、Manifest、Commit 标记注入故障，另用 SQLite 触发器模拟提交后的本地导入错误 |
| 上传错误误报文件读取失败 | 分块循环的通用错误处理捕获了上传错误。现在独立对象上传和 Pack 缓冲上传保留错误类型与路径，区分源读取失败和 Provider 上传失败 |

定向入口 `Scripts/test.sh --filter 'ServiceV3IntegrationTests|CloudEngineV3StoreTests|CloudFirstBackupEngineTests|CloudIndexV3Tests|CloudRestoreEngineTests|ServiceV3RecoveryTests'`。第一阶段快照 47 项通过，其中包括 SQLite 导入故障、启动重建和 Provider 上传未确认时的隐藏检查。

合并后首次本地全量 XCTest 发现上传错误分类回归。修正后独立重跑 `CODETIME_SCALE_TESTS=1 KOPIA_PATH="$PWD/Resources/Kopia/kopia" swift test --package-path Packages/CodeTimeKit`，431 项中 428 项通过、3 项跳过、0 项失败。随后两项定向回归通过。SQLite 页配额触发真实 `SQLITE_FULL`，保留此前索引和新快照的待恢复记录。另一个子进程在 Provider 确认 Commit 后、本地索引导入前收到真实 `SIGKILL`。新进程使用原 Commit 修复索引，验证文件哈希、快照数量和源内容。真实 APFS 卷写满专项为 **NOT RUN**。

新增或加强的验证覆盖以下路径。

- `testConfirmedCommitRepairsFailedSQLiteImportAtStartup` 验证 SQL 导入失败后的启动重建，并检查已有 Commit 与符号链接。
- `testPendingProviderCommitIsHiddenAndBlocksStrictEnumeration` 验证 Provider 待确认状态下的隐藏和 GC 失败关闭。
- `testFailedObjectPackNodeManifestAndMarkerNeverPublishSnapshot` 验证五个写入阶段的故障都无法生成完成快照。
- `testFullSQLiteImportPreservesPriorIndexAndPendingRecord` 验证 `SQLITE_FULL` 后事务回滚。
- `testV3ConfirmedCommitSurvivesRealProcessDeathBeforeIndexImport` 验证 Commit 已确认时真实进程退出后的索引重建，测试日志 SHA-256 `fe58c952b7bebf3895fc433565dd0b4ea139ea28cfaeb6bdf489fcea6fd7f9d2`。
- `testCT154_CancellationStopsBeforePublishing`、`testCT238_BackupCancellationDoesNotModifyOriginals` 和 `testCT315_CancelledRestoreDoesNotCommit` 验证取消后不发布完成快照、源文件不变、恢复不提交。
- `testDirectoryBudgetIncludesBothInlineFilesAndChildSummaries` 验证直属文件和子目录摘要共同计入安全上限。
- `testEvictionRequestRemainsPendingUntilProviderReportsDataless` 验证驱逐请求完成后仍可处于等待释放状态。
- `SingleMacAcceptanceEvidenceTests` 现在要求实际驱逐前后状态、隐藏文件和空目录的报告字段。

## 阶段 2 · 资源限制与测量

V3 极宽目录需要一次性 materialize 直属文件、子目录摘要、JSON 和加密封装。在解码前检查 32,768 条和 16 MiB 的边界，超限时阻断新 Commit。读取现有 V3 的路径继续沿用既有格式。 [V4 可行性](V4_PAGED_DIRECTORY_FEASIBILITY.md)

Release `V3Acceptance` 可运行 `small <count> <bytes> [clustered|wide|deep|repeated]` 和 `large <logicalBytes> <physicalRatio>`。`V3PERF_PHASE` 输出阶段 RSS、进程峰值 RSS、已分配的暂存 SQLite 空间、Pack 缓冲载荷高水位、Spool、持久索引、缓存、本地镜像和卷剩余空间。同时每 250 ms 采样卷可用空间，结果可能包含同一卷其他任务的影响。V3 当前对节点和 Manifest 使用内存 `Data` 编码并由文件系统原子替换写出，没有单独的序列化或密码文暂存目录。夹具的随机块按块序号直接播种，避免大文件相邻 4 MiB 块重复而被去重。

### 本地 Release · 10 万文件

**PASS。** Apple M1 / macOS 27.2.1，100,000 个约 1 KiB 的文件。首次 43.42 秒，增量 27.50 秒，增量上传 0 B 且复用全部文件。峰值 RSS 169,820,160 B，持久目录 116,301,824 B，主库 82,550,784 B、WAL 33,554,432 B。完整恢复 100,000 个文件，40.58 秒，元数据失败 0。

阶段样本中，暂存 SQLite 物理占用最高 184,369,152 B，持久索引物理占用最高 184,877,056 B。Pack 载荷缓冲高水位 8,537,715 B，Spool 载荷高水位 8,388,071 B，备份后 Spool 为 0 B。本地镜像阶段样本最高 179,871,744 B。本测试未启用下载缓存，已采样的缓存占用为 0 B。备份进程采样的卷占用增量峰值为 1,074,393,088 B，恢复进程相对其启动基线追加 483,872,768 B。

极宽根目录包含 33,000 个文件时，备份在物化节点前因条数超限而停止。35 层目录、10,000 文件及另一个 10,000 重复内容文件夹具完成独立恢复，文件元数据失败均为 0。GitHub 虚拟运行器和本机的耗时与 RSS 仅按各自环境报告。

旧 V3 兼容 **PASS**。已有旧 Release 工具写入独立的 1,000 文件镜像，本轮 Release `restore-perf` 完整恢复 1,000 文件，校验 1,000 个数据块，元数据失败 0。此测试覆盖历史读取，旧应用打开新 SQLite 索引的回退流程另行验收。

### 本地 Release · 百万文件

**PASS（结束时持久目录口径）。** 同一 Release `V3Acceptance` 实际运行 1,000,000 个约 1 KiB 文件。首次 616.79 秒，增量 416.18 秒。增量复用全部文件，上传 0 B。峰值 RSS 为 125,075,456 B。持久目录 861,913,088 B，其中主库 826,720,256 B、WAL 33,554,432 B。完整恢复 1,000,000 个文件，438.09 秒，校验 1,000,000 个数据块，元数据失败 0。

| 资源 | 实际用量 |
|---|---:|
| 暂存 SQLite 阶段样本峰值 | 1,778,966,528 B |
| 持久索引物理阶段样本峰值（含 WAL） | 1,680,015,360 B |
| Pack 缓冲载荷高水位 | 8,945,840 B |
| Spool 载荷高水位 | 8,388,552 B |
| 本地镜像阶段样本峰值 | 1,799,835,648 B |
| 下载缓存阶段样本 | 0 B（本地镜像基准未启用下载缓存） |
| 备份进程所采样的卷占用增长峰值 | 4,580,659,200 B |
| 恢复进程相对其启动点的卷占用增长峰值 | 5,030,965,248 B |
| 结束后源夹具、镜像、数据库、恢复输出的物理占用合计 | 10,820,583,424 B |

全程额外采样 793 个卷可用空间值，观察到相对起点的最大净增长 4,572,073,984 B。测量中同一卷其他活动有空间释放，净增长不能当作 CodeTime 独占磁盘峰值。若 1 GB 上限也用于 SQLite 导入期间的主库加 WAL，当前短时峰值为 **FAIL**，仍需降低首次导入写放大。

本地性能产物哈希使用 Release 可执行文件 SHA-256 `aba08de5b2cf89adea893a6f8fdd61b6506acc66c5b63bac8bb167e8e6c7bc74`。两种规模均用 `Scripts/check_v3_performance.py <合并日志> --files <数量> --require-restore --require-resource-samples` 核对。百万备份与恢复日志 SHA-256 分别为 `7aaf666b35996b7d68a9cd35acb31383932f6f725eebfdbddc3e424068ae2332` 和 `838023d6a8467ec2ba607c1f9048133a61f03ccc9e5fc7e443339453fe951dc2`。

### 本地 Release · 单文件大文件

**PASS。** 夹具生成器原先用 `seed | 1` 给 LCG 播种，连续的 4 MiB 块会落到同一种子，1 GiB 文件因此约有 22% 的内容重复，首轮 888 个块引用只对应 693 个对象。修正为直接使用种子后重新生成夹具，以下均为修正后数据。10 万和百万文件夹具的每个文件都带唯一路径前缀，块内重复不影响文件级唯一性；百万文件索引仍为 1,000,000 个数据块，故两项规模无需重跑。

1 GiB 单文件首次 16.08 秒，上传 1,073,809,540 B / 891 个对象。覆盖文件中点 1 KiB 后增量 5.28 秒，仅上传 1,438,562 B / 1 个对象，其余 890 个块全部复用。备份阶段采样峰值 RSS 首次 502,906,880 B、增量 529,268,736 B，进程高水位 537,313,280 B；结束时持久目录 4,607,528 B（主库 442,368 B、WAL 4,132,392 B），Spool 载荷高水位 3,609,100 B、结束后 0 B，Pack 载荷高水位 0 B，下载缓存 0 B。完整恢复 1 GiB 用时 4.73 秒，下载 891 个块，峰值 RSS 84,541,440 B，元数据失败 0；恢复文件与源文件 SHA-256 均为 `35f9ddfd0adf1ccd5a4307e64d76b940e359ae7034f2075832939e8ae56cc472`，权限 0644 与修改时间一致。该场景采样的卷占用增长峰值为 2,163,290,112 B，2 GiB 首次备份为 4,321,288,192 B。

另用同一 Release 跑 2 GiB 单文件首次备份（`--no-incremental`）：32.58 秒，上传 2,147,619,460 B / 1,787 个对象，峰值 RSS 475,578,368 B，与 1 GiB 的约 0.5 GB 同级，没有按文件大小线性增长。该常数开销高于百万小文件场景（125 MB），主要来自大块编码和上传阶段的分配高水位；仍低于百万规模的 600 MB 上限，但列为后续优化项。

备份、恢复和 2 GiB 日志 SHA-256 分别为 `a7371f5c430e06194189d99ad801a4e3dcaf9ebd029ea65d4ad34f4e8ffb7d18`、`4864085188bca62b9eabcaa5bae9538bd236fc5d27f28eef1fc6cc9ff1ef1949` 和 `39a0d6b77ba395a37d2a54da1d587cccacf0403fa57da2d65e12b17a104e5001`；修正后的 Release 可执行文件 SHA-256 为 `d599251954298c2f4a6dc46035054b90a66b3e3fe6fe0bfa5d0efb6e8d43f026`。以上均为本机 Release 与本地镜像，不是真实 iCloud 验收。

## 阶段 3–4 · 真实 iCloud

**BLOCKED。** 2026-12-02 20:08 和 20:36（北京时间），既有和基于本次工作树重建的 Apple Development 签名包均通过签名、描述文件和容器检查。新包报告账户 token 存在，使用 `NSFileCoordinator` 成功写入 2,097,152 B 随机探针，实际 Provider 上传返回 `NSCocoaErrorDomain 4355`，预检退出 3，探针已清理。22:10 和 22:45 再次复测：原签名包和加入 `com.apple.developer.icloud-container-environment=Development` 的重新签名包结果相同；1 KiB、256 KiB、1 MiB、2 MiB 四种探针都在首次状态轮询返回 4355。`brctl status`/`dump` 显示 CloudDocs 已 caught-up（最后同步 20:42）、可用配额 1,665,958,728,875 B、无待上传项，`uploadError` 与 `syncUpError` 均为 none，说明账户的 iCloud Drive 正常，阻塞位于第三方 App ubiquity 容器的上传受理。系统账户设置、Provider 账号后台或容器的 iCloud Documents 配置仍需要账户持有人确认。签名诊断包中可执行文件的 SHA-256 为 `310f40ad46da35a36b2bda5d8bd3de5cae6c58642718f83765326fc79b8c3176`，探针日志 SHA-256 为 `8ca96886fb50fd387d62485177ded2f671a84f032b5321bce841e49bab97275f`。

单 Mac 验收在真实上传通过后才验证 `current → notDownloaded → current`。它要求独立恢复目录、逐文件 SHA-256、权限、修改时间、空目录、隐藏文件和符号链接。当前真实驱逐、重新下载和恢复均为 **NOT RUN**。 [iCloud 当前状态](ICLOUD_ACCEPTANCE_STATUS.md)

## 阶段 5–6 · 放行

2026-12-02 22:00 复核：远端没有 `v1.0.0-beta.6` 标签，最新预发布仍是 `v1.0.0-beta.5`；`5ec0559` 的 CI 与两次性能工作流均成功。本报告对应的代码修改仍在工作树中，尚未形成候选提交或 SHA。候选的完整回归、两种规模性能、实际签名包的单 Mac 证据、公证票据和 Gatekeeper 都是 Beta 6 发布门禁。当前缺少真实上传和后续往返证据，Beta 6 **BLOCKED**。本轮不把本地镜像测试写成 iCloud 验收。

GitHub 仓库未配置 `APPLE_PROVISIONING_PROFILE` 或当前工作流支持的公证密码项。Developer ID 候选、ZIP 和 DMG 公证及 Gatekeeper 验收均为 **NOT RUN**。
