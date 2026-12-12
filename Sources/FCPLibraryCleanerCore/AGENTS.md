# FCPLibraryCleanerCore/
> L2 | Parent: /AGENTS.md

Core 识别 FCP 结构并计算指纹。App 只通过计划和清理引擎执行移动；未知结构不得进入计划。

BulkDirectoryWalker.swift: 批量读取目录元数据并回退兼容遍历。
CacheClassifier.swift: 按白名单区分缓存与受保护内容。
CleanupEngine.swift: 清理前逐项复核并移入废纸篓，发送只读进度。
CleanupPlan.swift: 生成清理计划和持久文件指纹。
CleanupThroughputIndex.swift: 按磁盘归纳历史清理吞吐。
ExternalCacheBookmarkProbe.swift: 只读解析 Settings.plist 中的非 symlink 外置缓存位置（用于孤立缓存去误报）。
FCPStructureRules.swift: 定义库级和 Event 级候选路径规则。
FinalCutBackupsAudit.swift: 只读审计 ~/Movies/Final Cut Backups.localized 自动备份空间分布。
LibraryDiscoveryRules.swift: 验证资源库发现候选与 .fcpbundle 结构（CLI 目录批量发现复用）。
LibraryInspector.swift: 只读遍历并输出目录报告。
LibraryScanner.swift: 扫描资源库与外置缓存，聚合候选结果。
LibraryUseDetector.swift: 检查目标资源库是否被 Final Cut Pro 使用。
Models.swift: 定义跨模块扫描、候选和清理数据模型。
ObservedAnalysisBreakdown.swift: FCP 10/11 受保护分析文件（Optical Flow / Magnetic Mask 等）只读细粒度分类统计。
OriginalMediaLinkAudit.swift: 只读审计 Original Media 库外符号链接、按目录/卷分组、断链明细与 Markdown/CSV 导出。
ReclaimableSpaceEstimate.swift: 估算 APFS 独占可释放空间。
ScanControl.swift: 传播扫描取消请求（Synchronization.Mutex）。
SubprocessRunner.swift: 统一子进程执行器（真正并发排空 stdout/stderr 与强制超时终止）。
TrashItemSnapshot.swift: 记录废纸篓条目身份以支持后续核对。
VolumeMountRules.swift: 核对挂载卷和文件系统状态。
VolumeScanProfile.swift: 按设备特征确定扫描额度。
VolumeTraversalScheduler.swift: 按卷共享目录遍历并发预算。

[PROTOCOL]: Update this header on change, then check AGENTS.md
- `RelativeFingerprint.swift: 相对路径内容签名——隔离舱克隆完整性核验的唯一依据（与位置 / inode 无关）。
VaultManager.swift` - APFS clonefile 隔离舱：批次克隆/原位还原/过期清退/只读汇总与一键清退（同卷限定）。
