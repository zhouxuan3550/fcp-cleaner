// [INPUT]: 清理引擎的结果（CleanupResult）、用户在历史页的恢复 / 清空 / 导出操作。
// [OUTPUT]: 可观察的清理历史（内存快照）+ Application Support 下的持久档案。
// [POS]: App 状态仓库；文件 I/O 全部在 AtomicFileStore actor 上执行，主线程零磁盘访问。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation
import OSLog
import Observation
import UniformTypeIdentifiers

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
    var wasCancelled: Bool? = nil
    var availableSpaceChange: Int64? = nil

    /// 清理前创建的 APFS 本地快照时间（仅内置卷、设置开启时存在）。
    var snapshotDate: Date? = nil

    /// 引擎执行耗时；旧档案缺字段按 nil 解码，向后兼容。
    var elapsedSeconds: Double? = nil

    /// 清理时资源库所在卷的名称；用于历史洞察按卷统计。
    var volumeName: String? = nil

    /// 清理前创建的隔离舱批次（可原位还原）；过期清退后历史仍在、按钮自动消失。
    var vaultID: UUID? = nil
    /// 已提交的移动与原卷身份不受随后恢复、清空或同路径新渲染影响。
    var completedOriginalURLs: [URL]? = nil
    var volumes: [String: String]? = nil
}

/// 清理历史仓库。主线程只持有内存快照；档案的加载与落盘全部在 `AtomicFileStore`
/// actor 上串行执行。
///
/// 加载时序（取代旧的「主线程同步加载」）：
/// 1. init 只发起后台加载，`isLoaded == false` 期间 `entries` 为空；
/// 2. 加载完成前到达的内存变更被**缓冲**，加载完成后按序回放再落盘——
///    「加载完成前的写入」既不会丢，也绝不会覆盖尚未读出的旧档案；
/// 3. 必须以历史为输入的流程（启动对账）用 `await waitForLoad()` 等待。
@Observable @MainActor
final class CleanupHistoryStore {
    private static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "history")

    private(set) var entries: [CleanupHistoryEntry] = []
    /// 磁盘档案是否已就位。
    private(set) var isLoaded = false
    private(set) var canPersist = true
    private(set) var orphanCloneSizes: [UUID: Int64] = [:]
    private(set) var isPurging = false
    private(set) var isRestoring = false
    private(set) var isRecovering = false
    var isBusy: Bool { isPurging || isRestoring || isRecovering }

    func purgeAllVaults(in roots: [URL]) async {
        guard !isBusy, canPersist else { return }
        isPurging = true
        defer { isPurging = false }
        let removed = await VaultManager.purgeAllConfirmed(in: roots)
        clearVaultAssociations(removed)
        if !removed.isEmpty { await persistImmediately() }
    }

    @ObservationIgnored private let archive: AtomicFileStore<[CleanupHistoryEntry]>
    /// 加载完成前到达的内存变更，按先后顺序回放。
    @ObservationIgnored private var deferredMutations: [(inout [CleanupHistoryEntry]) -> Void] = []
    @ObservationIgnored private let recoversPendingPurgeOnLoad: Bool
    @ObservationIgnored private var loadTask: Task<Void, Never>? = nil

    /// 默认走真实 Application Support 档案；测试注入临时路径隔离，
    /// 注入时跳过全局废纸篓日志恢复（不触碰真实用户数据）。
    @ObservationIgnored private let vaultAccess: HistoryVaultAccess

    init(storageURL: URL? = nil, vaultAccess: HistoryVaultAccess = HistoryVaultAccess()) {
        self.vaultAccess = vaultAccess
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)
        // durable：清空废纸篓后的条目位置要靠这份档案找回，落盘并刷盘才算写入成功。
        archive = AtomicFileStore(
            url: storageURL ?? directory.appendingPathComponent("CleanupHistory.json"), durable: true
        )
        recoversPendingPurgeOnLoad = storageURL == nil
        loadTask = Task { [weak self] in
            await self?.loadFromDisk()
        }
    }

    /// 等待磁盘档案就位（启动对账等「必须先有历史」的流程用）。
    func waitForLoad() async {
        await loadTask?.value
    }

    private func loadFromDisk() async {
        guard !isLoaded else { return }
        var merged: [CleanupHistoryEntry]
        do {
            merged = try await archive.readChecked() ?? []
        } catch {
            canPersist = false
            isLoaded = true
            Self.logger.error("无法读取清理历史，保留原档案并停止写入")
            return
        }
        let replay = deferredMutations
        deferredMutations.removeAll()
        for mutation in replay {
            mutation(&merged)
        }
        entries = merged.sorted { $0.date > $1.date }
        isLoaded = true
        if !replay.isEmpty { persist() }
        if recoversPendingPurgeOnLoad { await recoverPendingPurge() }
    }

    /// 所有内存变更的唯一入口：加载完成后直接应用并安排落盘；加载完成前缓冲。
    private func mutate(_ mutation: @escaping (inout [CleanupHistoryEntry]) -> Void) {
        guard isLoaded else {
            deferredMutations.append(mutation)
            return
        }
        mutation(&entries)
        persist()
    }

    /// 上次清理在「暂存改名 → 落盘 → 清日志」途中崩溃时，把暂存项目名修正回档案。
    /// 锁文件创建、日志读取、改名、落盘、清日志全是磁盘操作——全部在后台执行；
    /// 跨进程锁对象跨 await 持有，期间其他进程无法进入清空流程。
    func recoverPendingPurge() async {
        guard !isBusy, isLoaded else { return }
        isRecovering = true
        defer { isRecovering = false }

        let journalURL = TrashPurgeJournal.defaultURL
        let recovery = await Task.detached(priority: .utility) { () -> (TrashPurgeLock, TrashPurgeJournal?)? in
            guard let lock = TrashPurgeLock.acquire(for: journalURL) else { return nil }
            return (lock, TrashPurgeJournal.recover(at: journalURL))
        }.value
        guard let (lock, pending) = recovery else { return }
        defer { withExtendedLifetime(lock) {} }

        guard let pending,
            let index = entries.firstIndex(where: { $0.trashedItems.contains(pending.item) })
        else { return }
        entries[index].trashedItems = entries[index].trashedItems.map { item in
            item == pending.item ? CleanupHistoryFile(originalURL: item.originalURL, trashURL: pending.stagedURL) : item
        }
        // 先把修正后的位置落盘，成功后才能清掉日志。
        if await persistImmediately() {
            await Task.detached(priority: .utility) {
                TrashPurgeJournal.clear(at: journalURL)
            }.value
        }
    }

    @discardableResult
    func append(
        libraryName: String,
        libraryURL: URL,
        plan: CleanupPlan,
        result: CleanupResult,
        volumeName: String? = nil, id: UUID = UUID(), volumes: [String: String]? = nil
    ) -> UUID {
        let entry = CleanupHistoryEntry(
            id: id,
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
            wasCancelled: result.wasCancelled, snapshotDate: result.snapshotDate,
            elapsedSeconds: result.elapsedSeconds,
            volumeName: volumeName,
            vaultID: result.vaultID,
            completedOriginalURLs: result.movedToTrash, volumes: volumes
        )
        mutate { list in
            list.insert(entry, at: 0)
            if list.count > 200 { list.removeLast(list.count - 200) }
        }
        return entry.id
    }

    /// 崩溃发生在逐项日志已写、历史未提交之间时，从回执重建历史。按轮次幂等。
    func recoverMoves(_ runs: [CleanupRun]) async -> Bool {
        await waitForLoad()
        for run in runs where !run.moved.isEmpty && !entries.contains(where: { $0.id == run.id }) {
            let moved = run.plan.filtering(keeping: Set(run.moved))
            let files = run.files.map { TrashedItem(originalURL: $0.originalURL, trashURL: $0.trashURL, snapshot: $0.snapshot) }
            let result = CleanupResult(
                movedToTrash: run.moved, trashedItems: files, freedAllocatedSize: moved.spaceToFree,
                errors: [], vaultID: run.vaultID)
            append(
                libraryName: run.plan.libraryURL.deletingPathExtension().lastPathComponent,
                libraryURL: run.plan.libraryURL, plan: moved, result: result, id: run.id, volumes: run.volumes)
        }
        return await persistImmediately()
    }

    /// 只有实际被清退的批次才解除关联。离线和权限失败保留恢复入口。
    func clearVaultAssociations(_ removed: Set<UUID>) {
        guard !removed.isEmpty else { return }
        mutate { list in
            let counts = Dictionary(grouping: list.compactMap(\.vaultID), by: { $0 })
            for index in list.indices {
                if let id = list[index].vaultID, removed.contains(id), counts[id]?.count == 1 { list[index].vaultID = nil }
            }
        }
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
        mutate { $0.insert(entry, at: 0) }
    }

    /// 一键原位还原：隔离舱克隆经指纹核验后按原路径移回。
    func restoreFromVault(_ entry: CleanupHistoryEntry) async -> String {
        guard let vaultID = entry.vaultID else { return String(localized: "该记录没有隔离舱批次") }
        guard !isBusy else { return String(localized: "正在处理其他项目") }
        isRestoring = true
        defer { isRestoring = false }

        let access = vaultAccess
        let outcome = await Task.detached(priority: .userInitiated) { () -> Result<VaultRestoreResult, CleanupError> in
            if let error = LibraryUseDetector().blockingError(for: entry.libraryURL) { return .failure(error) }
            guard let record = access.record(entry) else { return .failure(.volumeOffline(entry.libraryURL)) }
            let allowed = Set(entry.trashedItems.map(\.originalURL))
            return .success(VaultManager.restoreSnapshot(record, allowedOriginalURLs: allowed))
        }.value
        guard case .success(let result) = outcome else {
            if case .failure(.volumeOffline) = outcome { return String(localized: "无法读取隔离舱批次，请检查原磁盘和保留期。") }
            if case .failure(let error) = outcome { return error.localizedDescription }
            return String(localized: "没有可恢复的项目")
        }
        let incomplete = result.conflicts.count + result.integrityFailures.count
        if incomplete == 0 {
            let removed = await Task.detached(priority: .utility) {
                guard let batch = access.record(entry), batch.entries.isEmpty else { return false }
                return VaultManager.removeBatch(id: vaultID, in: access.root(entry.libraryURL))
            }.value
            if removed {
                clearVaultAssociations([vaultID])
                guard await persistImmediately() else { return CleanupError.recoveryWriteFailed.localizedDescription }
            }
        }
        if result.restored.isEmpty {
            return String(localized: "原位还原未完成：原路径已被占用或内容校验未通过")
        }
        return String(format: String(localized: "已原位还原 %@ 项，%@ 项未完成"), String(result.restored.count), String(incomplete))
    }

    /// 启动与清理后清退过期隔离舱批次（按各卷舱位 + 家目录舱位）。
    /// 舱位解析（resourceValues）与目录遍历一律后台执行。
    func purgeExpiredVaults(keeping libraryURLs: [URL], retentionDays: Int) {
        guard retentionDays > 0 else { return }

        let interval = TimeInterval(retentionDays) * 86_400
        Task {
            await waitForLoad()
            let removed = await Task.detached(priority: .utility) {
                let roots = VaultManager.allVaultRoots(for: libraryURLs)
                return VaultManager.purgeExpiredConfirmed(in: roots, olderThan: interval)
            }.value
            if !removed.isEmpty {
                clearVaultAssociations(removed)
                await persistImmediately()
            }
        }
    }

    func orphanedVaultEntries() async -> [CleanupHistoryEntry] {
        let access = vaultAccess
        let candidates = entries.filter { $0.vaultID != nil && !$0.trashedItems.isEmpty }
        let sizes = await Task.detached(priority: .utility) {
            candidates.reduce(into: [UUID: Int64]()) { result, entry in
                result[entry.id] = access.orphanSize(entry)
            }
        }.value
        orphanCloneSizes = sizes
        return candidates.filter { sizes[$0.id] != nil }
    }

    /// 每次手动释放前再次核实原卷及废纸篓。只有已移除的批次参与累加。
    func releaseOrphanedVaults(_ orphans: [CleanupHistoryEntry]) async -> Int64 {
        guard !isBusy else { return 0 }
        isPurging = true
        defer { isPurging = false }
        let access = vaultAccess
        let requestedIDs = Set(orphans.map(\.id))
        let current = entries.filter { requestedIDs.contains($0.id) }
        let (removed, bytes) = await Task.detached(priority: .utility) {
            var removed = Set<UUID>()
            var bytes: Int64 = 0
            for entry in current {
                guard let vaultID = entry.vaultID, let size = access.orphanSize(entry),
                    VaultManager.removeBatch(id: vaultID, in: access.root(entry.libraryURL))
                else { continue }
                removed.insert(vaultID)
                let total = bytes.addingReportingOverflow(size)
                bytes = total.overflow ? .max : total.partialValue
            }
            return (removed, bytes)
        }.value
        if !removed.isEmpty {
            clearVaultAssociations(removed)
            await persistImmediately()
        }
        return bytes
    }

    /// 在 Finder 中定位仍在废纸篓里的项目；都不在了则打开废纸篓。存在性检查在后台。
    func showInTrash(_ entry: CleanupHistoryEntry) async {
        let candidates = entry.trashedItems.map(\.trashURL)
        let existing = await Task.detached(priority: .userInitiated) {
            candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
        }.value
        if !existing.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(existing)
        } else if let trash = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {
            NSWorkspace.shared.open(trash)
        }
    }

    /// Called only after explicit confirmation in the history view.
    /// 锁与日志是磁盘操作：在后台取锁，跨进程锁对象跨 await 持有直到清日志完成。
    func purge(_ entryID: UUID) async -> String {
        guard !isBusy else { return String(localized: "正在处理其他项目") }
        guard let entry = entries.first(where: { $0.id == entryID }) else { return String(localized: "清理记录已不存在") }
        isPurging = true
        defer { isPurging = false }

        let journalURL = TrashPurgeJournal.defaultURL
        guard
            let lock = await Task.detached(
                priority: .userInitiated,
                operation: {
                    TrashPurgeLock.acquire(for: journalURL)
                }
            ).value
        else {
            return String(localized: "其他窗口正在处理清理记录")
        }
        defer { withExtendedLifetime(lock) {} }

        let items = entry.trashedItems
        let outcome = await Task.detached(priority: .userInitiated) {
            TrashPurgeService.purge(items)
        }.value
        mutate { list in
            guard let index = list.firstIndex(where: { $0.id == entryID }) else { return }
            list[index].trashedItems.removeAll { outcome.removed.contains($0) }
            list[index].trashedItems = list[index].trashedItems.map { item in
                guard let newURL = outcome.relocated[item] else { return item }
                // The staged item may have changed or only partially deleted.
                return CleanupHistoryFile(originalURL: item.originalURL, trashURL: newURL)
            }
            if let delta = outcome.availableSpaceChange {
                list[index].availableSpaceChange = (list[index].availableSpaceChange ?? 0) + delta
            }
        }
        // 条目被改名时：新位置必须先落盘，成功后才能清掉恢复日志。
        if !outcome.relocated.isEmpty, await persistImmediately() {
            await Task.detached(priority: .utility) {
                TrashPurgeJournal.clear(at: journalURL)
            }.value
        }
        guard await persistImmediately() else { return CleanupError.recoveryWriteFailed.localizedDescription }
        let access = vaultAccess
        if let vaultID = entry.vaultID {
            let removed = await Task.detached(priority: .utility) {
                access.removeAfterPurge(entry, outcome: outcome)
            }.value
            if removed {
                clearVaultAssociations([vaultID])
                guard await persistImmediately() else { return CleanupError.recoveryWriteFailed.localizedDescription }
            }
        }
        if outcome.removed.isEmpty { return String(localized: "没有可清空的项目；项目可能已变化或缺少校验信息") }
        if outcome.failedCount > 0 {
            return String(format: String(localized: "已清空 %@ 项，%@ 项未清空"), String(outcome.removed.count), String(outcome.failedCount))
        }
        return String(format: String(localized: "已清空 %@ 项"), String(outcome.removed.count))
    }

    /// 占用探测与逐项搬移全部后台执行，主线程只在收尾时更新内存列表。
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

            var restored = Set<CleanupHistoryFile>()

            var failures = 0
            for item in trashedItems {
                do {
                    guard let libraryVolume = entry.volumes?[libraryURL.path],
                        let expected = entry.volumes?[item.originalURL.path], CleanupRun.volume(item.trashURL) == expected
                    else { throw CleanupError.volumeOffline(item.trashURL) }
                    try TrashRestoreService.restore(item, libraryURL: libraryURL, libraryVolume: libraryVolume)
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
        mutate { list in
            if let index = list.firstIndex(where: { $0.id == entry.id }) {
                list[index].trashedItems.removeAll { outcome.restored.contains($0) }
            }
        }
        if !outcome.restored.isEmpty, !(await persistImmediately()) { return CleanupError.recoveryWriteFailed.localizedDescription }
        if outcome.restored.isEmpty {
            return outcome.failures > 0 ? String(localized: "无法核实原项目或原位置已占用，请在废纸篓中查看。") : String(localized: "项目已不在废纸篓")
        }
        return outcome.failures == 0
            ? String(format: String(localized: "已恢复 %@ 项"), String(outcome.restored.count))
            : String(format: String(localized: "已恢复 %@ 项，%@ 项失败"), String(outcome.restored.count), String(outcome.failures))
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

    /// 导出面板在主线程，写盘在后台（网络保存位置 / 休眠磁盘不应冻住界面）。
    @discardableResult
    func presentExportPanel(as format: HistoryExportFormat) async -> Bool {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FCP-Cleaner-History.\(format.fileExtension)"
        panel.allowedContentTypes = [
            format == .csv
                ? UTType.commaSeparatedText
                : UTType.json
        ]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        let data = exportData(as: format)
        do {
            try await Task.detached(priority: .userInitiated) {
                try data.write(to: url, options: .atomic)
            }.value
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
        mutate { $0.removeAll() }
    }

    /// 测试注入：以给定档案替换存储并直接填充内存条目（绕过后台加载时序）。
    func overrideEntriesForTesting(_ entries: [CleanupHistoryEntry], storageURL: URL) {
        _ = storageURL  // 存储在 init 时固定；这里只覆盖内存态，档案由测试自行准备。
        self.entries = entries
        self.isLoaded = true
    }

    /// 防抖落盘：扫描 / 清理风暴期间的连续变更合并为一次写入。
    private func persist() {
        if canPersist { archive.schedule(entries) }
    }

    /// 立即落盘并等到写完（崩溃恢复路径用）。返回是否写入成功。
    @discardableResult
    func persistImmediately() async -> Bool {
        guard canPersist && isLoaded else { return false }
        do {
            try await archive.save(entries)
            return true
        } catch {
            Self.logger.error("清理历史落盘失败: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
