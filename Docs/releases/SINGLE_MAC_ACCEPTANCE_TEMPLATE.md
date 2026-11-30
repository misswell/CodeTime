# iCloud 单 Mac 验收记录模板

将本文件复制为 `Docs/releases/<tag>-single-mac-acceptance.md`，用运行证据生成报告并提交到独立的 `release-acceptance` 分支。没有真实执行记录时不得发布 Stable。

本次范围内只验收 **单 Mac + iCloud Drive**；不要求第二台 Mac，也不把多设备能力作为发布阻塞条件。

- 发布 tag：TAG_PLACEHOLDER
- 构建 commit：COMMIT_PLACEHOLDER
- Candidate Artifact：CodeTime-VERSION-macos-universal.zip
- Candidate Artifact SHA-256：64HEX_PLACEHOLDER
- Candidate Workflow Run：RUN_ID_PLACEHOLDER
- Evidence SHA-256：EVIDENCE_HASH_PLACEHOLDER
- 执行时间：TIME_PLACEHOLDER
- 执行人：OPERATOR_PLACEHOLDER
- Mac：HOST_PLACEHOLDER / 设备 DEVICE_PLACEHOLDER / App VERSION_PLACEHOLDER

## 范围声明

本次发布只验收单 Mac + iCloud Drive；多设备能力不在本次发布范围内。

## 场景与结果

下载候选 workflow 生成的 ZIP，并在已登录 iCloud Drive 的 Mac 上执行：

```bash
Scripts/single_mac_acceptance.sh run "<candidate.zip>" "<build git sha>" "<new-run-directory>"
```

脚本校验候选 App 签名和 ZIP SHA-256。候选 App 使用临时目录与独立 iCloud 夹运行，
在同一台 Mac 上启动独立进程校验重启，并在上传确认后触发一次受控的进程崩溃。
原始输出保存在 `runtime.log`。运行成功时，`evidence/` 包含日志副本和从日志生成的
场景 JSON。报告记录运行日志和场景文件的合并 SHA-256。归档整个 `evidence/` 目录，不要编辑其中的场景或日志。
失败时保留原始日志用于排查。

必须覆盖：

| 场景 | 关键断言 |
|---|---|
| backup_created | commit_published=true |
| upload_confirmed | upload_confirmed=true, pending_tasks=0 |
| app_restart | snapshot_readable_after_restart=true |
| cache_cleared | cache_bytes=0 |
| redownload_from_icloud | redownloaded=true |
| restore_to_new_directory | restored_files=expected_files |
| sha256_all_files | sha256_all=true, checked_files=expected_files |
| metadata_and_symlinks | modes/mtimes/symlinks=true |
| upload_interruption | snapshot_not_published/spool_preserved/retry_completed=true |
| upload_crash_recovery | journal_recovered/no_duplicate_upload=true |
| restore_interruption | partial_rejected/resume_completed=true |
| gc_safe_single_device | active_restore_blocks_delete/referenced_objects_protected/pack_protected/incomplete_reference_aborts/resume_idempotent=true |
| space_management | spool_within_budget/cache_within_budget/locks_bounded=true |

生成报告：

```bash
Scripts/single_mac_acceptance.sh report \
  --evidence-dir "Docs/releases/<tag>-single-mac-evidence" \
  --tag "<tag>" --commit "<git sha>" \
  --candidate-sha "<zip sha256>" --candidate-name "<zip name>" \
  --run "<workflow-run-id>" --operator "<name>" \
  --out "Docs/releases/<tag>-single-mac-acceptance.md"
```

报告生成器和 `Scripts/require_single_mac_acceptance.sh` 会拒绝缺失场景、候选哈希不符、恢复文件未全量校验、占位符、与原始运行日志不一致的记录，以及标记为 `fixture` 的模拟证据。

## 原始证据

- 场景证据目录：EVIDENCE_DIR_PLACEHOLDER
- 门禁/日志：LOG_PLACEHOLDER
- 云端对象数量与本地空间前后：SPACE_PLACEHOLDER

## 结论

- 结果：由 `single_mac_acceptance.sh report` 生成，不得手填
- 未通过项与原因：无
