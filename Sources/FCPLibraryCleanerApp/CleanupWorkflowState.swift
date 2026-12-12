// [INPUT]: 单库/批量清理确认、预检与执行进度、通知队列、中断事务与孤儿隔离舱条目。
// [OUTPUT]: 独立可观察的 CleanupWorkflowState 状态容器。
// [POS]: 自 LibraryStore 拆出的清理流程状态层；与目录浏览和偏好设置解耦。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Observation

@Observable @MainActor
final class CleanupWorkflowState {
    var cleanConfirmation: CleanConfirmation?
    var batchCleanConfirmation: BatchCleanConfirmation?
    var isBatchCleaning = false
    var isCleaning = false
    var isPreflighting = false
    var cleanupPreparationCompleted = 0
    var cleanupPreparationTotal = 0
    var batchCleanupCompleted = 0
    var batchCleanupTotal = 0
    var singleCleanupCompleted = 0
    var singleCleanupTotal = 0
    var cleaningLibraryID: LibraryRecord.ID?
    var cleanupSummary: CleanupSummary?
    var cleanupNotice: CleanupNotice?
    var pendingCleanupNotices: [CleanupNotice] = []

    /// Workflow Extension「归档就绪」意图：等该库首次扫描完成后自动进入确认弹窗。
    var pendingArchiveIntent: URL?

    /// 上次清理中断后重建的待清计划摘要（历史页入口），处置完毕自动清空。
    var interruptedCleanups: [InterruptedCleanupSummary] = []

    /// 废纸篓孤儿隔离舱批次：废纸篓已被用户清空、克隆仍持块引用。
    var orphanedVaultEntries: [CleanupHistoryEntry] = []
}
