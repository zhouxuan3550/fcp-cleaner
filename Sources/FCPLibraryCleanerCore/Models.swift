// [INPUT]: 扫描、占用判断、文件操作和持久化的状态。
// [OUTPUT]: 共享数据模型和本地化错误，区分占用、无法确认和恢复写入失败。
// [POS]: Core 对外类型。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

public enum CacheCategory: String, CaseIterable, Codable, Sendable {
    case renderFiles
    case proxyMedia
    case optimizedMedia
    case analysisFiles
    case opticalFlow
    case stabilization
    case thumbnails
    case waveform
    case otherCache
    public static let cleanableCases: [CacheCategory] = [.renderFiles, .proxyMedia, .optimizedMedia]
    public var displayName: String {
        switch self {
        case .renderFiles: "Render Files"
        case .proxyMedia: "Proxy Media"
        case .optimizedMedia: "Optimized Media"
        case .analysisFiles: "Analysis Files"
        case .opticalFlow: "Optical Flow"
        case .stabilization: "Stabilization"
        case .thumbnails: "Thumbnail Cache"
        case .waveform: "Waveform Cache"
        case .otherCache: "Other Regeneratable Cache"
        }
    }
}

public enum DetectionConfidence: String, Codable, Sendable {
    case confirmed
    case likely
    case unknown
}

public enum CacheStorage: String, Codable, Sendable {
    case library
    case external
}

public struct CacheItem: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let category: CacheCategory
    public let allocatedSize: Int64
    public let logicalSize: Int64
    public let confidence: DetectionConfidence
    public let ruleID: String
    public var eventName: String? {
        FCPStructureRules.candidateLocation(for: url, ruleID: ruleID)?.eventName
    }
    public let storage: CacheStorage
    public let fingerprint: FileFingerprint
    public let reclaimableEstimate: ReclaimableSpaceEstimate?

    /// 与位置 / inode 无关的内容签名（批量遍历路径产出；旧缓存与回退路径为 nil）。
    /// 隔离舱据此登记克隆的完整性依据，入舱时不必再遍历一遍克隆。
    public let relativeFingerprint: RelativeFingerprint?
    public var id: URL { url }

    public init(
        url: URL,
        category: CacheCategory,
        allocatedSize: Int64,
        logicalSize: Int64,
        confidence: DetectionConfidence,
        ruleID: String,
        storage: CacheStorage = .library,
        fingerprint: FileFingerprint,
        reclaimableEstimate: ReclaimableSpaceEstimate? = nil,
        relativeFingerprint: RelativeFingerprint? = nil
    ) {
        self.url = url
        self.category = category
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.confidence = confidence
        self.ruleID = ruleID
        self.storage = storage
        self.fingerprint = fingerprint
        self.reclaimableEstimate = reclaimableEstimate
        self.relativeFingerprint = relativeFingerprint
    }
}

public enum ProtectionReason: String, Codable, Sendable {
    case libraryDatabase
    case eventDatabase
    case originalMedia
    case symbolicLink
    case unknownStructure
}

public struct ProtectedItem: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let reason: ProtectionReason
    public var id: URL { url }

    public init(url: URL, reason: ProtectionReason) {
        self.url = url
        self.reason = reason
    }
}

public enum ObservedCacheCategory: String, Codable, Sendable {
    case analysisFiles
}

/// A recognized generated-data location that remains excluded from every cleanup plan.
public struct ObservedCacheItem: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let category: ObservedCacheCategory
    public let allocatedSize: Int64
    public let logicalSize: Int64
    public let confidence: DetectionConfidence
    public let ruleID: String
    public var id: URL { url }

    public init(
        url: URL,
        category: ObservedCacheCategory,
        allocatedSize: Int64,
        logicalSize: Int64,
        confidence: DetectionConfidence,
        ruleID: String
    ) {
        self.url = url
        self.category = category
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.confidence = confidence
        self.ruleID = ruleID
    }
}

public struct ScanIssue: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let message: String
    public var id: String { "\(url.path):\(message)" }

    public init(url: URL, message: String) {
        self.url = url
        self.message = message
    }
}

public struct ScanProgress: Sendable, Equatable {
    public let files: Int
    public let directories: Int
    public let allocatedBytes: Int64
    public init(files: Int, directories: Int, allocatedBytes: Int64) {
        self.files = files
        self.directories = directories
        self.allocatedBytes = allocatedBytes
    }
}

/// Display-only totals collected from directories whose fingerprints completed.
public struct ScanPartialResults: Sendable, Equatable {
    public let completedDirectories: Int
    public let totalDirectories: Int
    public let allocatedByCategory: [CacheCategory: Int64]
    public init(completedDirectories: Int, totalDirectories: Int, allocatedByCategory: [CacheCategory: Int64]) {
        self.completedDirectories = completedDirectories
        self.totalDirectories = totalDirectories
        self.allocatedByCategory = allocatedByCategory
    }
}

/// Snapshot of FCP core data captured during a completed scan.
public struct CoreDataSnapshot: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let size: Int64
    public let modificationTime: TimeInterval
    public var id: URL { url }

    public init(url: URL, size: Int64, modificationTime: TimeInterval) {
        self.url = url
        self.size = size
        self.modificationTime = modificationTime
    }
}

public struct DirectoryChangeSnapshot: Codable, Hashable, Sendable, Identifiable {
    public let url: URL
    public let fingerprint: FileFingerprint
    public var id: URL { url }

    public init(url: URL, fingerprint: FileFingerprint) {
        self.url = url
        self.fingerprint = fingerprint
    }
}

/// A lightweight validation token for reusing a completed scan. It intentionally tracks only
/// FCP databases and recognized generated-data directories; cleanup still performs a fresh
/// fingerprint check immediately before moving anything.
public struct LibraryChangeToken: Codable, Hashable, Sendable {
    public let coreDataSnapshots: [CoreDataSnapshot]
    public let generatedDirectories: [DirectoryChangeSnapshot]
    public init(
        coreDataSnapshots: [CoreDataSnapshot],
        generatedDirectories: [DirectoryChangeSnapshot]
    ) {
        self.coreDataSnapshots = coreDataSnapshots
        self.generatedDirectories = generatedDirectories
    }
}

public struct LibraryScanResult: Codable, Sendable {
    public let libraryURL: URL
    public let totalAllocatedSize: Int64
    public let totalLogicalSize: Int64
    public let coreDataSnapshots: [CoreDataSnapshot]
    public let cacheItems: [CacheItem]
    public let observedCacheItems: [ObservedCacheItem]
    public let protectedItems: [ProtectedItem]
    public let issues: [ScanIssue]
    public let changeToken: LibraryChangeToken?

    /// Event 目录名 → 最近修改时间（用于“剪辑进行中”徽章；路径级元数据，
    /// 不解析 FCP 私有模型格式）。旧缓存缺字段按 nil 解码。
    public var eventModifiedDates: [String: Date]? = nil

    /// Original Media 外链原片只读审计；旧缓存缺字段按 nil 解码。
    public var externalOriginalMedia: ExternalOriginalMediaSummary? = nil
    public init(
        libraryURL: URL,
        totalAllocatedSize: Int64,
        totalLogicalSize: Int64,
        coreDataSnapshots: [CoreDataSnapshot],
        cacheItems: [CacheItem],
        observedCacheItems: [ObservedCacheItem],
        protectedItems: [ProtectedItem],
        issues: [ScanIssue],
        changeToken: LibraryChangeToken? = nil,
        eventModifiedDates: [String: Date]? = nil,
        externalOriginalMedia: ExternalOriginalMediaSummary? = nil
    ) {
        self.libraryURL = libraryURL
        self.totalAllocatedSize = totalAllocatedSize
        self.totalLogicalSize = totalLogicalSize
        self.coreDataSnapshots = coreDataSnapshots
        self.cacheItems = cacheItems
        self.observedCacheItems = observedCacheItems
        self.protectedItems = protectedItems
        self.issues = issues
        self.changeToken = changeToken
        self.eventModifiedDates = eventModifiedDates
        self.externalOriginalMedia = externalOriginalMedia
    }

    public var confirmedCleanableSize: Int64 {
        cacheItems
            .filter { $0.confidence == .confirmed }
            .reduce(0) { $0 + $1.allocatedSize }
    }

    /// A range for permanently deleting all confirmed cache items, when every
    /// involved volume provides the required allocation metadata.
    public var reclaimableEstimate: ReclaimableSpaceEstimate? {
        let confirmed = cacheItems.filter { $0.confidence == .confirmed }
        guard !confirmed.isEmpty else { return nil }

        var minimum: Int64 = 0
        var maximum: Int64 = 0
        for item in confirmed {
            guard let estimate = item.reclaimableEstimate else { return nil }

            let (nextMinimum, minOverflow) = minimum.addingReportingOverflow(estimate.minimumBytes)

            let (nextMaximum, maxOverflow) = maximum.addingReportingOverflow(estimate.maximumBytes)
            guard !minOverflow, !maxOverflow else { return nil }
            minimum = nextMinimum
            maximum = nextMaximum
        }
        return ReclaimableSpaceEstimate(minimumBytes: minimum, maximumBytes: maximum)
    }

    public var externalCleanableSize: Int64 {
        cacheItems
            .filter { $0.confidence == .confirmed && $0.storage == .external }
            .reduce(0) { $0 + $1.allocatedSize }
    }
}

public enum CleanupError: Error, LocalizedError, Sendable {
    case invalidLibrary(URL)

    case libraryInUse
    case usageUnknown
    case recoveryWriteFailed
    case volumeOffline(URL)

    case readOnlyVolume(URL)

    case permissionDenied(URL)

    case unknownStructure(URL)

    case fileChanged(URL)

    case originalsUnavailable(URL)
    case scanIncomplete(URL)

    case trashFailed(URL, String)

    public var errorDescription: String? {
        switch self {
        case .invalidLibrary(let url): String(format: String(localized: "不是有效的 Final Cut Pro 资源库：%@"), String(url.path))

        case .libraryInUse: String(localized: "资源库或缓存正在使用中。")
        case .usageUnknown: String(localized: "无法确认资源库的占用状态。")
        case .recoveryWriteFailed: String(localized: "恢复记录保存失败，已暂停清理。请检查磁盘空间和写入权限。")

        case .volumeOffline: String(localized: "资源库所在磁盘已离线或无法访问。")

        case .readOnlyVolume: String(localized: "资源库所在磁盘为只读，无法移入废纸篓。")

        case .permissionDenied(let url): String(format: String(localized: "没有访问权限：%@"), String(url.path))

        case .unknownStructure(let url): String(format: String(localized: "资源库结构无法确认：%@"), String(url.path))

        case .fileChanged(let url): String(format: String(localized: "扫描后文件已发生变化：%@"), String(url.path))

        case .originalsUnavailable(let url): String(format: String(localized: "原片无法核实，已保留代理及优化媒体：%@"), url.lastPathComponent)
        case .scanIncomplete(let url): String(format: String(localized: "资源库未能完整扫描，无法创建清理计划：%@"), String(url.path))

        case .trashFailed(let url, let message): String(format: String(localized: "无法移入废纸篓：%@（%@）"), String(url.path), String(message))
        }
    }
}
