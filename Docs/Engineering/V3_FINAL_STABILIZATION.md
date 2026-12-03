# V3 最终稳定化

基线 `daeb38716e5829b3e171fa6cafbb3f0f4480053b`。同一 SHA 的常规 CI 和 10 万文件 Release 工作流成功。这两份证据用于对照，不能充当后续候选的验收。 [基线 CI](https://github.com/misswell/CodeTime/actions/runs/47104878944) · [基线性能](https://github.com/misswell/CodeTime/actions/runs/47104878850)

## 真实上传

应用和独立探针都使用生产协调写入与严格 Provider 确认链。自检增加签名和 profile 身份记录、写入前后文件属性、实际写入时长、容器边界、每次 Provider 状态和错误的结构化证据。原始错误记录 domain、code 和本地化描述，沿 NSError 链保留可诊断的字段，并遮盖账户和本地路径。上传确认、重读和超时规则沿用生产设置。

先用签名候选运行 `Scripts/icloud_preflight.sh --app <signed-app>`，只有输出 `ICLOUD_SELFTEST_READY` 才能进行 [单 Mac 往返](../releases/SINGLE_MAC_ACCEPTANCE_TEMPLATE.md)。真实上传仍返回 4355 时，本项 **BLOCKED**，驱逐、下载和真实恢复为 **NOT RUN**。

## 磁盘高水位

Release 工具在最高优先级专用线程按 25 ms 间隔物理采样；门禁仍按 100 ms 的标称证据周期计算，并用四次物理采样吸收托管运行器的唤醒量化。该策略只会增加采样次数，不改变 100 ms、500 ms 或 95% 门槛。日志的每一行包含单调时钟开始时间和采样自身耗时，数据库主文件、WAL、SHM、Journal、Spool、Cache、Recovery 与其他已知临时路径的逻辑长度和物理分配空间。目录中无内容时记 0，无法采集会使门禁失败。SQLite 和 Spool 使用固定路径或平面统计，其他目录定期完整扫描，Pack 内存载荷另有事件计数和高水位。

`Scripts/check_v3_performance.py` 从逐次样本重新计算监控窗口、最大间隔、平均和 p95、最大采样耗时、覆盖率、样本数以及字节高水位。任一间隔超过 500 ms、覆盖率不足 95%、资源缺失或摘要无法从原始记录复算时，不能通过。卷空间增长单列，可能包含同卷其他进程的活动。对非原子文件系统采样，最高观测值仍受真实采样间隔限制。

## 目录预算与格式兼容

目录的大小检查使用 V3 上传明文编码器。扫描后预检目录头、数组逗号、真实编码的路径与转义、子目录摘要及 Chunk/Pack 字段的保守上界。真正的分块边界、压缩长度和 Pack 偏移要等读文件和组包后才确定。临界目录可能因上界超过 16 MiB 而提前拒绝。生产节点构造完成后再次按实际明文验证上限。本地暂存单独保存未压缩 JSON 长度，压缩索引没有参与云端字节预算。生产仍保留 32,768 条和 16 MiB，V3 节点身份、提交协议和旧快照读取路径沿用既有格式。

新增回归覆盖 16 MiB 和超 1 B、32,768 与 32,769、Unicode 和转义、符号链接、长分块引用、Pack 引用、嵌套摘要，以及超限零上传。完整目录流式原型由 CI 的 `directory-streaming-prototype` 步骤测试。它验证 33,000 条场景的规范化字节、节点 ID、CTM1 与旧 CryptoBox 兼容、错误密钥和篡改认证、取消和失败后的工作目录清理。原型报告峰值 RSS、临时磁盘和各阶段用时，独立于生产备份。

## 候选门禁

推送到 `codex/release-candidates/*` 会运行完整 CI 与 10 万、百万文件 Release 矩阵。归档绑定候选 Git SHA、Run ID、Attempt、Release 二进制摘要、原始日志摘要及逐次磁盘证据。GitHub 的成功构建与真实 iCloud、Developer ID 公证、Gatekeeper 各自独立验证。真实单 Mac 全流程通过前 Beta 6 保持 **BLOCKED**。
