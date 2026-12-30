# FCPLibraryCleanerAppTests/
> L2 | Parent: /AGENTS.md

测试只使用临时资源库和注入服务。不得访问或清理用户真实项目。

- StoragePlanningTests.swift: 跨卷范围、同名卷、保护、增长、前台限流及可选原生窗口渲染。
- AtomicFileStoreTests.swift: 验证延迟写入、立即保存、严格读改写和删除顺序。
- BatchSelectionScopeTests.swift: 验证跨筛选勾选、禁用排队项和取消入口。
- CleanupRequestTests.swift: 验证预检重试范围、断盘、历史刷盘与回执恢复。指定 FCP_PURGE_TEST_VOLUME 时在该测试卷实测双库移动及恢复。
- TrashRestoreServiceTests.swift: 验证普通恢复的身份、卷、候选、目标冲突和并发校验。
- APFSSnapshotGuardTests.swift: 验证快照条件与失败回退。
- AppIntentsTests.swift: 验证只读快捷指令入口。
- BatchPreflightSnapshotTests.swift: 验证批量预检与进程占用快照复核。
- CatalogMemoAndPreferencesTests.swift: 验证 P4-6.1 偏好隔离、清理状态转发与派生列表 memoization。
- CleanupCoordinatorTests.swift: 验证执行结果、吞吐记录和 Event 路径预选。
- CleanableDisplaySizeTests.swift: 验证「可清理」唯一展示口径与清理落账一致性。
- CleanupHistoryFileTests.swift: 验证历史文件持久化。
- CleanupTransactionJournalTests.swift: 验证中断清理事务记录。
- DashboardRankingTests.swift: 验证总览推荐排序。
- DiagnosticsExporterTests.swift: 验证诊断导出与路径脱敏。
- FSEventsCheckpointTests.swift: 验证增量缓存检查点。
- IgnoreAndSnoozeTests.swift: 验证忽略与延后提醒状态。
- LibraryScanQueueTests.swift: 验证扫描请求调度。
- LibrarySizeTrendTests.swift: 验证体积历史与增长计算。
- LibraryStoreStateMachineTests.swift: 验证扫描状态切换与取消。
- MainThreadIOMigrationTests.swift: 验证 P0-2.2 后台书签恢复、卷元数据回填与主线程零磁盘 I/O。
- OrphanCacheDiscoveryTests.swift: 验证只读孤立缓存识别。
- OrphanVaultTests.swift: 验证 P0-2.3 Finder 清空废纸篓后的孤儿隔离舱感知与释放。
- ScanResultCacheTests.swift: 验证扫描结果缓存写入与复用。
- ScheduledCheckTests.swift: 验证定时检查调度。
- SmartEventPreselectionTests.swift: 验证 P3-5.3 按活跃期智能 Event 预选策略。
- StatePersistenceMigrationTests.swift: 验证 P4-6.2 吞吐/趋势/书签从 UserDefaults 无缝迁移至 State/*.plist。
- TrashPurgeJournalTests.swift: 验证定向删除的中断日志。
- TrashPurgeServiceTests.swift: 验证临时样本上的定向删除约束。
- VolumeFSEventsHubTests.swift: 验证按卷单流复用、路径路由无短路、零泄漏注销与重入防死锁。
- VolumeFairScanQueueTests.swift: 验证 P1-3.2 跨卷公平扫描调度与防队头阻塞。
- VolumeHotPlugTests.swift: 验证磁盘断开与重连状态。
- WorkflowCallbackTests.swift: 验证 Workflow Extension 回调状态。
- WorkflowSnapshotBridgeTests.swift: 验证 P3-5.2 Workflow Extension 2.0 共享只读快照桥接。

- MediaReviewSessionTests.swift: 原片核对范围、失效、检索与交接清单。

[PROTOCOL]: Update this header on change, then check AGENTS.md
- `VaultManagerTests.swift` - 隔离舱闭环/T-PERF-03/清退/汇总与一键清退
- `VaultClosureAndModeSwitchTests.swift` - WP-1 关联落盘红线与 WP-2 模式切换重扫
- `LowValueCacheSplitTests.swift` - 低价值拆分三态
- `DiagnosticsExporterTests.swift` - 诊断导出、路径脱敏与媒体清单（`MediaInventoryTests`）
