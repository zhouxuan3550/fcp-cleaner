// [INPUT]: Core 扫描/清理模型与发现流程元数据。
// [OUTPUT]: 资源库记录（含预检错误类型）、通知与确认弹窗的状态模型。
// [POS]: 自 LibraryStore.swift 拆分的纯状态模型；行为见同名扩展。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation
import Observation
import SwiftUI

enum DiscoverySource: String, Codable, Sendable {
    case manualAdd
    case workDirectory
    case spotlightSearch

    /// Sidebar-row suffix; manually added libraries stay unlabeled.
    var title: String? {
        switch self {
        case .manualAdd: nil
        case .workDirectory: String(localized: "工作目录")

        case .spotlightSearch: String(localized: "本机发现")
        }
    }
}

enum PreflightFailure {
    case known(CleanupError)

    case unknown

    var advice: String {
        guard case .known(let error) = self else {
            return String(localized: "检查资源库和磁盘状态，仍失败时请重新扫描。")
        }
        switch error {
        case .originalsUnavailable:
            return String(localized: "接回素材盘，核对原片后重新扫描。")
        case .libraryInUse:
            return String(localized: "关闭正在使用此库的 Final Cut Pro、Motion 或 Compressor 后重新检查。")
        case .usageUnknown:
            return String(localized: "退出剪辑和转码应用后重新检查。仍无法确认时，请检查系统访问权限。")
        case .recoveryWriteFailed:
            return String(localized: "检查可用空间和写入权限后，在清理记录中核对未完成的任务。")
        case .volumeOffline:
            return String(localized: "连接原磁盘并确认已挂载，然后重新扫描。")
        case .readOnlyVolume:
            return String(localized: "检查磁盘只读状态和缓存目录的写入权限，再重新检查。")
        case .permissionDenied:
            return String(localized: "在 Finder 中检查资源库和缓存目录的访问权限，再重新检查。")
        case .invalidLibrary, .unknownStructure, .fileChanged, .scanIncomplete:
            return String(localized: "资源库或缓存已变化，请重新扫描后再清理。")
        case .trashFailed:
            return String(localized: "检查磁盘空间和废纸篓权限，再重新检查。")
        }
    }
}

@Observable @MainActor
final class LibraryRecord: Identifiable {
    let id = UUID()

    let url: URL

    /// 卷身份。init 只采用调用方预取的值，或纯路径推导的占位值——零磁盘访问；
    /// 占位记录随后由 `backfillVolumeMetadata` 在后台补齐。
    private(set) var volumeURL: URL
    private(set) var volumeName: String
    private(set) var volumeID: String?

    /// false = 卷身份仍是路径推导的占位值（等待后台回填）。
    @ObservationIgnored private(set) var hasResolvedVolumeMetadata = false

    var previousSnapshot: LibraryScanResult?
    var inventory = StorageInventory() { didSet { cachedSpaceToFree = nil } }
    var editingLock = false { didSet { cachedSpaceToFree = nil } }
    var editingEvents = Set<String>() { didSet { cachedSpaceToFree = nil } }
    var sharedURLs = Set<URL>() { didSet { cachedSpaceToFree = nil } }
    var unavailableVolumes = Set<URL>() { didSet { cachedSpaceToFree = nil } }
    var growth: [CacheGrowth] = []
    var rescanAfterCancellation = false
    var reconnectSelection = false
    var expectedVolumes: [URL: String] = [:]
    var scanResult: LibraryScanResult? {
        didSet {
            if let scanResult { previousSnapshot = scanResult }
            cachedSpaceToFree = nil
        }
    }

    @ObservationIgnored private var cachedSpaceToFree: Int64?
    var isScanning = false
    var isQueued = false
    var usedCachedScan = false
    var scanProgress = ScanProgress(files: 0, directories: 0, allocatedBytes: 0)

    var scanPartialResults: ScanPartialResults?
    var scanError: String?
    var cleanupError: String?
    var preflightFailure: PreflightFailure?
    var blockedRequest: CleanupRequest?
    var lastCleanup: CleanupResult?
    var failedCleanupPlan: CleanupPlan?
    var failedCleanupRunID: UUID?
    var cleanupBeforeSize: Int64?
    var cleanupAfterSize: Int64?
    var inspectorReport: InspectionReport?
    var isInspecting = false
    var accessReport: VolumeAccessReport?
    var isDiagnosingVolume = false
    var lastAccessibleAt: Date?
    var lastScanned: Date?
    var lastKnownTotalSize: Int64?
    var lastKnownCleanableSize: Int64?
    var pendingFreedSize: Int64 = 0
    var lastActivity: Date?
    var ignoredUntil: Date?
    let discoverySource: DiscoverySource?
    @ObservationIgnored var scanControl: ScanControl?
    @ObservationIgnored var liveEvents: FSEventsLiveLease?
    @ObservationIgnored var eventWatchID = UUID()

    @ObservationIgnored var eventRefreshTask: Task<Void, Never>?
    var eventRefreshPending = false

    init(
        url: URL, restored: RestoredLibrary? = nil, discoveredVia source: DiscoverySource? = nil,
        prefetched: ValidatedLibraryCandidate? = nil
    ) {
        self.url = url
        // P0-2.2：init 绝不触发文件系统调用。卷信息要么是发现/恢复流程在后台取齐的
        // 预取值，要么是纯路径推导的占位值；缺的部分由后台回填。
        let metadata = prefetched?.metadata ?? VolumeMetadata.derived(fromPath: url.path)
        volumeURL = metadata.volumeURL
        volumeName = metadata.volumeName
        volumeID = metadata.volumeID
        hasResolvedVolumeMetadata = prefetched?.metadata != nil
        lastScanned = restored?.metadata.lastScanned
        lastKnownTotalSize = restored?.metadata.totalAllocatedSize
        lastKnownCleanableSize = restored?.metadata.cleanableSize
        lastActivity = restored?.metadata.lastActivity ?? metadata.lastActivity
        ignoredUntil = restored?.metadata.ignoredUntil
        discoverySource = restored?.metadata.discoverySourceRaw.flatMap(DiscoverySource.init(rawValue:)) ?? source
    }

    /// 用后台探测结果覆盖卷身份；已有活动时间不被覆盖（它由扫描流程持续刷新）。
    func applyVolumeMetadata(_ metadata: VolumeMetadata) {
        volumeURL = metadata.volumeURL
        volumeName = metadata.volumeName
        volumeID = metadata.volumeID
        hasResolvedVolumeMetadata = true
        if lastActivity == nil { lastActivity = metadata.lastActivity }
    }

    /// 纯 stat 调用，无隔离状态；只允许在后台线程调用（扫描收尾路径与元数据预取）。
    nonisolated static func activityDate(for libraryURL: URL) -> Date? {
        MainThreadIOAssert.assertOffMainThread("LibraryRecord.activityDate")
        let database = libraryURL.appendingPathComponent(FCPStructureRules.libraryDatabaseName)
        return (try? FileManager.default.attributesOfItem(atPath: database.path)[.modificationDate]) as? Date
    }

    var displayName: String { url.deletingPathExtension().lastPathComponent }

    func acceptPartialResults(_ partial: ScanPartialResults, control: ScanControl) {
        guard isScanning, scanControl === control, !control.isCancelled,
            partial.completedDirectories > (scanPartialResults?.completedDirectories ?? 0)
        else { return }
        scanPartialResults = partial
    }

    func acceptLiveCacheChange(watchID: UUID) -> Bool {
        guard eventWatchID == watchID else { return false }
        eventRefreshPending = true
        if !isScanning { scanResult = nil }
        return true
    }

    /// 当前扫描中已确认（confirmed）候选的原始合计，不扣已清理量。
    /// 与 Core 的 confirmedCleanableSize 同口径；展示与门槛一律用 cleanableDisplaySize。
    var spaceToFree: Int64 {
        if let cachedSpaceToFree { return cachedSpaceToFree }

        let total =
            scanResult?.cacheItems
            .filter { isPermitted($0) }
            .reduce(0) { $0 + $1.allocatedSize } ?? 0
        cachedSpaceToFree = total
        return total
    }

    /// 全界面唯一的「可清理」展示口径：有扫描结果时取已确认候选并扣除
    /// 已清理未重扫部分（pendingFreedSize）；无结果时回退上次扫描持久值
    /// （该值在清理落账时已同步扣减，不再重复扣 penalty）。
    /// 侧栏行、筛选计数、排序、详情概览/清理栏与批量门槛共用此属性。
    var cleanableDisplaySize: Int64 {
        if editingLock { return 0 }
        let base = scanResult != nil ? spaceToFree : (lastKnownCleanableSize ?? 0)

        let penalty = scanResult != nil ? pendingFreedSize : 0
        return max(0, base - penalty)
    }
}

/// 后台发现流程取齐的建档元数据；已入库 URL 的 metadata 为 nil（复用现有记录，不再探测）。
struct ValidatedLibraryCandidate: Sendable {
    let url: URL
    var metadata: VolumeMetadata? = nil
}

struct CleanupNotice: Identifiable {
    let id = UUID()

    let title: String
    let libraryCount: Int
    let freedSize: Int64
    let cleanedItemCount: Int
    let categories: Set<CacheCategory>
    let errorCount: Int
    let errorMessage: String?

    /// 单库清理成功且产生隔离舱批次时填充：通知浮层提供「原位还原」快捷入口。
    var undoHistoryEntryID: UUID? = nil

    /// 非清理类反馈（如原位还原结果）的自定义副标题，避免拼出「移入废纸篓 0 KB」。
    var customSummary: String? = nil
    var wasCancelled = false
}

struct ScanHealthSummary: Sendable {
    let total: Int
    let scanned: Int
    let cacheReused: Int
    let failed: [String]
    let neverScanned: Int
}

struct WorkDirectoryStatus: Sendable {
    let discoveredCount: Int
    let failed: Bool
    let updatedAt: Date
}

struct DiskSpaceWarning: Identifiable {
    var id: URL { volumeURL }

    let volumeURL: URL
    let name: String
    let availableSize: Int64
    let cleanableSize: Int64
}

struct VolumeAccessReport: Identifiable {
    var id: URL { libraryURL }

    let libraryURL: URL
    let volumeName: String?
    let mounted: Bool
    let writable: Bool
    let checkedAt: Date
}

/// 失败重试只复用本次请求。Event 入口已将计划裁剪到所选范围。
struct CleanupRequest {
    let plan: CleanupPlan
    let isRetry: Bool
    var resuming: UUID? = nil
}

@MainActor
final class CleanConfirmation: Identifiable {
    let id = UUID()

    let record: LibraryRecord
    let plan: CleanupPlan
    let isRetry: Bool
    let initiallyIncludedURLs: Set<URL>?
    let resuming: UUID?

    init(record: LibraryRecord, plan: CleanupPlan, isRetry: Bool = false, initiallyIncludedURLs: Set<URL>? = nil, resuming: UUID? = nil) {
        self.resuming = resuming
        self.record = record
        self.plan = plan
        self.isRetry = isRetry
        self.initiallyIncludedURLs = initiallyIncludedURLs
    }
}

@MainActor
struct BatchCleanupEntry {
    let record: LibraryRecord
    let plan: CleanupPlan
}

@MainActor
final class BatchCleanConfirmation: Identifiable {
    let id = UUID()

    struct Blocked: Identifiable {
        let id: UUID
        let name: String
        let reason: String
    }

    let entries: [BatchCleanupEntry]
    let blocked: [Blocked]

    let scope: [UUID: Set<URL>]?
    let goalGap: Int64?
    init(entries: [BatchCleanupEntry], blocked: [Blocked] = [], scope: [UUID: Set<URL>]? = nil, goalGap: Int64? = nil) {
        self.goalGap = goalGap
        self.scope = scope
        self.entries = entries
        self.blocked = blocked
    }

    var totalSpaceToFree: Int64 {
        entries.reduce(0) { $0 + $1.plan.spaceToFree }
    }
}
