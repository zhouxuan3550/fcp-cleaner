// [INPUT]: 用户已确认、尚未执行完的清理计划。
// [OUTPUT]: Application Support 下的清理事务日志（原子、刷盘落盘）。
// [POS]: App 崩溃恢复依据；全部文件 I/O 在 AtomicFileStore actor 上执行。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import OSLog

/// 一次已确认待执行的清理事务（单库一个计划，批量为多个）。
/// 在用户确认后、执行前落盘；执行结果写入历史后即清除。
/// 若应用在执行中途崩溃/断电，日志会保留下来，供下次启动重建待清计划（历史页入口）。
struct CleanupTransaction: Codable, Sendable {
    let startedAt: Date
    let plans: [CleanupPlan]
}

/// 清理事务日志。全部文件 I/O 都在 `AtomicFileStore` actor 上执行——主线程只发起
/// 调用并等待，不再同步读写磁盘。「确认后、执行前落盘」的顺序由调用方
/// `await begin(plans:)` 返回后才执行清理来保证。
@MainActor
final class CleanupTransactionJournal {
    private static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "journal")

    private let archive: AtomicFileStore<CleanupTransaction>

    /// `directory` 供测试注入临时目录；生产环境用 Application Support。
    init(directory: URL? = nil) {
        let base =
            directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)
        // durable：写完并刷盘才算成功——断电后仍能据此重建待清计划。
        archive = AtomicFileStore(url: base.appendingPathComponent("CleanupTransaction.json"), durable: true)
    }

    func load() async -> CleanupTransaction? {
        await archive.load()
    }

    func save(_ transaction: CleanupTransaction) async {
        await persist { current in current = transaction }
    }

    /// 将新执行计划并入现有中断事务；同一资源库的新计划替换旧计划。
    /// 这样逐库恢复时不会覆盖其它资源库尚未处理的事务。
    /// 读—改—写在 actor 内原子完成，并发调用不会互相覆盖。
    func begin(plans: [CleanupPlan], startedAt: Date = Date()) async {
        guard !plans.isEmpty else { return }
        let replacingURLs = Set(plans.map { $0.libraryURL.standardizedFileURL })
        await persist { current in
            let retained =
                current?.plans.filter {
                    !replacingURLs.contains($0.libraryURL.standardizedFileURL)
                } ?? []
            current = CleanupTransaction(
                startedAt: current?.startedAt ?? startedAt,
                plans: retained + plans
            )
        }
    }

    /// 只移除已经有明确结局的资源库，保留同一批中其它中断计划。
    func finish(libraryURLs: Set<URL>) async {
        let standardizedURLs = Set(libraryURLs.map(\.standardizedFileURL))
        await persist { current in
            guard let transaction = current else { return }
            let remaining = transaction.plans.filter {
                !standardizedURLs.contains($0.libraryURL.standardizedFileURL)
            }
            current = remaining.isEmpty ? nil : CleanupTransaction(startedAt: transaction.startedAt, plans: remaining)
        }
    }

    func clear() async {
        await archive.remove()
    }

    /// 日志写失败绝不能阻止清理执行；最坏情况是中断后无法自动重建。
    private func persist(_ transform: @escaping @Sendable (inout CleanupTransaction?) -> Void) async {
        do {
            try await archive.update(transform)
        } catch {
            Self.logger.error("清理事务日志写入失败: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// 历史页展示用的中断事务摘要，携带重建出的待清计划。
struct InterruptedCleanupSummary: Identifiable {
    let id = UUID()

    let startedAt: Date
    let libraryName: String
    let libraryURL: URL
    let plan: CleanupPlan

    var pendingCount: Int { plan.entries.count }

    var pendingSize: Int64 { plan.spaceToFree }
}
