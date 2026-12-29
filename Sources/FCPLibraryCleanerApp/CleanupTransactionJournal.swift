// [INPUT]: 用户确认的清理计划、卷身份、逐项移动回执及历史提交结果。
// [OUTPUT]: 按批次身份持久化的待办和废纸篓位置，兼容旧版计划日志。
// [POS]: 清理与重启恢复共用的写前日志。写入失败时停止继续移动。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import OSLog

struct CleanupRun: Codable, Sendable {
    let id: UUID
    let startedAt: Date
    var plan: CleanupPlan
    let volumes: [String: String]
    var moved: [URL] = []
    var files: [CleanupHistoryFile] = []
    var vaultID: UUID?

    static func volume(_ url: URL) -> String? {
        // 避免使用 URL 缓存的旧卷属性。
        let fresh = URL(fileURLWithPath: url.path, isDirectory: true)
        return try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func capture(_ plan: CleanupPlan, startedAt: Date) -> CleanupRun {
        var volumes: [String: String] = [:]
        for url in [plan.libraryURL] + plan.entries.map(\.item.url) {
            volumes[url.path] = volume(url)
        }
        return CleanupRun(id: UUID(), startedAt: startedAt, plan: plan, volumes: volumes)
    }

    func pending(history: CleanupHistoryEntry?, historyReady: Bool = true) -> InterruptedCleanupSummary? {
        var completed = Set(moved)
        if let history, history.id == id {
            completed.formUnion(history.completedOriginalURLs ?? history.trashedItems.map(\.originalURL))
        }
        let remaining = plan.filtering(keeping: Set(plan.entries.map(\.id)).subtracting(completed))
        guard !remaining.entries.isEmpty else { return nil }
        // 不存在、无权限、旧档案无卷身份、同路径换盘，都不构成已完成的证据。
        let ready =
            historyReady
            && ([plan.libraryURL] + remaining.entries.map(\.id)).allSatisfy { url in
                guard let expected = volumes[url.path], Self.volume(url) == expected else { return false }
                return FileManager.default.isReadableFile(atPath: url.path)
            }
        return InterruptedCleanupSummary(
            id: id, startedAt: startedAt, libraryName: plan.libraryURL.deletingPathExtension().lastPathComponent,
            libraryURL: plan.libraryURL, plan: remaining, isAvailable: ready)
    }
}

struct CleanupTransaction: Codable, Sendable {
    var runs: [CleanupRun]
    var startedAt: Date { runs.map(\.startedAt).min() ?? .distantPast }
    var plans: [CleanupPlan] { runs.map(\.plan) }
    private(set) var legacy = false
    private enum CodingKeys: CodingKey { case runs, startedAt, plans }

    init(runs: [CleanupRun]) { self.runs = runs }

    init(startedAt: Date, plans: [CleanupPlan]) {
        runs = plans.map { CleanupRun(id: UUID(), startedAt: startedAt, plan: $0, volumes: [:]) }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let runs = try values.decodeIfPresent([CleanupRun].self, forKey: .runs) {
            self.init(runs: runs)
        } else {
            self.init(
                startedAt: try values.decode(Date.self, forKey: .startedAt),
                plans: try values.decode([CleanupPlan].self, forKey: .plans))
            legacy = true
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(runs, forKey: .runs)
    }
}

@MainActor
final class CleanupTransactionJournal {
    private static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "journal")
    private let archive: AtomicFileStore<CleanupTransaction>

    init(directory: URL? = nil) {
        let base =
            directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)
        archive = AtomicFileStore(url: base.appendingPathComponent("CleanupTransaction.json"), durable: true)
    }

    func load() async -> CleanupTransaction? {
        let value = await archive.load()
        guard value?.legacy == true else { return value }
        // 在串行读改写中给旧档案生成持久 ID，不把当前同名挂载点当作原卷。
        guard await persist({ _ in }) else { return nil }
        return await archive.load()
    }

    func save(_ transaction: CleanupTransaction) async {
        _ = await persist { current in current = transaction }
    }

    @discardableResult
    func begin(plans: [CleanupPlan], startedAt: Date = Date(), resuming: UUID? = nil) async -> [CleanupRun]? {
        guard !plans.isEmpty else { return nil }
        let runs = await Task.detached(priority: .userInitiated) {
            plans.map { CleanupRun.capture($0, startedAt: startedAt) }
        }.value
        let saved = await persist { current in
            var existing = current?.runs ?? []
            if let resuming {
                guard runs.count == 1, let run = runs.first,
                    let index = existing.firstIndex(where: { $0.id == resuming }),
                    existing[index].moved.isEmpty, existing[index].files.isEmpty,
                    existing[index].plan.libraryURL == run.plan.libraryURL,
                    Set(run.plan.entries).isSubset(of: Set(existing[index].plan.entries)),
                    ([run.plan.libraryURL] + run.plan.entries.map(\.id)).allSatisfy({
                        run.volumes[$0.path] != nil && run.volumes[$0.path] == existing[index].volumes[$0.path]
                    })
                else { throw CleanupError.recoveryWriteFailed }
                // 只接管此次用户重新确认的剩余项。未勾选条目继续留在原日志。
                let old = existing[index]
                let keep = Set(old.plan.entries.map(\.id)).subtracting(run.plan.entries.map(\.id))
                if keep.isEmpty { existing.remove(at: index) } else { existing[index].plan = old.plan.filtering(keeping: keep) }
            }
            current = CleanupTransaction(runs: existing + runs)
        }
        return saved ? runs : nil
    }

    func recordMove(runID: UUID, originalURL: URL, item: TrashedItem?, vaultID: UUID?) async throws {
        let file = item.map { CleanupHistoryFile(originalURL: $0.originalURL, trashURL: $0.trashURL, snapshot: $0.snapshot) }
        let saved = await persist { current in
            guard var transaction = current, let index = transaction.runs.firstIndex(where: { $0.id == runID }),
                transaction.runs[index].plan.entries.contains(where: { $0.id == originalURL }),
                item == nil || item?.originalURL == originalURL
            else { throw CleanupError.recoveryWriteFailed }
            if !transaction.runs[index].moved.contains(originalURL) {
                transaction.runs[index].moved.append(originalURL)
                if let file { transaction.runs[index].files.append(file) }
            }
            transaction.runs[index].vaultID = vaultID
            current = transaction
        }
        if !saved { throw CleanupError.recoveryWriteFailed }
    }

    /// 历史刷盘成功后，才将本轮已交付的回执从日志移除。失败、未开始的条目继续保留。
    func acknowledge(_ completed: [UUID: Set<URL>]) async -> Bool {
        guard !completed.isEmpty else { return true }
        return await persist { current in
            guard var transaction = current else { return }
            for index in transaction.runs.indices {
                let run = transaction.runs[index]
                guard let delivered = completed[run.id] else { continue }
                guard Set(run.moved).isSubset(of: delivered),
                    Set(run.files.map(\.originalURL)).isSubset(of: delivered)
                else { throw CleanupError.recoveryWriteFailed }
                let remaining = Set(run.plan.entries.map(\.id)).subtracting(delivered)
                transaction.runs[index] = CleanupRun(
                    id: run.id, startedAt: run.startedAt,
                    plan: run.plan.filtering(keeping: remaining), volumes: run.volumes)
            }
            transaction.runs.removeAll { completed[$0.id] != nil && $0.plan.entries.isEmpty }
            current = transaction.runs.isEmpty ? nil : transaction
        }
    }

    @discardableResult
    func finish(ids: Set<UUID>) async -> Bool {
        guard !ids.isEmpty else { return true }
        return await persist { current in
            current?.runs.removeAll { ids.contains($0.id) }
            if current?.runs.isEmpty == true { current = nil }
        }
    }

    private func persist(_ transform: @escaping @Sendable (inout CleanupTransaction?) throws -> Void) async -> Bool {
        do {
            try await archive.updateChecked(transform)
            return true
        } catch {
            Self.logger.error("清理事务日志写入失败: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

struct InterruptedCleanupSummary: Identifiable, Sendable {
    let id: UUID
    let startedAt: Date
    let libraryName: String
    let libraryURL: URL
    let plan: CleanupPlan
    let isAvailable: Bool
    var pendingCount: Int { plan.entries.count }
    var pendingSize: Int64 { plan.spaceToFree }
}
