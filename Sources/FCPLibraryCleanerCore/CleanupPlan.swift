// [INPUT]: 扫描确认项、目录元数据与 Core 数据库快照。
// [OUTPUT]: 清理计划、目录指纹、移动结果与待重试条目。
// [POS]: Core 清理与历史核验共用的计划和指纹模型。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation

public struct FileFingerprint: Codable, Hashable, Sendable {
    public let allocatedSize: Int64
    public let logicalSize: Int64
    public let entryCount: Int
    public let contentsSignature: UInt64

    public init(allocatedSize: Int64, logicalSize: Int64, entryCount: Int, contentsSignature: UInt64) {
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.entryCount = entryCount
        self.contentsSignature = contentsSignature
    }
}

struct FingerprintMeasurement: Sendable {
    let fingerprint: FileFingerprint
    let reclaimable: ReclaimableSpaceEstimate?

    /// 与位置 / inode 无关的内容签名；只有批量遍历路径能产出（回退路径为 nil）。
    var relative: RelativeFingerprint? = nil
}

/// 指纹累加器：与遍历方式解耦。扫描阶段与清理前的单遍复核采集器共用同一套哈希规则，
/// 保证两条路径对同一棵树算出完全相同的 FileFingerprint。各项均为可交换求和，与遍历顺序无关。
struct FingerprintAccumulator {
    private(set) var allocatedSize: Int64 = 0
    private(set) var logicalSize: Int64 = 0
    private(set) var entryCount = 0
    private(set) var contentsSignature: UInt64 = 0
    private var parentHashes: [String: FNVHasher] = [:]

    mutating func add(_ entry: BulkDirectoryWalker.Entry, parentPathOverride: String? = nil) {
        let parentPath = parentPathOverride ?? entry.parentPath
        guard entry.type != UInt32(VDIR.rawValue), entry.type != UInt32(VLNK.rawValue) else { return }
        allocatedSize += entry.allocatedSize
        logicalSize += entry.logicalSize
        entryCount += 1
        var hasher: FNVHasher
        if let parent = parentHashes[parentPath] {
            hasher = parent
        } else {
            var parent = FNVHasher()
            parent.combine(parentPath.utf8)
            if parentPath != "/" { parent.combine(UInt8(ascii: "/")) }
            parentHashes[parentPath] = parent
            hasher = parent
        }
        hasher.combine(entry.name.utf8)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.allocatedSize)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.logicalSize)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.modificationTime)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.fileID)
        contentsSignature &+= hasher.hash
    }

    var fingerprint: FileFingerprint {
        FileFingerprint(
            allocatedSize: allocatedSize, logicalSize: logicalSize,
            entryCount: entryCount, contentsSignature: contentsSignature)
    }
}

public struct CleanupPlanEntry: Codable, Hashable, Sendable, Identifiable {
    public let item: CacheItem
    public let fingerprint: FileFingerprint

    public var id: URL { item.url }
}

public struct CleanupPlan: Codable, Sendable {
    public let libraryURL: URL
    public let coreDataSnapshots: [CoreDataSnapshot]
    public let entries: [CleanupPlanEntry]
    // 老日志没有该字段。恢复老计划仍须经过事务日志的原卷核对。
    public private(set) var volumeIDs: [String: String]?

    public func bindingVolumes(_ identities: [String: String]) -> CleanupPlan {
        var result = self
        result.volumeIDs = identities
        return result
    }

    public var spaceToFree: Int64 {
        entries.reduce(0) { $0 + $1.item.allocatedSize }
    }

    public init(scanResult: LibraryScanResult, categories: Set<CacheCategory>) throws {
        libraryURL = scanResult.libraryURL
        coreDataSnapshots = scanResult.coreDataSnapshots
        guard !coreDataSnapshots.isEmpty else { throw CleanupError.scanIncomplete(scanResult.libraryURL) }
        entries = scanResult.cacheItems
            .filter { $0.confidence == .confirmed && categories.contains($0.category) }
            .map { item in
                CleanupPlanEntry(item: item, fingerprint: item.fingerprint)
            }
    }

    public func retryingItemsNotCompleted(in result: CleanupResult) -> CleanupPlan? {
        let completedURLs = Set(result.movedToTrash)

        let remainingEntries = entries.filter { !completedURLs.contains($0.item.url) }
        guard !remainingEntries.isEmpty else { return nil }
        return CleanupPlan(
            libraryURL: libraryURL,
            coreDataSnapshots: coreDataSnapshots,
            volumeIDs: volumeIDs,
            entries: remainingEntries
        )
    }

    /// 按用户在确认弹窗中的勾选裁剪计划：只保留所选条目，库与数据库快照原样保留。
    /// 裁剪只缩小清理范围——裁剪后的计划每一条仍要经过完整预检与指纹复核，
    /// 不产生任何"绕过验证"的捷径（与 retryingItemsNotCompleted 同一安全模型）。
    public func filtering(keeping itemURLs: Set<URL>) -> CleanupPlan {
        let kept = entries.filter { itemURLs.contains($0.item.url) }
        return CleanupPlan(
            libraryURL: libraryURL,
            coreDataSnapshots: coreDataSnapshots,
            volumeIDs: volumeIDs,
            entries: kept
        )
    }

    /// 中断恢复（P4-7）：从事务日志重建"待清计划"。
    /// 仅保留仍未移入废纸篓（`isCompleted` 依据清理历史判定）且仍存在于原路径（`exists`）的条目；
    /// 全部无需重做时返回 nil。重建出的计划仍要走完整预检与指纹复核，绝不跳过任何安全验证。
    public func planForPendingEntries(
        exists: @Sendable (URL) -> Bool,
        isCompleted: @Sendable (URL) -> Bool
    ) -> CleanupPlan? {
        let pending = entries.filter { !isCompleted($0.item.url) && exists($0.item.url) }
        guard !pending.isEmpty else { return nil }
        return CleanupPlan(
            libraryURL: libraryURL,
            coreDataSnapshots: coreDataSnapshots,
            volumeIDs: volumeIDs,
            entries: pending
        )
    }

    private init(
        libraryURL: URL,
        coreDataSnapshots: [CoreDataSnapshot],
        volumeIDs: [String: String]?,
        entries: [CleanupPlanEntry]
    ) {
        self.libraryURL = libraryURL
        self.coreDataSnapshots = coreDataSnapshots
        self.volumeIDs = volumeIDs
        self.entries = entries
    }

    private static let fingerprintKeys: Set<URLResourceKey> = [
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .fileSizeKey,
        .fileAllocatedSizeKey,
        .contentModificationDateKey,
        // 持久文件身份。documentIdentifier 在 macOS 26+ 已全上下文返回 nil（实测），
        // fileIdentifier（即 st_ino）在直取与枚举器预取两种上下文都真实可用。
        .fileIdentifierKey,
    ]

    public static func fingerprint(for url: URL) throws -> FileFingerprint {
        do {
            return try bulkFingerprint(for: url)
        } catch BulkDirectoryWalker.Failure.unsupported {
            return try foundationFingerprint(for: url)
        } catch is BulkDirectoryWalker.Failure {
            throw CleanupError.permissionDenied(url)
        }
    }

    static func bulkFingerprint(for url: URL) throws -> FileFingerprint {
        try bulkMeasurement(for: url, includeEstimate: false).fingerprint
    }

    static func scanMeasurement(for url: URL) throws -> FingerprintMeasurement {
        // statfs 失败（目录恰在枚举后被删除等）只降级空间估算，绝不让单目录
        // 以“卷离线”中止整库扫描；指纹阶段对消失目录另有逐项容错。
        let includeEstimate = (try? ReclaimableSpaceEstimate.isAPFS(url)) == true
        return try scanMeasurement(for: url, includeEstimate: includeEstimate)
    }

    static func scanMeasurement(for url: URL, includeEstimate: Bool) throws -> FingerprintMeasurement {
        do {
            return try bulkMeasurement(for: url, includeEstimate: includeEstimate)
        } catch BulkDirectoryWalker.Failure.unsupported {
            // 扩展属性（私有大小估算）不受支持时退回不带估算的批量遍历；批量接口本身
            // 不受支持时退回 Foundation 枚举（没有相对签名）。
            do {
                return try bulkMeasurement(for: url, includeEstimate: false)
            } catch BulkDirectoryWalker.Failure.unsupported {
                return FingerprintMeasurement(fingerprint: try foundationFingerprint(for: url), reclaimable: nil)
            } catch is BulkDirectoryWalker.Failure {
                throw CleanupError.permissionDenied(url)
            }
        } catch is BulkDirectoryWalker.Failure {
            throw CleanupError.permissionDenied(url)
        }
    }

    /// 清理执行前的单遍复核：一次遍历同时产出内容指纹、相对签名与废纸篓身份快照
    /// （原先是指纹遍历 + 快照遍历两遍，中间还有时间窗）。
    static func verificationBundle(for url: URL) throws -> BulkDirectoryWalker.VerificationBundle {
        do {
            return try BulkDirectoryWalker.captureVerificationBundle(at: url)
        } catch BulkDirectoryWalker.Failure.unsupported {
            // 文件系统不支持批量接口：退回各自的原有路径（两遍遍历只在这类文件系统上发生）。
            return try BulkDirectoryWalker.VerificationBundle(
                fingerprint: fingerprint(for: url), relative: nil, snapshot: try? TrashItemSnapshot.capture(at: url))
        } catch is BulkDirectoryWalker.Failure {
            throw CleanupError.permissionDenied(url)
        }
    }

    private static func bulkMeasurement(for url: URL, includeEstimate: Bool) throws -> FingerprintMeasurement {
        var fingerprint = FingerprintAccumulator()
        var estimate = ReclaimableSpaceEstimate.Accumulator()
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard url.path.withCString({ realpath($0, &buffer) }) != nil,
            let canonical = String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else { throw BulkDirectoryWalker.Failure.unsupported }
        var relative = RelativeFingerprintAccumulator(canonicalRoot: canonical)
        // stayOnRootDevice：候选目录里混入子挂载点 / 云盘挂载点时拒绝给出指纹，
        // 而不是把另一块盘上的内容算进来（与 TrashItemSnapshot 的边界一致）。
        try BulkDirectoryWalker.walk(url, includePrivateSize: includeEstimate, stayOnRootDevice: true) { entry in
            if includeEstimate { estimate.add(entry) }
            fingerprint.add(entry)
            try relative.add(entry, canonicalRoot: canonical)
        }
        return FingerprintMeasurement(
            fingerprint: fingerprint.fingerprint,
            reclaimable: includeEstimate ? estimate.result : nil,
            relative: relative.fingerprint
        )
    }

    static func foundationFingerprint(for url: URL) throws -> FileFingerprint {
        let fileManager = FileManager.default
        var enumerationError: Error?
        guard
            let enumerator = fileManager.enumerator(
                at: url,
                includingPropertiesForKeys: Array(fingerprintKeys),
                options: [],
                errorHandler: { _, error in
                    enumerationError = error
                    return false
                }
            )
        else {
            throw CleanupError.permissionDenied(url)
        }

        // 回退路径同样不跨设备：目录位于另一个卷上时拒绝给出指纹。
        var rootStat = stat()
        guard lstat(url.path, &rootStat) == 0 else { throw CleanupError.permissionDenied(url) }

        var allocatedSize: Int64 = 0
        var logicalSize: Int64 = 0
        var entryCount = 0
        var contentsSignature: UInt64 = 0
        for case let child as URL in enumerator {
            let values = try child.resourceValues(forKeys: fingerprintKeys)
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values.isDirectory != true else {
                var info = stat()
                guard lstat(child.path, &info) == 0, info.st_dev == rootStat.st_dev else {
                    throw CleanupError.permissionDenied(url)
                }
                continue
            }

            let logical = Int64(values.fileSize ?? 0)

            let allocated = Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)

            let modified = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            let fileID = values.fileIdentifier ?? 0
            allocatedSize += allocated
            logicalSize += logical
            entryCount += 1
            var hasher = FNVHasher()
            hasher.combine(child.path.utf8)
            hasher.combine(UInt8(ascii: "|"))
            hasher.combine(allocated)
            hasher.combine(UInt8(ascii: "|"))
            hasher.combine(logical)
            hasher.combine(UInt8(ascii: "|"))
            hasher.combine(modified)
            hasher.combine(UInt8(ascii: "|"))
            hasher.combine(UInt64(bitPattern: Int64(fileID)))
            contentsSignature &+= hasher.hash
        }
        if enumerationError != nil {
            throw CleanupError.permissionDenied(url)
        }

        return FileFingerprint(
            allocatedSize: allocatedSize,
            logicalSize: logicalSize,
            entryCount: entryCount,
            contentsSignature: contentsSignature
        )
    }
}

/// FNV-1a 64：指纹类累加器共用的哈希原语。
struct FNVHasher {
    private(set) var hash: UInt64 = 1_469_598_103_934_665_603

    @inline(__always)

    mutating func combine(_ byte: UInt8) {
        hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
    }

    @inline(__always)

    mutating func combine<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        for byte in bytes {
            combine(byte)
        }
    }

    @inline(__always)

    mutating func combine(_ value: Int64) {
        combine(UInt64(bitPattern: value))
    }

    @inline(__always)

    mutating func combine(_ value: UInt32) {
        combine(UInt64(value))
    }

    @inline(__always)

    mutating func combine(_ value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { bytes in
            for byte in bytes {
                combine(byte)
            }
        }
    }

    @inline(__always)

    mutating func combine(_ value: Double) {
        combine(value.bitPattern)
    }
}

public struct TrashedItem: Sendable {
    public let originalURL: URL
    public let trashURL: URL
    public let snapshot: TrashItemSnapshot?

    public init(originalURL: URL, trashURL: URL, snapshot: TrashItemSnapshot? = nil) {
        self.originalURL = originalURL
        self.trashURL = trashURL
        self.snapshot = snapshot
    }
}

public struct CleanupResult: Sendable {
    public let movedToTrash: [URL]
    public let trashedItems: [TrashedItem]
    public let freedAllocatedSize: Int64
    public let errors: [CleanupError]

    /// 清理前创建的 APFS 本地快照时间（仅内置卷、设置开启时存在）。
    public var snapshotDate: Date?

    /// 引擎执行耗时（不含预检与快照）；由协调器在计时后回填。
    public var elapsedSeconds: Double?

    /// 清理前创建的隔离舱批次（APFS clonefile 原位还原用）。
    public var vaultID: UUID?

    /// 用户取消：引擎在条目边界停止，返回已完成部分的结果（非错误）。
    public var wasCancelled = false

    public init(
        movedToTrash: [URL],
        trashedItems: [TrashedItem] = [],
        freedAllocatedSize: Int64,
        errors: [CleanupError],
        snapshotDate: Date? = nil,
        elapsedSeconds: Double? = nil,
        vaultID: UUID? = nil
    ) {
        self.movedToTrash = movedToTrash
        self.trashedItems = trashedItems
        self.freedAllocatedSize = freedAllocatedSize
        self.errors = errors
        self.snapshotDate = snapshotDate
        self.elapsedSeconds = elapsedSeconds
        self.vaultID = vaultID
    }
}
