# 性能基准（CT-094 / CT-095 / CT-115）

## 设计

- 基准在**独立子进程**（`CodeTimeCrashChild bench`）中运行，因此 `RUSAGE_SELF` 与 `ru_maxrss` 精确反映本次基准，不受 XCTest 进程历史影响。
- Kopia 子进程 CPU 单独用 `RUSAGE_CHILDREN` 计量。
- 数据集包含：普通文件（内容随序号变化）、嵌套目录、空文件、隐藏文件、Unicode/特殊字符文件名、符号链接。
- 恢复后逐文件比对**大小 + SHA-256**，并校验目录结构、隐藏文件存在性；任何不一致使基准以非零退出码失败（`contentCheck: FAIL`）。

## 规模

| 规模 | 文件数 | 入口 |
|---|---:|---|
| Small | 300 | `Scripts/benchmark.sh small`（也在 XCTest CT-094） |
| Medium | 10,000 | `Scripts/benchmark.sh medium`（也在 XCTest CT-095） |
| Large | 100,000 | `Scripts/benchmark.sh large` |
| Stress | 1,000,000 | `Scripts/benchmark.sh stress`（夜间/手动） |

## 指标

`backupDurationMs`、`incrementalBackupDurationMs`、`restoreDurationMs`、`totalDurationMs`、`cpuUserSec`、`cpuSysSec`、`kopiaChildCpuUserSec`、`kopiaChildCpuSysSec`、`peakMemoryMB`、`snapshotFiles`、`verifiedFiles`、`contentMismatches`、`contentCheck`。

## 回归阈值

`Docs/Engineering/perf-baseline.json` 记录稳定环境实测值；`Scripts/benchmark.sh --check [small|medium]` 在以下情况失败（退出码 4）：

- 内容校验失败；
- 备份或恢复耗时 > 基线 × 2.5；
- 峰值内存 > 基线 × 1.5。

阈值刻意宽松，用于拦截数量级退化，不用于卡 CI 抖动。

## Cloud Format v3 百万文件回归

`v3 performance` 在 PR 与推送上检查 10 万文件，每周与手动工作流检查百万文件。Beta 候选运行检查两种规模。工作流用 Release `V3Acceptance` 执行首次、增量和完整恢复，并归档绑定候选 SHA、运行与执行轮次的证据。

门禁要求两次备份都提交成功，增量完全复用且上传 0 B，并且恢复文件数完整、元数据失败为 0。10 万文件要求峰值 RSS ≤ 350 MB、数据库目录 ≤ 250 MB。百万文件要求峰值 RSS ≤ 600 MB、数据库目录 ≤ 1 GB。数据库目录包含 WAL，独立记录 SQLite 主库和 WAL 大小。测试使用本地镜像。

```bash
swift build --package-path Packages/CodeTimeKit -c release --product V3Acceptance
BIN="$(swift build --package-path Packages/CodeTimeKit -c release --show-bin-path)/V3Acceptance"
WORK="$(mktemp -d)"
"$BIN" perf "$WORK" small 1000000 1024 > "$WORK/performance.log" 2>&1
"$BIN" restore-perf "$WORK" "$WORK/restored" >> "$WORK/performance.log" 2>&1
python3 Scripts/check_v3_performance.py "$WORK/performance.log" --files 1000000 --require-restore
```

### 2026-12-01 本地镜像实测

同一台 Mac，文件大小 1 KiB。数据库目录值取增量完成时，包含 WAL。SQLite 主库值取进程退出后。

| 规模 | 指标 | 基线 | 本轮 |
|---|---|---:|---:|
| 10 万 | 数据库目录 | 288,481,832 B | 179,988,896 B |
| 10 万 | SQLite 主库 | 168,595,456 B | 138,592,256 B |
| 10 万 | 峰值 RSS | 383,664,128–481,574,912 B | 457,768,960 B |
| 100 万 | 数据库目录 | 2,890,510,536 B | 1,800,884,000 B |
| 100 万 | 峰值 RSS | 2,322,907,136 B | 2,146,025,472 B |
| 100 万 | 首次备份 | 372.36 秒 | 311.94 秒 |
| 100 万 | 增量备份 | 207.07 秒 | 192.41 秒 |

10 万文件首次备份用时 27.38 秒，增量 14.11 秒且上传 0 B。完整恢复用时 40.88 秒，校验 100,000 个数据块，文件元数据失败 0。峰值 RSS 高于 350 MB 目标。

百万文件两次备份均提交成功，增量复用全部文件且上传 0 B。该历史结果按 2.80 GB RSS、3.35 GB 数据库的旧回归阈值检查。

### 2026-12-02 `ad26ec6` 的 GitHub 基线

同一提交完整回归通过。百万文件 GitHub 性能运行测得峰值 RSS 2,870,919,168 B、数据库目录 1,798,745,432 B，未通过当时的性能工作流。该测量早于磁盘辅助管线。 [性能运行](https://github.com/misswell/CodeTime/actions/runs/46773825723)

### 2026-12-02 磁盘辅助管线中间测量

工作树以 `ad26ec6ff031c39a49e2877e6d99717752b6200d` 为基线。测试快照 SHA-256 为 `aca6e6a49b27f998cc08cdbd879068f2d3d32703bf9f05d2ae437c93d3066b79`，运行环境为本机 Release 本地镜像。该快照使用分批扫描、对象位置暂存和逐目录构建，早于本地索引压缩。

| 规模 | 首次 | 增量 | 峰值 RSS | 数据库目录 | 恢复 |
|---|---:|---:|---:|---:|---|
| 10 万 | 43.00 秒 | 26.35 秒 | 318,504,960 B | 228,348,784 B | 100,000 文件，元数据失败 0 |
| 100 万 | 575.65 秒 | 400.62 秒 | 553,467,904 B | 2,700,099,760 B | 见最终压缩版本复测 |

两种规模都完成首次和增量提交，增量复用全部文件且上传 0 B。百万文件内存达到阈值，数据库目录仍超限。首次和增量用时较旧基线上升。

### 2026-12-02 紧凑索引版本

实测环境为 macOS 27.2.1、Apple M1、16 GiB 内存。Release `V3Acceptance` 的 SHA-256 为 `d7786bca7af61cf97b44af8c8b547c3176d364760223deeaf49441ba6be9694f`。源码基于 `ad26ec6ff031c39a49e2877e6d99717752b6200d`，测试快照 SHA-256 为 `a4dc6feeae046fa279f7e55db6753021616fdeaa8c3012fb70bd1a1e80d9dccb`，与本地 `Packages/CodeTimeKit` 内容一致。

| 规模 | 首次 | 增量 | 峰值 RSS | 数据库目录 | SQLite 主库 / WAL | 恢复 |
|---|---:|---:|---:|---:|---:|---|
| 10 万 | 46.33 秒 | 29.61 秒 | 277,692,416 B | 116,301,824 B | 82,550,784 B / 33,554,432 B | 100,000 文件，39.05 秒 |
| 100 万 | 547.50 秒 | 396.34 秒 | 633,208,832 B | 861,908,992 B | 826,716,160 B / 33,554,432 B | 本轮未执行 |

10 万文件的首次与增量均提交，增量上传 0 B，恢复校验 100,000 个数据块且文件元数据失败 0。计量目录为持久索引所在 `appdata`，单次运行的私有 SQLite 暂存位于临时目录，正常结束后删除。既有数据库的可重用空页由 SQLite 管理，备份流程不强制压缩原有数据库文件。

百万文件两次备份提交成功，增量复用全部文件且上传 0 B。数据库目录达标，RSS 超过 600 MB 上限。此快照早于扫描自动释放池和压缩缓冲区复用调整，结果不作为后续提交的放行证据。
