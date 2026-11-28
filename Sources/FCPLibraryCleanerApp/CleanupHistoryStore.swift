import AppKit

import Foundation

import Observation

import UniformTypeIdentifiers

import FCPLibraryCleanerCore

struct CleanupHistoryFile: Codable, Hashable, Sendable {

    let originalURL: URL

    let trashURL: URL

    let snapshot: TrashItemSnapshot?

    init(originalURL: URL, trashURL: URL, snapshot: TrashItemSnapshot? = nil) {

        self.originalURL = originalURL

        self.trashURL = trashURL

        self.snapshot = snapshot

    }

}

private struct RestoreOutcome: Sendable {

    let restored: Set<CleanupHistoryFile>

    let failures: Int

    let libraryInUse: Bool

}

enum HistoryExportFormat: String, CaseIterable, Identifiable {

    case csv, json

    var id: String { rawValue }

    var fileExtension: String { rawValue }

}

struct CleanupHistoryEntry: Codable, Identifiable, Sendable {

    let id: UUID

    let date: Date

    let libraryName: String

    let libraryURL: URL

    let freedSize: Int64

    let itemCount: Int

    let categories: [CacheCategory]

    let errorMessages: [String]

    var trashedItems: [CleanupHistoryFile]

    var availableSpaceChange: Int64? = nil

    /// 清理前创建的 APFS 本地快照时间（仅内置卷、设置开启时存在）。

    var snapshotDate: Date? = nil

    /// 引擎执行耗时；旧档案缺字段按 nil 解码，向后兼容。

    var elapsedSeconds: Double? = nil

    /// 清理时资源库所在卷的名称；用于历史洞察按卷统计。

    var volumeName: String? = nil

    /// 清理前创建的隔离舱批次（可原位还原）；过期清退后历史仍在、按钮自动消失。

    var vaultID: UUID? = nil

}

@Observable @MainActor

final class CleanupHistoryStore {

    private(set) var entries: [CleanupHistoryEntry] = []

    private(set) var isPurging = false

    private(set) var isRestoring = false

    var isBusy: Bool { isPurging || isRestoring }

    @ObservationIgnored private let storageURL: URL

    /// 历史文件可达数百 KB（200 条 × 每条完整废纸篓路径清单）；

    /// 快照按调用顺序入队，串行写保证末次落盘即最新状态。

    private static let persistQueue = DispatchQueue(label: "com.fcpcleaner.cleanup-history", qos: .utility)

    /// 默认走真实 Application Support 档案；测试注入临时路径隔离，
    /// 注入时跳过全局废纸篓日志恢复（不触碰真实用户数据）。
    init(storageURL: URL? = nil) {

        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)

        self.storageURL = storageURL ?? directory.appendingPathComponent("CleanupHistory.json")

        // 主线程同步加载是经过权衡的取舍：历史必须先于任何 append/recovery

        // 就位，异步加载会让「加载完成前的写入」覆盖整份文件（丢数据）；

        // 200 条上限的历史解码在毫秒级（实测），拆分异步不值得引入时序风险。

        if let data = try? Data(contentsOf: self.storageURL),

           let decoded = try? JSONDecoder().decode([CleanupHistoryEntry].self, from: data) {

            entries = decoded.sorted { $0.date > $1.date }

        }

        if storageURL == nil { recoverPendingPurge() }

    }

    func recoverPendingPurge() {

        guard !isBusy else { return }

        guard let lock = TrashPurgeLock.acquire(for: TrashPurgeJournal.defaultURL) else { return }

        defer { withExtendedLifetime(lock) { } }

        if let pending = TrashPurgeJournal.recover(at: TrashPurgeJournal.defaultURL),

           let index = entries.firstIndex(where: { $0.trashedItems.contains(pending.item) }) {

            entries[index].trashedItems = entries[index].trashedItems.map { item in

                item == pending.item ? CleanupHistoryFile(originalURL: item.originalURL, trashURL: pending.stagedURL) : item

            }

            if persistImmediately() { TrashPurgeJournal.clear(at: TrashPurgeJournal.defaultURL) }

        }

    }

    @discardableResult
    func append(

        libraryName: String,

        libraryURL: URL,

        plan: CleanupPlan,

        result: CleanupResult,

        volumeName: String? = nil

    ) -> UUID {

        let entry = CleanupHistoryEntry(

            id: UUID(),

            date: Date(),

            libraryName: libraryName,

            libraryURL: libraryURL,

            freedSize: result.freedAllocatedSize,

            itemCount: result.movedToTrash.count,

            categories: Array(Set(plan.entries.map(\.item.category))).sorted { $0.rawValue < $1.rawValue },

            errorMessages: result.errors.map(\.localizedDescription),

            trashedItems: result.trashedItems.map {

                CleanupHistoryFile(originalURL: $0.originalURL, trashURL: $0.trashURL, snapshot: $0.snapshot)

            },

            snapshotDate: result.snapshotDate,

            elapsedSeconds: result.elapsedSeconds,

            volumeName: volumeName,

            vaultID: result.vaultID

        )

        entries.insert(entry, at: 0)

        if entries.count > 200 { entries.removeLast(entries.count - 200) }

        persist()

        return entry.id

    }

    /// 「立即释放全部隔离舱」收尾：解除所有历史条目的隔离舱关联并立即落盘。
    /// 红线：vaultID 置 nil 后必须 persist()，否则重启后旧批次关联复活。
    func clearAllVaultAssociations() {
        var changed = false
        for index in entries.indices where entries[index].vaultID != nil {
            entries[index].vaultID = nil
            changed = true
        }
        if changed { persist() }
    }

    func appendFailure(libraryName: String, libraryURL: URL, plan: CleanupPlan, error: Error) {

        let entry = CleanupHistoryEntry(

            id: UUID(),

            date: Date(),

            libraryName: libraryName,

            libraryURL: libraryURL,

            freedSize: 0,

            itemCount: 0,

            categories: Array(Set(plan.entries.map(\.item.category))).sorted { $0.rawValue < $1.rawValue },

            errorMessages: [error.localizedDescription],

            trashedItems: []

        )

        entries.insert(entry, at: 0)

        persist()

    }

    /// 一键原位还原：隔离舱克隆经指纹核验后按原路径移回。

    func restoreFromVault(_ entry: CleanupHistoryEntry) async -> String {

        guard let vaultID = entry.vaultID else { return String(localized: "该记录没有隔离舱批次") }

        guard !isBusy else { return String(localized: "正在处理其他项目") }

        isRestoring = true

        defer { isRestoring = false }

        let libraryURL = entry.libraryURL

        // 还原会写入资源库目录——lsof 探测（可达 10 秒超时）与搬移一律在后台执行。
        let (libraryInUse, outcome) = await Task.detached(priority: .userInitiated) { () -> (Bool, VaultRestoreResult) in

            guard !LibraryUseDetector().libraryIsInUse(libraryURL) else {

                return (true, VaultRestoreResult(restored: [], conflicts: [], integrityFailures: []))

            }

            guard let record = VaultManager.loadRecord(id: vaultID, in: VaultManager.vaultRoot(for: libraryURL)) else {

                return (false, VaultRestoreResult(restored: [], conflicts: [], integrityFailures: []))

            }

            return (false, VaultManager.restoreSnapshot(record))

        }.value

        guard !libraryInUse else {

            return String(localized: "Final Cut Pro 正在使用此资源库，无法原位还原")

        }

        if outcome.restored.isEmpty {

            if !outcome.conflicts.isEmpty || !outcome.integrityFailures.isEmpty {

                return String(localized: "原位还原未完成：原路径已被占用或内容校验未通过")

            }

            return String(localized: "隔离舱批次已过期清退，无法原位还原")

        }

        // 仅在无冲突且无校验失败时清理空批次并解除关联；部分失败时保留剩余克隆以便排查。
        let incompleteCount = outcome.conflicts.count + outcome.integrityFailures.count

        if incompleteCount == 0 {

            await Task.detached(priority: .utility) {

                VaultManager.removeBatch(id: vaultID, in: VaultManager.vaultRoot(for: libraryURL))

            }.value

            if let index = entries.firstIndex(where: { $0.id == entry.id }) {

                entries[index].vaultID = nil

                persist()

            }

            return String(format: String(localized: "已原位还原 %@"), FormatHelpers.bytes(entry.freedSize))

        }

        return String(format: String(localized: "已原位还原 %@ 项，%@ 项未完成"), String(outcome.restored.count), String(incompleteCount))

    }

    /// 启动与清理后清退过期隔离舱批次（按各卷舱位 + 家目录舱位）。
    /// 舱位解析（resourceValues）与目录遍历一律后台执行（G3）。
    func purgeExpiredVaults(keeping libraryURLs: [URL], retentionDays: Int) {
        guard retentionDays > 0 else { return }
        let interval = TimeInterval(retentionDays) * 86_400
        Task.detached(priority: .utility) {
            let roots = [VaultManager.homeVaultRoot()] + libraryURLs.compactMap {
                VaultManager.vaultRoot(for: $0)
            }
            for root in Set(roots) {
                VaultManager.purgeExpiredSnapshots(in: root, olderThan: interval)
            }
        }
    }

    func showInTrash(_ entry: CleanupHistoryEntry) {

        let existing = entry.trashedItems.map(\.trashURL).filter { FileManager.default.fileExists(atPath: $0.path) }

        if !existing.isEmpty {

            NSWorkspace.shared.activateFileViewerSelecting(existing)

        } else if let trash = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {

            NSWorkspace.shared.open(trash)

        }

    }

    /// Called only after explicit confirmation in the history view.

    func purge(_ entryID: UUID) async -> String {

        guard !isBusy else { return String(localized: "正在处理其他项目") }

        guard let entry = entries.first(where: { $0.id == entryID }) else { return String(localized: "清理记录已不存在") }

        guard let lock = TrashPurgeLock.acquire(for: TrashPurgeJournal.defaultURL) else { return String(localized: "其他窗口正在处理清理记录") }

        defer { withExtendedLifetime(lock) { } }

        isPurging = true

        defer { isPurging = false }

        let items = entry.trashedItems

        let outcome = await Task.detached(priority: .userInitiated) {

            TrashPurgeService.purge(items)

        }.value

        if let index = entries.firstIndex(where: { $0.id == entryID }) {

            entries[index].trashedItems.removeAll { outcome.removed.contains($0) }

            entries[index].trashedItems = entries[index].trashedItems.map { item in

                guard let newURL = outcome.relocated[item] else { return item }

                // The staged item may have changed or only partially deleted.

                return CleanupHistoryFile(originalURL: item.originalURL, trashURL: newURL)

            }

            if let delta = outcome.availableSpaceChange {

                entries[index].availableSpaceChange = (entries[index].availableSpaceChange ?? 0) + delta

            }

            if outcome.relocated.isEmpty {

                persist()

            } else if persistImmediately() {

                TrashPurgeJournal.clear(at: TrashPurgeJournal.defaultURL)

            }

        }

        // 永久删除必须同步清掉隔离舱克隆：APFS CoW 块共享意味着不清克隆
        // 就没有真正释放磁盘空间。
        if let vaultID = entry.vaultID, !outcome.removed.isEmpty {

            let libraryURL = entry.libraryURL

            await Task.detached(priority: .utility) {

                VaultManager.removeBatch(id: vaultID, in: VaultManager.vaultRoot(for: libraryURL))

            }.value

            if let index = entries.firstIndex(where: { $0.id == entryID }) {

                entries[index].vaultID = nil

                persist()

            }

        }

        if outcome.removed.isEmpty { return String(localized: "没有可清空的项目；项目可能已变化或缺少校验信息") }

        if outcome.failedCount > 0 { return String(format: String(localized: "已清空 %@ 项，%@ 项未清空"), String(outcome.removed.count), String(outcome.failedCount)) }

        return String(format: String(localized: "已清空 %@ 项"), String(outcome.removed.count))

    }

    /// lsof 探测（FCP 运行时可达 10 秒超时）与逐项搬移全部后台执行，

    /// 主线程只在收尾时更新内存列表。

    func restore(_ entry: CleanupHistoryEntry) async -> String {

        guard !isBusy else { return String(localized: "正在处理其他项目") }

        isRestoring = true

        defer { isRestoring = false }

        let libraryURL = entry.libraryURL

        let trashedItems = entry.trashedItems

        let outcome = await Task.detached(priority: .userInitiated) {

            guard !LibraryUseDetector().libraryIsInUse(libraryURL) else {

                return RestoreOutcome(restored: [], failures: 0, libraryInUse: true)

            }

            let fileManager = FileManager.default

            var restored = Set<CleanupHistoryFile>()

            var failures = 0

            for item in trashedItems {

                guard fileManager.fileExists(atPath: item.trashURL.path),

                      !fileManager.fileExists(atPath: item.originalURL.path),

                      fileManager.isWritableFile(atPath: item.originalURL.deletingLastPathComponent().path) else {

                    failures += 1

                    continue

                }

                do {

                    try fileManager.moveItem(at: item.trashURL, to: item.originalURL)

                    restored.insert(item)

                } catch {

                    failures += 1

                }

            }

            return RestoreOutcome(restored: restored, failures: failures, libraryInUse: false)

        }.value

        guard !outcome.libraryInUse else {

            return String(localized: "Final Cut Pro 正在使用此资源库")

        }

        if let index = entries.firstIndex(where: { $0.id == entry.id }) {

            entries[index].trashedItems.removeAll { outcome.restored.contains($0) }

            persist()

        }

        if outcome.restored.isEmpty { return outcome.failures > 0 ? String(localized: "没有可恢复的项目") : String(localized: "项目已不在废纸篓") }

        return outcome.failures == 0 ? String(format: String(localized: "已恢复 %@ 项"), String(outcome.restored.count)) : String(format: String(localized: "已恢复 %@ 项，%@ 项失败"), String(outcome.restored.count), String(outcome.failures))

    }

    func exportData(as format: HistoryExportFormat) -> Data {

        switch format {

        case .json:

            let encoder = JSONEncoder()

            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

            return (try? encoder.encode(entries)) ?? Data()

        case .csv:

            var csv = "Date,Library,Moved to Trash,Available Space Change (bytes),Items,Categories,Errors\n"

            let formatter = ISO8601DateFormatter()

            for entry in entries {

                let date = formatter.string(from: entry.date)

                let library = escapeCSV(entry.libraryName)

                let size = FormatHelpers.bytes(entry.freedSize)

                let items = "\(entry.itemCount)"

                let spaceChange = entry.availableSpaceChange.map(String.init) ?? ""

                let categories = entry.categories.map(\.chineseName).joined(separator: "; ")

                let errors = entry.errorMessages.joined(separator: "; ")

                csv += "\(date),\(library),\(escapeCSV(size)),\(spaceChange),\(items),\(escapeCSV(categories)),\(escapeCSV(errors))\n"

            }

            return csv.data(using: .utf8) ?? Data()

        }

    }

    /// 诊断包用：最近带错误信息的记录（新 → 旧）。

    func recentFailures(limit: Int = 20) -> [DiagnosticsFailure] {

        entries

            .filter { !$0.errorMessages.isEmpty }

            .prefix(limit)

            .map { DiagnosticsFailure(date: $0.date, libraryName: $0.libraryName, errorMessages: $0.errorMessages) }

    }

    @discardableResult

    func presentExportPanel(as format: HistoryExportFormat) -> Bool {

        let panel = NSSavePanel()

        panel.nameFieldStringValue = "FCP-Cleaner-History.\(format.fileExtension)"

        panel.allowedContentTypes = [format == .csv

            ? UTType.commaSeparatedText

            : UTType.json]

        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else { return false }

        let data = exportData(as: format)

        do {

            try data.write(to: url, options: .atomic)

            return true

        } catch {

            return false

        }

    }

    private func escapeCSV(_ field: String) -> String {

        if field.contains(",") || field.contains("\"") || field.contains("\n") {

            return "\"\(field.replacingOccurrences(of: "\"", with: "\"\""))\""

        }

        return field

    }

    func clear() {

        guard !isBusy else { return }

        entries.removeAll()

        persist()

    }

    private func persist() {

        let snapshot = entries

        let url = storageURL

        Self.persistQueue.async {

            do {

                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)

            } catch {

                // History persistence must never interfere with cleanup.

            }

        }

    }

    private func persistImmediately() -> Bool {

        let snapshot = entries

        let url = storageURL

        return Self.persistQueue.sync {

            do {

                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)

                return true

            } catch { return false }

        }

    }

}
