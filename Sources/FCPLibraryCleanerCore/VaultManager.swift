// [INPUT]: 已通过预检的 CleanupPlan、VaultStorage 校验的同卷批次与 clonefile(2)，以及系统 removefileat(3)。
// [OUTPUT]: 隔离舱批次记录（VaultRecord）、分次原位还原结果与实际清退批次。
// [POS]: Core 安全层——废纸篓之外的 CoW 附加保险；失败绝不阻塞清理。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
#if !canImport(Darwin.C.removefile)
internal import CRemoveFile
#endif
import Foundation
import Synchronization

/// 隔离舱批次记录：一次清理对应一个批次目录。
public struct VaultRecord: Codable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let libraryURL: URL
    public let entries: [VaultEntry]

    /// 对应现存克隆的占用估算，不代表清退后可用空间的增量。
    public var estimatedBytes: Int64 {
        entries.reduce(0) { total, entry in
            let result = total.addingReportingOverflow(entry.fingerprint.allocatedSize)
            return result.overflow ? .max : result.partialValue
        }
    }

    // 卷身份与批次 inode 持久化。实际目录只来自本次创建或枚举，绝不从 JSON 解码。
    private(set) var volumeUUID: String?
    private(set) var batchFileID: ino_t?
    private(set) var batchDirectory: URL?

    private enum CodingKeys: String, CodingKey {
        case id, createdAt, libraryURL, entries, volumeUUID, batchFileID
    }

    mutating func bind(to directory: URL, volumeUUID: String, fileID: ino_t) {
        self.batchDirectory = directory
        self.volumeUUID = volumeUUID
        self.batchFileID = fileID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.createdAt == rhs.createdAt && lhs.libraryURL == rhs.libraryURL && lhs.entries == rhs.entries
    }

    public init(id: UUID, createdAt: Date, libraryURL: URL, entries: [VaultEntry]) {
        self.id = id
        self.createdAt = createdAt
        self.libraryURL = libraryURL
        self.entries = entries
    }
}

public struct VaultEntry: Codable, Sendable, Equatable {
    /// 候选目录的原路径（清理后该路径下内容已移入废纸篓）。
    public let originalURL: URL

    /// 隔离舱内的 clonefile 克隆。
    public let vaultURL: URL

    /// 原路径指纹（信息记录用；跨路径哈希含父路径，不用于克隆核验）。
    public let fingerprint: FileFingerprint

    /// 克隆创建时在舱内路径上取的指纹（信息记录用）。
    public let vaultFingerprint: FileFingerprint?

    /// 相对路径内容签名——还原完整性核验的唯一依据。clonefile 克隆与原树的
    /// 文件名 / 大小 / 修改时间一致而 inode 不同，只有这份与位置无关的签名可跨路径比较。
    /// 旧批次档案缺该字段按 nil 解码（此时还原核验退回 vaultFingerprint）。
    public let relativeFingerprint: RelativeFingerprint?

    public init(
        originalURL: URL, vaultURL: URL, fingerprint: FileFingerprint,
        vaultFingerprint: FileFingerprint?, relativeFingerprint: RelativeFingerprint?
    ) {
        self.originalURL = originalURL
        self.vaultURL = vaultURL
        self.fingerprint = fingerprint
        self.vaultFingerprint = vaultFingerprint
        self.relativeFingerprint = relativeFingerprint
    }
}

/// 隔离舱只读汇总：批次数与估算占用（入舱条目原指纹之和）。
public struct VaultSummary: Sendable, Equatable {
    public let batchCount: Int
    public let estimatedBytes: Int64

    public init(batchCount: Int, estimatedBytes: Int64) {
        self.batchCount = batchCount
        self.estimatedBytes = estimatedBytes
    }
}

public struct VaultRestoreResult: Sendable, Equatable {
    public let restored: [URL]

    /// 原路径已被占用（如用户已重新渲染），克隆保留在舱内等待处理。
    public let conflicts: [URL]

    /// 克隆内容与记录指纹不一致，拒绝原位还原。
    public let integrityFailures: [URL]

    public init(restored: [URL], conflicts: [URL], integrityFailures: [URL]) {
        self.restored = restored
        self.conflicts = conflicts
        self.integrityFailures = integrityFailures
    }
}

/// APFS clonefile 隔离舱（Safety Sandbox Vault）。
///
/// 实测约束（2026-11-16，macOS 27.2）：clonefile 仅支持同卷（跨卷 EXDEV），
/// 50MB 克隆 0.83ms，块级共享零额外占用。因此舱位必须与候选目录同卷：
/// 内置卷库使用 `~/.FCPCleanerVault`，外置卷库使用 `<卷根>/.FCPCleanerVault`。
/// 隔离舱是废纸篓之外的附加保险层——创建失败绝不阻塞清理。
public enum VaultManager {
    // 同步临界区内不 await。还原与三种清退共用锁，旧调用方也走同一路径。
    private static let operation = Mutex(())

    static let vaultDirectoryName = ".FCPCleanerVault"

    /// 库所在卷对应的隔离舱根；无法判定卷时返回 nil（跳过舱保护）。
    public static func vaultRoot(for libraryURL: URL, homeDirectory: String = NSHomeDirectory()) -> URL? {
        guard let values = try? libraryURL.resourceValues(forKeys: [.volumeURLKey]),
            let volumeURL = values.allValues[.volumeURLKey] as? URL
        else { return nil }
        if volumeURL.path == "/" {
            return URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent(vaultDirectoryName, isDirectory: true)
        }
        return volumeURL.appendingPathComponent(vaultDirectoryName, isDirectory: true)
    }

    /// 候选目录是否与舱位同卷（跨卷无法 clonefile，直接跳过）。
    /// 用 st_dev 设备号精准比对——挂载点字符串前缀在软链/非常规挂载下不可靠。
    static func isSameVolume(_ candidateURL: URL, volumeMountPath: String) -> Bool {
        var candidateStat = stat()
        guard lstat(candidateURL.path, &candidateStat) == 0 else { return false }

        var mountStat = stat()
        guard lstat(volumeMountPath, &mountStat) == 0 else { return false }
        return candidateStat.st_dev == mountStat.st_dev
    }

    /// 清理前创建隔离舱批次：对每个同卷候选目录执行 clonefile。
    /// 任何失败都只减少入舱条目，绝不抛错阻塞清理。
    public static func createVaultSnapshot(
        for plan: CleanupPlan,
        vaultRoot: URL?,
        fileManager: FileManager = .default
    ) async -> VaultRecord? {
        guard let vaultRoot else { return nil }
        nonisolated(unsafe) let fm = fileManager
        return await Task.detached(priority: .userInitiated) {
            operation.withLock { _ in
                createVaultSnapshotSync(for: plan, vaultRoot: vaultRoot, fileManager: fm)
            }
        }.value
    }

    private static func createVaultSnapshotSync(
        for plan: CleanupPlan,
        vaultRoot: URL,
        fileManager: FileManager
    ) -> VaultRecord? {
        let batchID = UUID()

        let timestamp = vaultStampFormatter.string(from: Date())

        let libraryToken = plan.libraryURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
        let stampDirectory =
            vaultRoot
            .appendingPathComponent("\(timestamp)_\(libraryToken)", isDirectory: true)
        let batchDirectory =
            stampDirectory
            .appendingPathComponent(batchID.uuidString, isDirectory: true)

        guard let storage = VaultStorage(root: vaultRoot, fileManager: fileManager, create: true),
            VaultDirectory(plan.libraryURL, on: storage.device) != nil,
            let root = VaultDirectory(vaultRoot, on: storage.device), root.create(stampDirectory.lastPathComponent),
            let stamp = VaultDirectory(stampDirectory, on: storage.device), stamp.create(batchID.uuidString, exclusive: true),
            let batch = VaultDirectory(batchDirectory, on: storage.device)
        else { return nil }

        var published = false
        defer {
            if !published && stamp.matches(batchID.uuidString, fileID: batch.fileID) {
                removefileat(stamp.fd, batchID.uuidString, nil, UInt32(REMOVEFILE_RECURSIVE))
                storage.removeEmptyStamp(stampDirectory, fileID: stamp.fileID)
            }
        }
        let entriesDirectory = batchDirectory.appendingPathComponent("entries", isDirectory: true)
        guard batch.create("entries", exclusive: true),
            let clones = VaultDirectory(entriesDirectory, on: storage.device)
        else { return nil }

        // 入舱核验依据的解析：
        // 1) 首选扫描阶段登记的相对签名——零额外遍历；
        // 2) 旧缓存条目没有相对签名时，才对**原树**补一遍遍历取相对签名（执行前复核本就要
        //    遍历原树，这里不再对克隆做第二遍）。
        @Sendable func verificationBasis(for item: CacheItem) -> RelativeFingerprint? {
            item.relativeFingerprint ?? (try? RelativeFingerprint.capture(at: item.url))
        }

        let total = plan.entries.count
        let next = Mutex(0)
        let collected = Mutex<[VaultEntry?]>(Array(repeating: nil, count: total))
        // 有界并发：最多 4 个入舱任务。并发更高不再有收益（clonefile 是内核级元数据操作，
        // 亚毫秒级），反而与正在进行的清理遍历争抢 CPU 与磁盘队列。
        let intakeGate = DispatchSemaphore(value: 4)
        DispatchQueue.concurrentPerform(iterations: max(1, total)) { _ in
            intakeGate.wait()
            defer { intakeGate.signal() }
            while true {
                let index = next.withLock { index -> Int in
                    guard index < total else { return -1 }
                    index += 1
                    return index - 1
                }
                guard index >= 0 else { return }
                let entry = plan.entries[index]
                guard let source = VaultDirectory.path(entry.item.url),
                    VaultDirectory(entry.item.url, on: clones.device) != nil
                else { continue }

                let destination =
                    entriesDirectory
                    .appendingPathComponent("\(index)_\(entry.item.url.lastPathComponent)", isDirectory: true)
                guard clonefileat(AT_FDCWD, source, clones.fd, destination.lastPathComponent, UInt32(CLONE_NOFOLLOW_ANY)) == 0 else {
                    continue
                }
                guard let relative = verificationBasis(for: entry.item) else {
                    // 取不到核验签名说明内容正在变化——放弃该条目并删克隆（fail-closed）。
                    removefileat(clones.fd, destination.lastPathComponent, nil, UInt32(REMOVEFILE_RECURSIVE))
                    continue
                }
                // 舱内指纹仅作信息记录，取不到不阻塞（可由并发路径完成）。
                let vaultFingerprint = try? CleanupPlan.fingerprint(for: destination)
                collected.withLock { slots in
                    slots[index] = VaultEntry(
                        originalURL: entry.item.url,
                        vaultURL: destination,
                        fingerprint: entry.item.fingerprint,
                        vaultFingerprint: vaultFingerprint,
                        relativeFingerprint: relative
                    )
                }
            }
        }
        let entries = collected.withLock { $0.compactMap { $0 } }
        guard !entries.isEmpty else { return nil }

        // 清单日期按秒编码，使读回的记录与创建结果相等。
        var record = VaultRecord(
            id: batchID, createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()),
            libraryURL: plan.libraryURL, entries: entries)
        record.bind(to: batchDirectory, volumeUUID: storage.volumeUUID, fileID: batch.fileID)
        do {
            try batch.save(record)
            published = true
            return record
        } catch {
            return nil
        }
    }

    /// 家目录舱位（内置卷库的隔离舱）。
    public static func homeVaultRoot(homeDirectory: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(vaultDirectoryName, isDirectory: true)
    }

    /// 只接受唯一且仍能验证的批次。
    private static func find(_ id: UUID, in storage: VaultStorage) -> VaultRecord? {
        var count = 0
        let matches = storage.records { if $0 == id { count += 1 } }.filter { $0.id == id }
        return count == 1 ? matches.first : nil
    }

    @discardableResult
    public static func removeBatch(id: UUID, in vaultRoot: URL?, fileManager: FileManager = .default) -> Bool {
        operation.withLock { _ in
            guard let vaultRoot, let storage = VaultStorage(root: vaultRoot, fileManager: fileManager),
                let record = find(id, in: storage)
            else { return false }
            return storage.remove(record)
        }
    }

    public static func loadRecord(id: UUID, in vaultRoot: URL?) -> VaultRecord? {
        operation.withLock { _ in
            guard let vaultRoot, let storage = VaultStorage(root: vaultRoot, fileManager: .default) else { return nil }
            return find(id, in: storage)
        }
    }

    /// 必须使用创建或加载返回的记录。进入临界区后重读磁盘，兼容同一批次已部分还原的旧窗口。
    /// 传入允许集合时只处理其中的原路径。跳过项仍在清单中，不计入冲突或校验失败。
    public static func restoreSnapshot(
        _ record: VaultRecord, fileManager: FileManager = .default, allowedOriginalURLs: Set<URL>? = nil
    ) -> VaultRestoreResult {
        let allowed = allowedOriginalURLs.map { Set($0.compactMap(VaultDirectory.path)) }
        return operation.withLock { _ in
            restoreLocked(record, fileManager: fileManager, allowed: allowed)
        }
    }

    private static func restoreLocked(_ record: VaultRecord, fileManager: FileManager, allowed: Set<String>?) -> VaultRestoreResult {
        func eligible(_ entry: VaultEntry) -> Bool {
            guard let allowed else { return true }
            guard let path = VaultDirectory.path(entry.originalURL) else { return false }
            return allowed.contains(path)
        }

        let empty = VaultRestoreResult(restored: [], conflicts: [], integrityFailures: [])
        let requested = record.entries.filter(eligible)
        guard !requested.isEmpty else { return empty }
        let rejected = VaultRestoreResult(restored: [], conflicts: [], integrityFailures: requested.map(\.originalURL))
        guard let directory = record.batchDirectory else { return rejected }
        let parent = directory.deletingLastPathComponent()
        let root = UUID(uuidString: directory.lastPathComponent) == nil ? parent : parent.deletingLastPathComponent()
        guard let storage = VaultStorage(root: root, fileManager: fileManager),
            let current = find(record.id, in: storage),
            current.libraryURL == record.libraryURL, current.createdAt == record.createdAt,
            current.volumeUUID == record.volumeUUID, current.batchFileID == record.batchFileID,
            let currentDirectory = current.batchDirectory, VaultDirectory.path(currentDirectory) == VaultDirectory.path(directory),
            let batch = VaultDirectory(directory, on: storage.device), batch.fileID == current.batchFileID,
            VaultDirectory(current.libraryURL, on: storage.device) != nil
        else { return rejected }

        let pending = Set(current.entries.map(\.vaultURL))
        guard record.entries.filter({ pending.contains($0.vaultURL) }) == current.entries else { return rejected }
        let selected = current.entries.filter(eligible)
        guard !selected.isEmpty else { return empty }
        guard let clones = VaultDirectory(directory.appendingPathComponent("entries", isDirectory: true), on: storage.device) else {
            return rejected
        }
        var restored: [URL] = []
        var conflicts: [URL] = []
        var integrityFailures: [URL] = []
        var remaining = current.entries
        for entry in selected {
            let original = entry.originalURL
            let name = entry.vaultURL.lastPathComponent
            guard let target = VaultDirectory(original.deletingLastPathComponent(), on: storage.device),
                isRestoreDestination(original, in: current.libraryURL, fileManager: fileManager),
                let clone = VaultDirectory(entry.vaultURL, on: storage.device),
                verified(entry), clones.matches(name, fileID: clone.fileID)
            else {
                integrityFailures.append(original)
                continue
            }

            // 独占改名，从检查到移动之间出现的同名文件（含断链）也不会被覆盖。
            guard renameatx_np(clones.fd, name, target.fd, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                conflicts.append(original)
                continue
            }

            let next = remaining.filter { $0.vaultURL != entry.vaultURL }
            var updated = VaultRecord(id: current.id, createdAt: current.createdAt, libraryURL: current.libraryURL, entries: next)
            updated.bind(to: directory, volumeUUID: storage.volumeUUID, fileID: batch.fileID)
            do {
                try batch.save(updated)
                remaining = next
                restored.append(original)
            } catch {
                // 保留旧清单。只允许把刚刚移动的同一目录退回空舱位。
                if target.matches(original.lastPathComponent, fileID: clone.fileID) {
                    renameatx_np(target.fd, original.lastPathComponent, clones.fd, name, UInt32(RENAME_EXCL))
                }
                integrityFailures.append(original)
                break
            }
        }
        return VaultRestoreResult(restored: restored, conflicts: conflicts, integrityFailures: integrityFailures)
    }

    private static func verified(_ entry: VaultEntry) -> Bool {
        if let expected = entry.relativeFingerprint {
            return (try? RelativeFingerprint.capture(at: entry.vaultURL)) == expected
        }
        guard let expected = entry.vaultFingerprint else { return false }
        return (try? CleanupPlan.fingerprint(for: entry.vaultURL)) == expected
    }

    static func isRestoreDestination(_ original: URL, in library: URL, fileManager: FileManager) -> Bool {
        guard let originalPath = VaultDirectory.path(original), let libraryPath = VaultDirectory.path(library) else { return false }
        // 清理后候选目录不存在。只校验现存父目录及库内 Event 数据库，候选名按规则相对路径逐段比对。
        let root: String
        if originalPath.hasPrefix(libraryPath + "/") {
            root = libraryPath
        } else {
            guard let cache = FCPStructureRules.externalCacheRoot(for: library, fileManager: fileManager),
                let cachePath = VaultDirectory.path(cache), originalPath.hasPrefix(cachePath + "/")
            else { return false }
            root = cachePath
        }
        let components = originalPath.dropFirst(root.count + 1).split(separator: "/").map(String.init)
        if FCPStructureRules.libraryCandidateRules.contains(where: { $0.relativePath == components }) { return true }
        guard let event = components.first, components.count >= 2 else { return false }
        let relative = Array(components.dropFirst())
        // 兼容按 Render Files 的直接子目录入舱的旧记录。
        guard
            FCPStructureRules.allEventCandidateRules.contains(where: { $0.relativePath == relative })
                || (relative.count == 2 && relative.first == "Render Files")
        else { return false }
        let eventURL = library.appendingPathComponent(event, isDirectory: true)
        guard let directory = VaultDirectory(eventURL) else { return false }
        var info = stat()
        return fstatat(directory.fd, FCPStructureRules.eventDatabaseName, &info, AT_SYMLINK_NOFOLLOW) == 0
            && info.st_mode & S_IFMT == S_IFREG
    }

    private struct PurgeResult: Sendable {
        var ids = Set<UUID>()
        var bytes: Int64 = 0
    }

    private static func estimatedBytes(_ records: [VaultRecord]) -> Int64 {
        records.reduce(0) { sum, record in
            let (value, overflow) = sum.addingReportingOverflow(record.estimatedBytes)
            return overflow ? .max : value
        }
    }

    private static func purge(
        in roots: [URL], fileManager: FileManager = .default, matching eligible: (VaultRecord) -> Bool
    ) -> PurgeResult {
        operation.withLock { _ in
            // 在判断是否过期前先遍历全部舱根。同一 ID 指向多处目录时都保留。
            var batches: [UUID: (VaultStorage, VaultRecord)] = [:]
            var seen = Set<UUID>()
            var ambiguous = Set<UUID>()
            for root in Set(roots) {
                guard let storage = VaultStorage(root: root, fileManager: fileManager) else { continue }
                let verified = storage.records { id in
                    if !seen.insert(id).inserted { ambiguous.insert(id) }
                }
                for record in verified { batches[record.id] = (storage, record) }
            }
            var removed: [VaultRecord] = []
            for (storage, record) in batches.values where !ambiguous.contains(record.id) && eligible(record) {
                if storage.remove(record) { removed.append(record) }
            }
            return PurgeResult(ids: Set(removed.map(\.id)), bytes: estimatedBytes(removed))
        }
    }

    private static func purgeExpired(
        in root: URL?, olderThan interval: TimeInterval, now: Date, fileManager: FileManager
    ) -> PurgeResult {
        guard let root, interval > 0 else { return PurgeResult() }
        return purge(in: [root], fileManager: fileManager) { now.timeIntervalSince($0.createdAt) >= interval }
    }

    public static func purgeExpiredConfirmed(in vaultRoots: [URL], olderThan interval: TimeInterval) -> Set<UUID> {
        guard interval > 0 else { return [] }
        let now = Date()
        return purge(in: vaultRoots) { now.timeIntervalSince($0.createdAt) >= interval }.ids
    }

    public static func purgeExpiredConfirmed(in vaultRoot: URL?, olderThan interval: TimeInterval) -> Set<UUID> {
        purgeExpired(in: vaultRoot, olderThan: interval, now: Date(), fileManager: .default).ids
    }

    @discardableResult
    public static func purgeExpiredSnapshots(
        in vaultRoot: URL?, olderThan interval: TimeInterval, now: Date = Date(), fileManager: FileManager = .default
    ) -> Int64 {
        purgeExpired(in: vaultRoot, olderThan: interval, now: now, fileManager: fileManager).bytes
    }

    /// 全部现役舱根（家目录 + 各库所在卷），按 standardizedFileURL 去重。
    /// 含 resourceValues 磁盘探测，调用方必须在后台执行。
    public static func allVaultRoots(for libraryURLs: [URL], homeDirectory: String = NSHomeDirectory()) -> [URL] {
        let roots =
            [homeVaultRoot(homeDirectory: homeDirectory)]
            + libraryURLs.compactMap {
                vaultRoot(for: $0, homeDirectory: homeDirectory)
            }

        var seen = Set<URL>()
        return roots.filter { seen.insert($0.standardizedFileURL).inserted }
    }

    /// 只读汇总多个舱根下的批次数与估算占用；不存在的根目录静默跳过。
    public static func summary(in vaultRoots: [URL]) async -> VaultSummary {
        await Task.detached(priority: .utility) {
            operation.withLock { _ in
                var seen = Set<String>()
                var records: [VaultRecord] = []
                for root in vaultRoots {
                    guard let path = VaultDirectory.path(root), seen.insert(path).inserted,
                        let storage = VaultStorage(root: root, fileManager: .default)
                    else { continue }
                    records += storage.records()
                }
                return VaultSummary(batchCount: records.count, estimatedBytes: estimatedBytes(records))
            }
        }.value
    }

    private static func purgeAll(in vaultRoots: [URL]) async -> PurgeResult {
        await Task.detached(priority: .utility) {
            purge(in: vaultRoots) { _ in true }
        }.value
    }

    public static func purgeAllConfirmed(in vaultRoots: [URL]) async -> Set<UUID> {
        await purgeAll(in: vaultRoots).ids
    }

    @discardableResult
    public static func purgeAllSnapshots(in vaultRoots: [URL]) async -> Int64 {
        await purgeAll(in: vaultRoots).bytes
    }

    static func volumeMountPath(of url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.volumeURLKey]),
            let volumeURL = values.allValues[.volumeURLKey] as? URL
        else { return nil }
        return volumeURL.path
    }

    static let vaultStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}
