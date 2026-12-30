# FCPLibraryCleanerApp/
> L2 | Parent: /AGENTS.md

主窗口从 `FCPLibraryCleanerApp` 进入 `ContentView`。`LibraryStore` 汇集扫描、发现和清理状态。视图只能调用 Store 的安全入口，不直接删除资源库文件。

- APFSSnapshotGuard.swift: 清理前创建并核对 APFS 快照。
- AppIntents.swift: 暴露只读快捷指令入口。
- AppPreferencesStore.swift: 独立可观察轻量偏好容器（UserDefaults 注入与隔离）。
- AppStateDirectory.swift: 结构化状态文件统一目录（Application Support/com.fcpcleaner.app/State/）。
- BrandLinksView.swift: 品牌及外部链接视图。
- ButtonStyles.swift: 共用按钮样式与减少动态效果适配。
- CleanupCoordinator.swift: 协调单库和批量清理，逐项记录移动回执，历史刷盘成功后提交已完成项。
- AtomicFileStore.swift: 后台串行原子文件存储 actor（防抖 / 立即落盘 / 读改写 / durable 刷盘）。
- CleanupHistoryStore.swift: 持久化清理历史与隔离舱关联（后台加载 + 加载前变更缓冲回放；vaultID 置 nil 后必须落盘）。
- MainThreadIOAssert.swift: Debug 门禁——被标记的同步磁盘 I/O 函数从主线程调用即断言失败。
- VolumeMetadataPrefetcher.swift: 卷元数据后台预取（LibraryRecord.init 因此零文件系统调用）。
- CleanupSummaryModels.swift: 清理摘要与展示状态模型。
- CleanupThroughputStore.swift: 按磁盘保存清理吞吐样本。
- CleanupTransactionJournal.swift: 按轮次和卷身份持久化计划、移动回执与未完成项，严格读改写。
- CleanupWorkflowState.swift: 独立可观察清理流程状态容器（确认弹窗/进度/通知/中断事务/孤儿隔离舱）。
- ContentView.swift: 组合主窗口、弹窗和通知浮层。
- DashboardView.swift: 按磁盘选择候选、目标可用容量推荐、关联工作目录与原片依赖。
- StoragePlanning.swift: 汇总卷与目录身份、保护和排除项、推荐排序及清理计划裁剪。
- ViewsPlanningSupport.swift: 已选清单、预检操作、剪辑保护、增长条目与复扫快照。
- CacheGrowth.swift: 按库、事件和类别保存本地增长样本和清理后基线。
- DesignTokens.swift: 颜色、字体、布局及兼容玻璃效果。
- DiagnosticsExporter.swift: 导出诊断资料。
- FCPLibraryCleanerApp.swift: 注册主窗口、设置窗口、历史窗口、菜单栏及键盘命令。
- FSEventsCheckpoint.swift: 保存卷日志检查点。
- FSEventsHistoryProbe.swift: 校验历史事件能否支持缓存复用。
- FSEventsLiveLease.swift: 历史回放校验与交接零盲窗租约，长期监视委托给 VolumeFSEventsHub。
- VolumeFSEventsHub.swift: 按物理卷复用的 FSEvents 总线（每卷单流 + 排序路径表路由 + Mutex 线程安全）。
- FinderServiceProvider.swift: 与 Finder 服务交互。
- LibraryCatalogMemo.swift: 派生列表、筛选计数与非活跃截止时刻的零脏风险 memoization。
- LibraryScanQueue.swift: 调度多资源库扫描请求。
- LibrarySizeTrend.swift: 保存资源库体积趋势。
- LibraryStore+BatchCleanup.swift: 按有效勾选冻结请求、逐库预检，列明受阻库，单独确认通过部分。
- LibraryStore+Cleanup.swift: 限定 Event 的预检和重试、按回执重建待办、用户确认与通知原位还原。
- LibraryStore+Discovery.swift: 发现与载入资源库。
- LibraryStore+Filtering.swift: 筛选/排序枚举与派生列表、批量选择状态。
- LibraryStore+LiveCache.swift: 处理实时缓存失效和清理通知队列。
- LibraryStore+Orphans.swift: 收集只读孤立缓存信息。
- LibraryStore+Preferences.swift: 外观模式、计划类别集合与低价值拆分模式切换重扫。
- LibraryStore+Scanning.swift: 启动扫描、合并进度和保存结果。
- LibraryStore.swift: LibraryStore 存储属性、初始化（书签恢复）与自动发现入口。
- LibraryStoreModels.swift: 资源库记录、预检错误类型、清理通知（含 undoHistoryEntryID）等状态模型。
Localizable.xcstrings: 界面简体中文源文案和英文翻译。
- NotificationController.swift: 发送系统通知。
- OrphanCacheDiscovery.swift: 在工作目录查找疑似孤立缓存。
- ScanProgressCoalescer.swift: 合并高频扫描进度。
- ScanResultCache.swift: 持久化扫描结果与 FSEvents 检查点。
- ScheduledCheckController.swift: 管理定期检查。
- SecurityScopedBookmarkManager.swift: 保存和恢复目录访问权限。
- HistoryVaultAccess.swift: 复核原卷和系统废纸篓，按实际批次确认可清退的克隆。
- TrashRestoreService.swift: 按资源库卷、缓存卷、条目快照和候选规则执行普通独占恢复。
- TrashPurgeJournal.swift: 记录定向清空废纸篓的恢复信息。
- TrashPurgeService.swift: 执行经确认的定向清空。
- UpdateController.swift: 管理 Sparkle 更新。
- ViewsArchiveReadinessCard.swift: 详情页明细 Tab 只读外链原片分组、断链列表与 Markdown/CSV 导出卡。
- ViewsConfirmationSheets.swift: 显示单库、批量清理确认与结果。
- ViewsHeader.swift: 标题栏及全局导航控件。
- ViewsLibraryDetail.swift: 展示概览、明细、单库记录、Event 操作入口和固定清理栏。
- ViewsSettingsAndHistory.swift: 独立设置窗口的扫描与提醒、清理与恢复、通用分组，以及隔离舱按需汇总与确认。
- ViewsSidebar.swift: 资源库筛选、方向键选择、扫描进度和批量操作。
- VolumeMountMonitor.swift: 监视挂载状态。
- WorkDirectoryMonitor.swift: 监视工作目录变化。
- WorkflowSnapshotBridge.swift: 跨进程只读快照桥接（主 App 写入、Workflow Extension 2.0 读取空间健康卡）。

- MediaReviewSession.swift: 独立原片核对任务、检索、失效与全量 CSV。
- ViewsMediaReview.swift: 单库明细与总览共用的原片核对窗口、候选定位和导出。

[PROTOCOL]: Update this header on change, then check AGENTS.md

## 拆分视图与 Store（§6 ≤800 行）

- `ViewsDetailScanState.swift` / `ViewsDetailCharts.swift` / `ViewsDetailCleanupCards.swift` / `ViewsDetailHistory.swift` - 详情面板按职责拆分；清理状态持续显示预检原因和恢复操作
- `ViewsSidebarRows.swift` / `ViewsBatchControls.swift` - 侧栏行与批量控件；清理受阻行可悬停查看错误
- `ViewsCleanupHistory.swift` - 全局清理记录窗口
- `ViewsCleanupSupport.swift` / `ViewsCleanupNotice.swift` - 确认弹窗支撑与通知（含原位还原按钮）
- `APFSSnapshotGuard.swift` - 清理前 APFS 快照
- `DashboardView.swift` - 总览仪表盘
- `ScanResultCache.swift` - 缓存含 lowValueCacheEnabled 模式隔离
- `LibraryStore.swift` + `LibraryStoreModels.swift` / `LibraryStore+Filtering.swift` / `LibraryStore+Preferences.swift` / `LibraryStore+BatchCleanup.swift` - Store 按职责拆分（存储属性留在主文件）
