# CodeTime V3 Stabilization 验收报告

后续最终稳定化的实现、门禁定义和验收入口见 [V3 最终稳定化](V3_FINAL_STABILIZATION.md)。以下历史数字保留原采样口径。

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

**BLOCKED。** 2026-12-02 20:08 和 20:36（北京时间），既有和基于本次工作树重建的 Apple Development 签名包均通过签名、描述文件和容器检查。新包报告账户 token 存在，使用 `NSFileCoordinator` 成功写入 2,097,152 B 随机探针，实际 Provider 上传返回 `NSCocoaErrorDomain 4355`，预检退出 3，探针已清理。22:10 和 22:45 再次复测：原签名包和加入 `com.apple.developer.icloud-container-environment=Development` 的重新签名包结果相同；1 KiB、256 KiB、1 MiB、2 MiB 四种探针都在首次状态轮询返回 4355。`brctl status`/`dump` 显示 CloudDocs 已 caught-up（最后同步 20:42）、可用配额 1,665,958,728,875 B、无待上传项，`uploadError` 与 `syncUpError` 均为 none，当时没有观察到 CloudDocs 队列异常，应用容器探针仍在上传受理阶段受阻。账户、容器配置和 Provider 后端原因均未证实。签名诊断包中可执行文件的 SHA-256 为 `310f40ad46da35a36b2bda5d8bd3de5cae6c58642718f83765326fc79b8c3176`，探针日志 SHA-256 为 `8ca96886fb50fd387d62485177ded2f671a84f032b5321bce841e49bab97275f`。

单 Mac 验收在真实上传通过后才验证 `current → notDownloaded → current`。它要求独立恢复目录、逐文件 SHA-256、权限、修改时间、空目录、隐藏文件和符号链接。当前真实驱逐、重新下载和恢复均为 **NOT RUN**。 [iCloud 当前状态](ICLOUD_ACCEPTANCE_STATUS.md)

## 阶段 5–6 · 放行

2026-12-03 复核，上一轮整改已在 GitHub `main` 提交 `1c6e4fb1d6e0e214addc8dd352e1cbcb9d16e2ea`。该提交的完整 CI 和 10 万文件性能工作流均为 **PASS**，Attempt 均为 `1`。同 SHA 的百万文件专项单独归档。本报告前文的本机数字来自当时的开发工作树，归档的 GitHub 数字来自工作流固定 SHA。 [完整 CI](https://github.com/misswell/CodeTime/actions/runs/46996737923) · [10 万性能](https://github.com/misswell/CodeTime/actions/runs/46996738085) · [百万文件专项](https://github.com/misswell/CodeTime/actions/runs/47046063778)

Beta 6 **BLOCKED**。完整回归、两种规模的性能与磁盘高水位、实际签名包的单 Mac 证据、公证票据和 Gatekeeper 都必须通过候选 SHA 对应的检查。真实上传阻塞，真实驱逐、重新下载和独立目录恢复为 **NOT RUN**。

GitHub 仓库未配置 `APPLE_PROVISIONING_PROFILE` 或当前工作流支持的公证密码项。Developer ID 候选、ZIP 和 DMG 公证及 Gatekeeper 验收均为 **NOT RUN**。

## 2026-12-03 Review 复核

| GitHub `1c6e4fb`，Attempt 1 | 状态 | 归档结果 |
|---|---|---|
| 完整 CI `46996737923` | PASS | 433 项中 430 项通过、3 项跳过、0 项失败。原始日志摘要 `1142c29de96bfedf056e7c8d0ec727d32ec5ee1453093fcc0197ad2ad8134713` |
| Release 10 万 `46996738085` | PASS | 峰值 RSS 214,941,696 B，持久目录 116,301,824 B，增量 0 B，完整恢复 100,000 文件，元数据失败 0。日志摘要 `77d2fcc01c458cd6d17478de74faaeaa925500b61e74f6e8f17b72bc364e71c1` |
| Release 百万 `47046063778` | PASS（当时门禁） | 峰值 RSS 222,871,552 B，结束时持久目录 861,908,992 B，导入期阶段采样 1,680,015,360 B，增量 0 B。首次备份 706.28 秒、增量 429.99 秒、完整恢复 1,000,000 文件 391.47 秒，元数据失败 0。日志摘要 `a2162b2a0307297a95455c3a4f8d3c1fd6a691d07b33d765f14b5024c5e6809f` |

极宽目录现在在扫描之后、任何新对象上传前检查全部目录预算。扫描以 SQLite 汇总直属条目和 V3 JSON 的保守字节估算，包含 FastCDC 可产生的分块引用和复用的 Pack 引用。构建节点前复查实际数据。定向回归覆盖 32,768 条通过、32,769 条拒绝且写入事件为零，以及 16 MiB 和字节边界。33,000 文件流式格式原型能生成可由既有 `CryptoBox` 解密、节点 ID 一致的 V3 节点。 [兼容性原型](V4_PAGED_DIRECTORY_FEASIBILITY.md)

Release 极宽压力测试 **PASS**。33,000 个直属文件的预留元数据为 25,022,754 B，备份在预检拒绝。镜像只有已经初始化的格式和设备元数据，对象、Pack、目录节点、Manifest 和 Commit 文件数均为零。首次批量索引事务故障测试通过，确认回滚索引、保留 pending、恢复 WAL 模式，之后重试成功写入 50,000 条并提交快照。

本轮最终代码工作树的全量 XCTest **PASS**。437 项中 434 项通过、3 项跳过、0 项失败。跳过项为独立扫描上限专项、真实 APFS 卷写满和真实 iCloud 单 Mac 往返。完整日志 SHA-256 `e3a92199d0ceb28d9790fa3f5e90af8dc2f020d3fa6532a466aa6770533258e9`。本轮修复提交的 GitHub CI 为 **NOT RUN**，上表为 `1c6e4fb` 的 GitHub 基线验收。

旧 V3 兼容复验 **PASS**。本轮同一个 Release 工具从旧版写出的独立镜像恢复 1,000 文件、1,016,890 B，元数据失败 0。恢复日志 SHA-256 `4a120ebcb636fcd32820f20aef55c4780d473be18005d24b4bc0d5f96970f368`。

首次大批量导入原先在 WAL 写满后检查点，卷上同时保留约两份新索引页。空白文件与块索引、主库不超过 64 MiB、至少 50,000 文件时，SQLite 可用 `DELETE` 回滚日志提交同一事务。它保留数据库原有页，新页直接进入主库。连接占用导致切换失败时沿用 WAL。扫描暂存压缩载荷并回收已处理行的空间。Release 每 100 ms 记录主库、WAL、回滚日志、暂存库和卷占用，另保留 Pack 和 Spool 高水位。持续采样的持久目录上限与结束时上限一样，分别为 250 MB 和 1 GB。测试卷占用还受同卷进程影响。

启动、云端状态复查、备份前后都检查待修复的 Commit 索引。失败后 60 秒再试，同一进程合并重叠的修复请求。重建保持跨进程独占租约，不再次发布 Commit。不满足提交确认时保留待修复记录。

本机当前 Release 的 10 万文件、完整恢复和磁盘高水位门禁 **PASS**。峰值 RSS 169,181,184 B，结束时数据库目录 82,604,184 B，采样中持久索引最高 84,008,960 B、暂存 SQLite 合计最高 140,476,416 B。首次备份 44.66 秒，增量 29.43 秒且上传 0 B，完整恢复 100,000 文件用时 38.90 秒，元数据失败 0。日志摘要 `8c51984a613626c6a8829fddec541a5e4a0cf02520cfeda4bda79928d207c661`。

同一 Release 的百万文件、完整恢复与磁盘高水位门禁 **PASS**。进程峰值 RSS 484,163,584 B，峰值出现在首次上传阶段，仍低于 600 MB。结束时持久目录 826,769,560 B，采样峰值 838,987,776 B。首次备份用时 546.73 秒，增量 379.26 秒并复用全部文件、上传 0 B。恢复验证 1,000,000 文件和 1,000,000 数据块，用时 387.65 秒，元数据失败 0。

| 百万文件本机 Release 采样高水位 | 首次备份 | 无改动增量 |
|---|---:|---:|
| 持久主库 | 838,926,336 B | 838,926,336 B |
| 持久 WAL | 4,259,840 B | 24,576 B |
| 持久回滚日志 | 28,672 B | 0 B |
| 扫描主库 | 838,926,336 B | 1,157,693,440 B |
| 扫描 WAL | 0 B | 0 B |
| 扫描回滚日志 | 7,901,184 B | 8,138,752 B |
| 暂存数据库合计 | 1,014,542,336 B | 1,333,673,984 B |
| Pack 载荷 | 8,945,840 B | 0 B |
| Spool 物理占用 | 8,388,608 B | 0 B |
| 卷占用相对本次备份启动的增长 | 3,847,471,104 B | 1,354,936,320 B |

备份高水位采样分别为 5,142 和 3,563 次。包括夹具生成、首次和增量在内的备份进程相对启动时的卷净增长最高 8,754,008,064 B，恢复进程相对其启动点另增长最高 4,820,066,304 B。两种规模的 Release 工具 SHA-256 为 `f2d63a25de14ad94ea252410300da9bb0e59dcfb7ea3b519a5b2b789819262a2`。百万日志摘要 `bc1002e4ade3f406877d8765d98b335daf4afbb67651c4af03a4fc001ac54090`。

2026-12-03 签名包使用生产协调写入，2 MiB 写盘 **PASS**，真实 Provider 确认 **BLOCKED**。独立探针使用同 App ID、团队、描述文件和 iCloud entitlement，复现 `NSCocoaErrorDomain 4355`。Apple API 和实际签名描述文件都核对了 `iCloud.com.codetime.app`。根因仍未确认。真实单 Mac 驱逐、重新下载和恢复 **NOT RUN**。 [iCloud 证据摘要](ICLOUD_ACCEPTANCE_STATUS.md)
