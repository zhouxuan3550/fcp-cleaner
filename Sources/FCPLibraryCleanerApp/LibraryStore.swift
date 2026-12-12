// [INPUT]: Core 扫描与清理模型、系统权限和 App 持久化服务。
// [OUTPUT]: 可观察的资源库状态中心（存储属性、偏好持久化与启动引导）。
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

    var libraries: [LibraryRecord] = []
    var workDirectories: [URL] = []
    var workDirectoryStatuses: [URL: WorkDirectoryStatus] = [:]
    var possibleOrphanCaches: [PossibleOrphanCache] = []

    /// 目录级忽略集（标准化的绝对路径）。仅作用于自动发现与列表分层，
    /// 手动添加/拖入不受影响；绝不影响清理链路。
    var ignoredLibraryDirectories: [String] = UserDefaults.standard.stringArray(forKey: "ignoredLibraryDirectories") ?? [] {
        didSet {
            UserDefaults.standard.set(ignoredLibraryDirectories, forKey: "ignoredLibraryDirectories")
        }
    }

    var selectedID: LibraryRecord.ID?
    var lastKeyboardSelectionID: LibraryRecord.ID?
    var selectedVolumeURL: URL?
    var libraryFilter: LibraryFilter = .waiting
    var inactivityFilter: InactivityFilter = .all

    var librarySort = LibrarySort(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .sizeDescending {
        didSet {
            UserDefaults.standard.set(librarySort.rawValue, forKey: "librarySort")
        }
    }

    var searchText = ""

    var appearanceMode = AppearanceMode(rawValue: UserDefaults.standard.integer(forKey: "appearanceMode")) ?? .dark {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: "appearanceMode")
        }
    }

    var batchSelectedIDs = Set<LibraryRecord.ID>()

    var canToggleSelectedLibraryInBatch: Bool {
        guard let selected = selectedLibrary, !isPreflighting, !isCleaning else { return false }
        return batchCleanableLibraries.contains { $0.id == selected.id }
    }

    var cleanConfirmation: CleanConfirmation?
    var batchCleanConfirmation: BatchCleanConfirmation?
    var isBatchCleaning = false
    var isCleaning = false
    var isPreflighting = false
    var cleanupPreparationCompleted = 0
    var cleanupPreparationTotal = 0
    var batchCleanupCompleted = 0
    var batchCleanupTotal = 0
    var isDiscovering = false
    var discoveryError: String?
    var cleanupNotice: CleanupNotice?
    var pendingCleanupNotices: [CleanupNotice] = []

    /// Workflow Extension「归档就绪」意图：等该库首次扫描完成后自动进入确认弹窗。
    var pendingArchiveIntent: URL?
    var singleCleanupCompleted = 0
    var singleCleanupTotal = 0
    var cleaningLibraryID: LibraryRecord.ID?
    var cleanupSummary: CleanupSummary?

    /// 上次清理中断后重建的待清计划摘要（历史页入口），处置完毕自动清空。
    var interruptedCleanups: [InterruptedCleanupSummary] = []

    var lowSpaceWarnings: [DiskSpaceWarning] = []

    /// 废纸篓孤儿隔离舱批次：废纸篓已被用户清空、克隆仍持块引用。
    /// 感知定时器回填；历史页与仪表盘提示条据此展示「立即释放」。
    var orphanedVaultEntries: [CleanupHistoryEntry] = []

    var notificationsEnabled = UserDefaults.standard.object(forKey: "notificationsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled")
            NotificationController.shared.requestAuthorizationIfNeeded(enabled: notificationsEnabled)
        }
    }

    /// 低价值缓存重构开关：开启后扫描将波形/缩略图从渲染文件中拆分为独立
    /// 候选（高代价渲染文件随之保留），可单独清理。默认关闭。
    /// 运行期切换即时重扫（WP-2）；init 阶段赋值不触发 didSet。
    var lowValueCacheSplitEnabled = UserDefaults.standard.bool(forKey: "lowValueCacheSplitEnabled") {
        didSet {
            UserDefaults.standard.set(lowValueCacheSplitEnabled, forKey: "lowValueCacheSplitEnabled")
            lowValueCacheModeDidChange(from: oldValue)
        }
    }

    /// 隔离舱原位还原保留天数（0 = 关闭）。clonefile 同卷零占用。
    var vaultRetentionDays = UserDefaults.standard.object(forKey: "vaultRetentionDays") as? Int ?? 3 {
        didSet {
            UserDefaults.standard.set(vaultRetentionDays, forKey: "vaultRetentionDays")
        }
    }

    /// 清理前对内置卷创建 APFS 本地快照（外置卷系统机制不可用，自动跳过）。
    var cleanupSnapshotsEnabled = UserDefaults.standard.object(forKey: "cleanupSnapshotsEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(cleanupSnapshotsEnabled, forKey: "cleanupSnapshotsEnabled")
        }
    }

    var showsDashboard = false

    var lowSpaceWarningGB = max(10, UserDefaults.standard.integer(forKey: "lowSpaceWarningGB")) {
        didSet {
            UserDefaults.standard.set(lowSpaceWarningGB, forKey: "lowSpaceWarningGB")
            evaluateLowSpace()
        }
    }

    var scheduledCheckFrequency =
        ScheduledCheckFrequency(
            rawValue: UserDefaults.standard.string(forKey: ScheduledCheckController.frequencyStorageKey) ?? ""
        ) ?? .off
    {
        didSet {
            UserDefaults.standard.set(scheduledCheckFrequency.rawValue, forKey: ScheduledCheckController.frequencyStorageKey)
            scheduledCheckController.restart()
        }
    }

    let cleanupHistory = CleanupHistoryStore()

    @ObservationIgnored let cleanupCoordinator = CleanupCoordinator()

    @ObservationIgnored let bookmarks = SecurityScopedBookmarkManager()

    @ObservationIgnored private lazy var scheduledCheckController = ScheduledCheckController(store: self)

    @ObservationIgnored let cleanupJournal = CleanupTransactionJournal()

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

    /// 未使用时长筛选的截止时刻缓存（供 LibraryStore+Filtering 使用）。
    @ObservationIgnored var inactivityCutoffCache: (filter: InactivityFilter, cutoff: Date)?

    /// 菜单项禁用态（诊断导出进行中）。
    var isExportingDiagnostics: Bool { isExportingDiagnosticsInternal }

    /// 启动恢复任务；依赖存档的流程经它等待（自动发现、过期隔离舱清退、对账）。
    @ObservationIgnored private(set) var restoreTask: Task<Void, Never>?

    /// 存档恢复是否完成。完成前列表可能还是空的——界面据此不闪现「还没有资源库」。
    private(set) var hasRestoredPersistedState = false

    /// 单例入口是 shared；internal init 供测试构造隔离实例
    /// （@testable 下可见），避免测试并发修改共享状态。
    override init() {
        super.init()

        if UserDefaults.standard.object(forKey: "lowSpaceWarningGB") == nil { lowSpaceWarningGB = 100 }
        // 书签解析与卷信息探测是磁盘读（休眠机械盘 / 网络卷可达数秒）：在后台完成，
        // 首帧不再为此等待。恢复完成前列表为空，依赖它的流程经 restoreTask 等待。
        restoreTask = Task { [weak self] in
            await self?.restorePersistedState()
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
