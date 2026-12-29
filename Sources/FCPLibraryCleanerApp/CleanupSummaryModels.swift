// [INPUT]: Core 执行结果与批量任务统计。
// [OUTPUT]: 区分成功、取消和失败的逐库摘要。
// [POS]: App 清理完成页数据模型。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

struct CleanupSummaryLibrary: Identifiable, Sendable {
    let id = UUID()

    let name: String
    let freedSize: Int64
    let itemCount: Int
    let errorMessage: String?
    let succeeded: Bool
    var cancelled = false

    static func outcome(name: String, result: CleanupResult) -> CleanupSummaryLibrary {
        CleanupSummaryLibrary(
            name: name, freedSize: result.freedAllocatedSize, itemCount: result.movedToTrash.count,
            errorMessage: result.errors.first?.localizedDescription ?? (result.wasCancelled ? String(localized: "清理已取消") : nil),
            succeeded: result.errors.isEmpty && !result.wasCancelled, cancelled: result.wasCancelled)
    }
}

struct CleanupSummary: Identifiable, Sendable {
    let id = UUID()

    let title: String
    let libraryCount: Int
    let totalFreedSize: Int64
    let totalItemCount: Int
    let categories: Set<CacheCategory>
    let errorCount: Int
    let elapsedSeconds: Double
    let libraries: [CleanupSummaryLibrary]
    var wasCancelled = false
}
