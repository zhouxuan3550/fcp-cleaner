// [INPUT]: Core 扫描与清理模型、系统权限、独立子 Store（AppPreferencesStore / CleanupWorkflowState）与持久化服务。
// [OUTPUT]: 资源库协调状态中心（组合偏好/清理状态子容器与目录浏览态，负责启动引导与协调）。
// [POS]: 模型见 LibraryStoreModels.swift；筛选/偏好/扫描/清理见同名扩展。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor
final class LibraryStore: NSObject {
    static let shared = LibraryStore()

    nonisolated static let minimumCleanableSize: Int64 = 200 * 1_024 * 1_024

    // MARK: - 独立子状态容器（按更新频次隔离观察图）

    let preferences: AppPreferencesStore
    let cleanupState = CleanupWorkflowState()
    let cleanupHistory: CleanupHistoryStore

    // MARK: - 目录浏览与筛选态

    var libraries: [LibraryRecord] = []
    var workDirectories: [URL] = []
    var workDirectoryStatuses: [URL: WorkDirectoryStatus] = [:]
    var possibleOrphanCaches: [PossibleOrphanCache] = []
    var selectedID: LibraryRecord.ID?
    var lastKeyboardSelectionID: LibraryRecord.ID?
    var selectedVolumeURL: URL?
    var libraryFilter: LibraryFilter = .waiting
    var inactivityFilter: InactivityFilter = .all
    var searchText = ""
    var batchSelectedIDs = Set<LibraryRecord.ID>()
    var isDiscovering = false
    var discoveryError: String?
    var lowSpaceWarnings: [DiskSpaceWarning] = []
    var showsDashboard = false
    var showsBatchDetail = false
    var diskCapacities: [URL: DiskCapacity] = [:]
    var preferredDisk: URL?
    var viewingDiskDependencies = false
    var editingActive = false
    @ObservationIgnored var editingObserver: NSObjectProtocol?

    /// 存档恢复是否完成。完成前列表可能还是空的——界面据此不闪现「还没有资源库」。
    private(set) var hasRestoredPersistedState = false

    // MARK: - 偏好属性转发（委托给 AppPreferencesStore，保持调用方与 Binding 兼容）

    var ignoredLibraryDirectories: [String] {
        get { preferences.ignoredLibraryDirectories }
        set { preferences.ignoredLibraryDirectories = newValue }
    }

    var librarySort: LibrarySort {
        get { preferences.librarySort }
        set { preferences.librarySort = newValue }
    }

    var appearanceMode: AppearanceMode {
        get { preferences.appearanceMode }
        set { preferences.appearanceMode = newValue }
    }

    var notificationsEnabled: Bool {
        get { preferences.notificationsEnabled }
        set {
            preferences.notificationsEnabled = newValue
            NotificationController.shared.requestAuthorizationIfNeeded(enabled: newValue)
        }
    }

    var lowValueCacheSplitEnabled: Bool {
        get { preferences.lowValueCacheSplitEnabled }
        set {
            let oldValue = preferences.lowValueCacheSplitEnabled
            preferences.lowValueCacheSplitEnabled = newValue
            lowValueCacheModeDidChange(from: oldValue)
        }
    }

    var vaultRetentionDays: Int {
        get { preferences.vaultRetentionDays }
        set { preferences.vaultRetentionDays = newValue }
    }

    var cleanupSnapshotsEnabled: Bool {
        get { preferences.cleanupSnapshotsEnabled }
        set { preferences.cleanupSnapshotsEnabled = newValue }
    }

    var lowSpaceWarningGB: Int {
        get { preferences.lowSpaceWarningGB }
        set {
            preferences.lowSpaceWarningGB = newValue
            evaluateLowSpace()
        }
    }

    var scheduledCheckFrequency: ScheduledCheckFrequency {
        get { preferences.scheduledCheckFrequency }
        set {
            preferences.scheduledCheckFrequency = newValue
            scheduledCheckController.restart()
        }
    }

    // MARK: - 清理流程状态转发（委托给 CleanupWorkflowState）

    var cleanConfirmation: CleanConfirmation? {
        get { cleanupState.cleanConfirmation }
        set { cleanupState.cleanConfirmation = newValue }
    }

    var batchCleanConfirmation: BatchCleanConfirmation? {
        get { cleanupState.batchCleanConfirmation }
        set { cleanupState.batchCleanConfirmation = newValue }
    }

    var isBatchCleaning: Bool {
        get { cleanupState.isBatchCleaning }
        set { cleanupState.isBatchCleaning = newValue }
    }

    var isCleaning: Bool {
        get { cleanupState.isCleaning }
        set { cleanupState.isCleaning = newValue }
    }

    var isPreflighting: Bool {
        get { cleanupState.isPreflighting }
        set { cleanupState.isPreflighting = newValue }
    }

    var cleanupPreparationCompleted: Int {
        get { cleanupState.cleanupPreparationCompleted }
        set { cleanupState.cleanupPreparationCompleted = newValue }
    }

    var cleanupPreparationTotal: Int {
        get { cleanupState.cleanupPreparationTotal }
        set { cleanupState.cleanupPreparationTotal = newValue }
    }

    var batchCleanupCompleted: Int {
        get { cleanupState.batchCleanupCompleted }
        set { cleanupState.batchCleanupCompleted = newValue }
    }

    var batchCleanupTotal: Int {
        get { cleanupState.batchCleanupTotal }
        set { cleanupState.batchCleanupTotal = newValue }
    }

    var singleCleanupCompleted: Int {
        get { cleanupState.singleCleanupCompleted }
        set { cleanupState.singleCleanupCompleted = newValue }
    }

    var singleCleanupTotal: Int {
        get { cleanupState.singleCleanupTotal }
        set { cleanupState.singleCleanupTotal = newValue }
    }

    var cleaningLibraryID: LibraryRecord.ID? {
        get { cleanupState.cleaningLibraryID }
        set { cleanupState.cleaningLibraryID = newValue }
    }

    var cleanupSummary: CleanupSummary? {
        get { cleanupState.cleanupSummary }
        set { cleanupState.cleanupSummary = newValue }
    }

    var cleanupNotice: CleanupNotice? {
        get { cleanupState.cleanupNotice }
        set { cleanupState.cleanupNotice = newValue }
    }

    var pendingCleanupNotices: [CleanupNotice] {
        get { cleanupState.pendingCleanupNotices }
        set { cleanupState.pendingCleanupNotices = newValue }
    }

    var pendingArchiveIntent: URL? {
        get { cleanupState.pendingArchiveIntent }
        set { cleanupState.pendingArchiveIntent = newValue }
    }

    var interruptedCleanups: [InterruptedCleanupSummary] {
        get { cleanupState.interruptedCleanups }
        set { cleanupState.interruptedCleanups = newValue }
    }

    var orphanedVaultEntries: [CleanupHistoryEntry] {
        get { cleanupState.orphanedVaultEntries }
        set { cleanupState.orphanedVaultEntries = newValue }
    }

    var canToggleSelectedLibraryInBatch: Bool {
        guard let selected = selectedLibrary, !isPreflighting, !isCleaning else { return false }
        return batchCleanableLibraries.contains { $0.id == selected.id }
    }

    // MARK: - 内部服务与调度句柄（不参与 SwiftUI 观察）

    @ObservationIgnored let cleanupCoordinator: CleanupCoordinator
    @ObservationIgnored let bookmarks: SecurityScopedBookmarkManager
    @ObservationIgnored private lazy var scheduledCheckController = ScheduledCheckController(store: self)
    @ObservationIgnored let cleanupJournal: CleanupTransactionJournal
    @ObservationIgnored var interruptedReconciliationID = UUID()
    @ObservationIgnored let scanCache = ScanResultCache()
    @ObservationIgnored var metadataQuery: NSMetadataQuery?
    @ObservationIgnored private var didBeginAutomaticDiscovery = false
    @ObservationIgnored var discoveryRunID = UUID()
    @ObservationIgnored var orphanDiscoveryTask: Task<Void, Never>?
    @ObservationIgnored var pendingMergeCount = 0
    @ObservationIgnored let scanQueue = LibraryScanQueue()
    @ObservationIgnored var noticeDismissalTask: Task<Void, Never>?

    /// 当前清理执行任务（单库/批量共用）；cancelCleanup() 通过它协作式取消。
    @ObservationIgnored var cleanupTask: Task<Void, Never>?
    @ObservationIgnored var lastLowSpaceNotification: [URL: Date] = [:]
    @ObservationIgnored var lastAutomaticLowSpaceScan: [URL: Date] = [:]
    @ObservationIgnored var spaceMonitorTask: Task<Void, Never>?
    @ObservationIgnored var isEvaluatingLowSpace = false

    /// 评估在途期间又有新请求（快速拖动预警阈值、扫描风暴）时置位；
    /// 本轮结束后按最新状态重跑一次，保证最后一次变更不被吞掉。
    @ObservationIgnored var needsLowSpaceReevaluation = false
    @ObservationIgnored var orphanVaultCheckTask: Task<Void, Never>?
    @ObservationIgnored var workDirectoryMonitor: WorkDirectoryMonitor?
    @ObservationIgnored private var volumeMountMonitor: VolumeMountMonitor?
    @ObservationIgnored var snoozeExpiryTask: Task<Void, Never>?
    @ObservationIgnored var saveRecentsTask: Task<Void, Never>?
    @ObservationIgnored var isExportingDiagnosticsInternal = false

    /// 忽略目录的标准前缀缓存（供 LibraryStore+Orphans 的 isLibraryIgnored 使用）。
    @ObservationIgnored var ignoredPrefixCache: (source: [String], prefixes: [String])?

    /// 派生列表、计数与非活跃截止时刻缓存（供 LibraryStore+Filtering 使用）。
    @ObservationIgnored let catalogMemo = CatalogFilterMemo()

    /// 菜单项禁用态（诊断导出进行中）。
    var isExportingDiagnostics: Bool { isExportingDiagnosticsInternal }

    /// 启动恢复任务；依赖存档的流程经它等待（自动发现、过期隔离舱清退、对账）。
    @ObservationIgnored private(set) var restoreTask: Task<Void, Never>?

    /// 单例入口是 shared；internal init 供测试构造隔离实例（可注入独立偏好与书签管理器）。
    init(
        preferences: AppPreferencesStore = AppPreferencesStore(),
        bookmarks: SecurityScopedBookmarkManager = SecurityScopedBookmarkManager(),
        restoreOnInit: Bool = true,
        cleanupHistory: CleanupHistoryStore = CleanupHistoryStore(),
        cleanupJournal: CleanupTransactionJournal = CleanupTransactionJournal(),
        cleanupCoordinator: CleanupCoordinator = CleanupCoordinator()
    ) {
        self.cleanupHistory = cleanupHistory
        self.cleanupJournal = cleanupJournal
        self.cleanupCoordinator = cleanupCoordinator
        self.preferences = preferences
        self.bookmarks = bookmarks
        super.init()
        if restoreOnInit {
            // 书签解析与卷信息探测是磁盘读（休眠机械盘 / 网络卷可达数秒）：在后台完成，
            // 首帧不再为此等待。恢复完成前列表为空，依赖它的流程经 restoreTask 等待。
            restoreTask = Task { [weak self] in
                await self?.restorePersistedState()
            }
        } else {
            hasRestoredPersistedState = true
        }
    }

    /// 启动恢复：解析书签 → 建档 → 卷身份校验 → 恢复工作目录。全部磁盘读在后台。
    private func restorePersistedState() async {
        let restored = await bookmarks.resolveStoredLibraries()
        for entry in restored {
            let url = entry.metadata.url
            if let existing = libraries.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
                // 恢复途中该库已被手动添加：把存档元数据补到新记录上，避免本会话丢失上次扫描信息。
                if existing.lastScanned == nil {
                    existing.lastScanned = entry.metadata.lastScanned
                    existing.lastKnownTotalSize = entry.metadata.totalAllocatedSize
                    existing.lastKnownCleanableSize = entry.metadata.cleanableSize
                    existing.ignoredUntil = entry.metadata.ignoredUntil
                }
                continue
            }
            let record = LibraryRecord(url: url, restored: entry, prefetched: entry.prefetched)
            // 卷身份绑定：同一路径当前挂载的若是另一块盘（UUID 不同），拒绝复活旧条目，
            // 防止把上一块盘的扫描元数据安到异盘同名资源库上。
            if let saved = entry.metadata.volumeUUIDRaw,
                let current = record.volumeID,
                saved != current
            {
                continue
            }
            preferences.restoreProtection(record)
            libraries.append(record)
        }
        if selectedID == nil { selectedID = libraries.first?.id }
        workDirectories = await bookmarks.resolveStoredWorkDirectories()
        hasRestoredPersistedState = true
    }

    func beginAutomaticDiscovery() {
        guard !didBeginAutomaticDiscovery else { return }
        didBeginAutomaticDiscovery = true
        NotificationController.shared.requestAuthorizationIfNeeded(enabled: notificationsEnabled)
        flushRecentsOnTermination()
        // 存档恢复是后台磁盘读：等它就位再启动依赖它的流程（卷监控、过期隔离舱清退、对账、扫描）。
        Task { [weak self] in
            guard let self else { return }
            await self.restoreTask?.value
            self.startAfterRestore()
        }
    }

    private func startAfterRestore() {
        cleanupHistory.purgeExpiredVaults(keeping: libraries.map(\.url), retentionDays: vaultRetentionDays)
        startOrphanVaultMonitoring()
        startSpaceMonitoring()
        observeEditingActivity()
        if workDirectoryMonitor == nil { workDirectoryMonitor = WorkDirectoryMonitor(store: self) }
        workDirectoryMonitor?.updateWatched(paths: workDirectories.map(\.path))
        if volumeMountMonitor == nil { volumeMountMonitor = VolumeMountMonitor(store: self) }
        volumeMountMonitor?.start()
        pruneOrphanedCaches()
        scheduledCheckController.restart()
        reconcileInterruptedCleanup()
        scheduleSnoozeExpiryRefresh()
        for library in libraries where library.scanResult == nil && !library.isScanning && !isLibraryIgnored(library) {
            scan(library, force: false)
        }
        discoverLibraries()
    }
}
