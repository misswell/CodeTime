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

`v3 performance` 工作流可手动触发，也会每周运行。它用 `V3Acceptance` 在本地镜像上对 100 万个各 1 KiB 的文件执行首次和增量备份，并归档带提交标识的日志。

门禁要求两次备份都提交成功，第二次复用全部文件且上传 0 B。峰值 RSS 上限为 2.80 GB，备份进程中的数据库目录占用上限为 3.35 GB（含 WAL）。阈值为历史基准预留了运行器波动空间。10 万文件 350 MB 的产品目标另行跟踪。

```bash
swift build --package-path Packages/CodeTimeKit -c release --product V3Acceptance
BIN="$(swift build --package-path Packages/CodeTimeKit -c release --show-bin-path)/V3Acceptance"
WORK="$(mktemp -d)"
"$BIN" perf "$WORK" small 1000000 1024 > "$WORK/performance.log" 2>&1
python3 Scripts/check_v3_performance.py "$WORK/performance.log"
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

百万文件两次备份均提交成功，增量复用全部文件且上传 0 B，实测日志通过百万文件门禁。
