// [INPUT]: 已通过预检的 CleanupPlan、库所在卷信息与 clonefile(2)。
// [OUTPUT]: 隔离舱批次记录（VaultRecord）、原位还原结果与过期清退。
// [POS]: Core 安全层——废纸篓之外的 CoW 附加保险；失败绝不阻塞清理。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation

/// 隔离舱批次记录：一次清理对应一个批次目录。
public struct VaultRecord: Codable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let libraryURL: URL
    public let entries: [VaultEntry]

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

    /// 克隆创建时在舱内路径上取的指纹——还原完整性核验的唯一依据
    /// （contentsSignature 含父路径，跨路径比较必然不等）。
    public let vaultFingerprint: FileFingerprint

    public init(originalURL: URL, vaultURL: URL, fingerprint: FileFingerprint, vaultFingerprint: FileFingerprint) {
        self.originalURL = originalURL
        self.vaultURL = vaultURL
        self.fingerprint = fingerprint
        self.vaultFingerprint = vaultFingerprint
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
            createVaultSnapshotSync(for: plan, vaultRoot: vaultRoot, fileManager: fm)
        }.value
    }

    private static func createVaultSnapshotSync(
        for plan: CleanupPlan,
        vaultRoot: URL,
        fileManager: FileManager
    ) -> VaultRecord? {
        let batchID = UUID()

        let stamp = vaultStampFormatter.string(from: Date())

        let libraryToken = plan.libraryURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
        let stampDirectory =
            vaultRoot
            .appendingPathComponent("\(stamp)_\(libraryToken)", isDirectory: true)
        let batchDirectory =
            stampDirectory
            .appendingPathComponent(batchID.uuidString, isDirectory: true)

        guard let volumeMount = volumeMountPath(of: plan.libraryURL) else { return nil }

        var entries: [VaultEntry] = []
        let entriesDirectory = batchDirectory.appendingPathComponent("entries", isDirectory: true)
        try? fileManager.createDirectory(at: entriesDirectory, withIntermediateDirectories: true)
        for (index, entry) in plan.entries.enumerated() {
            guard isSameVolume(entry.item.url, volumeMountPath: volumeMount) else { continue }

            let destination =
                entriesDirectory
                .appendingPathComponent("\(index)_\(entry.item.url.lastPathComponent)", isDirectory: true)
            guard clonefile(entry.item.url.path, destination.path, 0) == 0 else { continue }
            // 指纹是全子树遍历（可能数万次 stat），绝不放调用线程（P0-1 缺陷 2）。
            // 取不到克隆指纹说明内容正在变化——放弃该条目并删克隆（P0-1 缺陷 4）。
            guard let vaultFingerprint = try? CleanupPlan.fingerprint(for: destination) else {
                try? fileManager.removeItem(at: destination)
                continue
            }
            entries.append(
                VaultEntry(
                    originalURL: entry.item.url,
                    vaultURL: destination,
                    fingerprint: entry.item.fingerprint,
                    vaultFingerprint: vaultFingerprint
                ))
        }
        guard !entries.isEmpty else {
            // 无一条入舱：清掉已创建的空批次；外层目录仅在为空时清理，避免误删同秒兄弟批次。
            try? fileManager.removeItem(at: batchDirectory)
            removeDirectoryIfEmpty(stampDirectory, fileManager: fileManager)
            return nil
        }

        // createdAt 取整到秒：manifest 以 iso8601 编码往返，保证 Equatable 等值。
        let record = VaultRecord(
            id: batchID, createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()), libraryURL: plan.libraryURL,
            entries: entries)
        do {
            let manifest = JSONEncoder()
            manifest.outputFormatting = [.prettyPrinted, .sortedKeys]
            manifest.dateEncodingStrategy = .iso8601
            try manifest.encode(record).write(to: batchDirectory.appendingPathComponent("manifest.json"))
        } catch {
            try? fileManager.removeItem(at: batchDirectory)
            removeDirectoryIfEmpty(stampDirectory, fileManager: fileManager)
            return nil
        }
        return record
    }

    private static func removeDirectoryIfEmpty(_ directory: URL, fileManager: FileManager) {
        let inner = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        if inner.isEmpty {
            try? fileManager.removeItem(at: directory)
        }
    }

    /// 家目录舱位（内置卷库的隔离舱）。
    public static func homeVaultRoot(homeDirectory: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(vaultDirectoryName, isDirectory: true)
    }

    /// 舱根下的全部批次记录（结构：舱根/{时间戳}_{库}/manifest.json 或 …/{uuid}/manifest.json）。
    private static func allRecords(in vaultRoot: URL, fileManager: FileManager = .default) -> [VaultRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var records: [VaultRecord] = []
        let stampDirs =
            (try? fileManager.contentsOfDirectory(
                at: vaultRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for stampDir in stampDirs where (try? stampDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            let manifest = stampDir.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: manifest),
                let record = try? decoder.decode(VaultRecord.self, from: data)
            {
                records.append(record)
                continue
            }

            let uuidDirs =
                (try? fileManager.contentsOfDirectory(
                    at: stampDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for uuidDir in uuidDirs where (try? uuidDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if let data = try? Data(contentsOf: uuidDir.appendingPathComponent("manifest.json")),
                    let record = try? decoder.decode(VaultRecord.self, from: data)
                {
                    records.append(record)
                }
            }
        }
        return records
    }

    /// 删除指定批次目录（原位还原全部成功或永久删除后调用）；不存在则无害。
    public static func removeBatch(id: UUID, in vaultRoot: URL?, fileManager: FileManager = .default) {
        guard let vaultRoot else { return }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let stampDirs =
            (try? fileManager.contentsOfDirectory(
                at: vaultRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for stampDir in stampDirs where (try? stampDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            if let data = try? Data(contentsOf: stampDir.appendingPathComponent("manifest.json")),
                let record = try? decoder.decode(VaultRecord.self, from: data)
            {
                if record.id == id {
                    try? fileManager.removeItem(at: stampDir)
                    return
                }
                continue
            }

            let uuidDirs =
                (try? fileManager.contentsOfDirectory(
                    at: stampDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for uuidDir in uuidDirs where (try? uuidDir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if let data = try? Data(contentsOf: uuidDir.appendingPathComponent("manifest.json")),
                    let record = try? decoder.decode(VaultRecord.self, from: data), record.id == id
                {
                    try? fileManager.removeItem(at: uuidDir)
                    removeDirectoryIfEmpty(stampDir, fileManager: fileManager)
                    return
                }
            }
        }
    }

    /// 按 ID 在舱根下查找批次记录。
    public static func loadRecord(id: UUID, in vaultRoot: URL?) -> VaultRecord? {
        guard let vaultRoot else { return nil }
        return allRecords(in: vaultRoot).first { $0.id == id }
    }

    /// 一键原位还原：克隆经指纹核验后按原路径逐个移回（同卷 rename，瞬时）。
    public static func restoreSnapshot(_ record: VaultRecord, fileManager: FileManager = .default) -> VaultRestoreResult {
        var restored: [URL] = []
        var conflicts: [URL] = []
        var integrityFailures: [URL] = []
        for entry in record.entries {
            // 还原前核验：克隆在舱内路径上的指纹必须与入舱记录一致（防改动）。
            let current = try? CleanupPlan.fingerprint(for: entry.vaultURL)
            guard current == entry.vaultFingerprint else {
                integrityFailures.append(entry.originalURL)
                continue
            }
            if fileManager.fileExists(atPath: entry.originalURL.path) {
                conflicts.append(entry.originalURL)
                continue
            }
            do {
                try fileManager.moveItem(at: entry.vaultURL, to: entry.originalURL)
                restored.append(entry.originalURL)
            } catch {
                conflicts.append(entry.originalURL)
            }
        }
        return VaultRestoreResult(restored: restored, conflicts: conflicts, integrityFailures: integrityFailures)
    }

    /// 清退超过保留期的批次目录，返回释放的估算字节数。
    @discardableResult
    public static func purgeExpiredSnapshots(
        in vaultRoot: URL?,
        olderThan interval: TimeInterval,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> Int64 {
        guard let vaultRoot, interval > 0 else { return 0 }

        var freed: Int64 = 0
        for record in allRecords(in: vaultRoot, fileManager: fileManager) {
            guard now.timeIntervalSince(record.createdAt) >= interval else { continue }
            freed += record.entries.reduce(0) { $0 + $1.fingerprint.allocatedSize }
            // 批次目录 = manifest 的父目录（单层或双层结构均成立）。
            let batchDirectory = record.entries.first?.vaultURL.deletingLastPathComponent().deletingLastPathComponent()
            if let batchDirectory {
                try? fileManager.removeItem(at: batchDirectory)
            }
        }
        // 清理清退后残留的空外层 {stamp}_{library} 目录。
        let remaining =
            (try? fileManager.contentsOfDirectory(
                at: vaultRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for dir in remaining where (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            removeDirectoryIfEmpty(dir, fileManager: fileManager)
        }
        return freed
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
        let roots = Array(Set(vaultRoots.map(\.standardizedFileURL)))
        return await Task.detached(priority: .utility) {
            var batchCount = 0
            var estimatedBytes: Int64 = 0
            for root in roots {
                for record in allRecords(in: root) {
                    batchCount += 1
                    estimatedBytes += record.entries.reduce(0) { $0 + $1.fingerprint.allocatedSize }
                }
            }
            return VaultSummary(batchCount: batchCount, estimatedBytes: estimatedBytes)
        }.value
    }

    /// 一键清退全部舱根下的所有批次，返回释放的估算字节数；
    /// 清退后清理空的外层 {stamp}_{library} 目录。
    @discardableResult
    public static func purgeAllSnapshots(in vaultRoots: [URL]) async -> Int64 {
        let roots = Array(Set(vaultRoots.map(\.standardizedFileURL)))
        return await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            var freed: Int64 = 0
            for root in roots {
                for record in allRecords(in: root, fileManager: fileManager) {
                    freed += record.entries.reduce(0) { $0 + $1.fingerprint.allocatedSize }
                    removeBatch(id: record.id, in: root, fileManager: fileManager)
                }

                let remaining =
                    (try? fileManager.contentsOfDirectory(
                        at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
                for dir in remaining where (try? dir.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    removeDirectoryIfEmpty(dir, fileManager: fileManager)
                }
            }
            return freed
        }.value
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
