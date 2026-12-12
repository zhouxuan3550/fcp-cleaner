// [INPUT]: LibraryStore 的选择状态、Core 清理计划和 CleanupCoordinator。
// [OUTPUT]: 单库清理的预检、可恢复错误、确认、执行、取消与通知原位还原状态流。
// [POS]: App 清理入口；批量链路见 LibraryStore+BatchCleanup.swift。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation

// MARK: - 清理请求、中断恢复、预检与执行

extension LibraryStore {
    func requestClean(_ record: LibraryRecord, selectedEventName: String? = nil) {
        guard !isPreflighting, !isCleaning else { return }
        guard let result = record.scanResult,
            record.cleanableDisplaySize >= Self.minimumCleanableSize
        else { return }
        do {
            let plan = try CleanupPlan(scanResult: result, categories: planCategories)
            guard !plan.entries.isEmpty else { return }

            let initiallyIncludedURLs: Set<URL>?
            if let selectedEventName {
                let matching = CleanupEventSelection.matchingURLs(in: plan, eventName: selectedEventName)
                guard !matching.isEmpty else { return }
                initiallyIncludedURLs = matching
            } else {
                initiallyIncludedURLs = nil
            }
            preflight(record: record, plan: plan, isRetry: false, initiallyIncludedURLs: initiallyIncludedURLs)
        } catch {
            showPreflightFailure(error, record: record)
        }
    }

    var canRescanSelectedLibrary: Bool {
        guard let selected = selectedLibrary else { return false }
        return !selected.isScanning && !selected.isQueued
    }

    var canRequestCleanupForSelection: Bool {
        guard !isPreflighting, !isCleaning, !isBatchCleaning else { return false }
        if !batchSelectedIDs.isEmpty { return true }
        guard let selected = selectedLibrary else { return false }
        return selected.scanResult != nil
            && selected.cleanableDisplaySize >= Self.minimumCleanableSize
            && !selected.isScanning
    }

    var hasSelectableBatchCandidates: Bool {
        !batchCleanableLibraries.isEmpty && !isPreflighting && !isCleaning && !isBatchCleaning
    }

    func requestRetry(_ record: LibraryRecord) {
        guard !isPreflighting, !isCleaning else { return }
        guard let plan = record.failedCleanupPlan else { return }
        preflight(record: record, plan: plan, isRetry: true)
    }

    // MARK: 中断事务恢复（P4-7）

    /// 启动及每次清理收尾时对账：依据事务日志与清理历史的差集重建待清计划。
    /// 历史加载、事务日志读写、磁盘存在性检查全部在后台执行，绝不上主线程。
    /// 历史与日志都是本函数的输入：两者就位之前不会产出任何对账结果。
    func reconcileInterruptedCleanup() {
        interruptedReconciliationID = UUID()
        let reconciliationID = interruptedReconciliationID
        Task { [weak self] in
            guard let self else { return }
            await self.cleanupHistory.waitForLoad()
            let transaction = await self.cleanupJournal.load()
            guard reconciliationID == self.interruptedReconciliationID else { return }
            guard let transaction else {
                if !self.interruptedCleanups.isEmpty { self.interruptedCleanups = [] }
                return
            }
            // 历史里已记录移入废纸篓的原始路径视为"已完成"
            let completedURLs = Set(self.cleanupHistory.entries.flatMap { $0.trashedItems.map(\.originalURL) })
            let plans = transaction.plans
            let startedAt = transaction.startedAt
            let summaries = await Task.detached(priority: .utility) {
                Self.resolvePending(from: plans, startedAt: startedAt, completedURLs: completedURLs)
            }.value
            guard reconciliationID == self.interruptedReconciliationID else { return }
            self.interruptedCleanups = summaries
            if summaries.isEmpty { await self.cleanupJournal.clear() }
        }
    }

    nonisolated private static func resolvePending(
        from plans: [CleanupPlan],
        startedAt: Date,
        completedURLs: Set<URL>
    ) -> [InterruptedCleanupSummary] {
        var summaries: [InterruptedCleanupSummary] = []
        for plan in plans {
            guard
                let pendingPlan = plan.planForPendingEntries(
                    exists: { FileManager.default.fileExists(atPath: $0.path) },
                    isCompleted: { completedURLs.contains($0) }
                )
            else { continue }
            summaries.append(
                InterruptedCleanupSummary(
                    startedAt: startedAt,
                    libraryName: plan.libraryURL.deletingPathExtension().lastPathComponent,
                    libraryURL: plan.libraryURL,
                    plan: pendingPlan
                ))
        }
        return summaries
    }

    /// 历史页入口：重建的待清计划走与普通清理完全相同的预检 + 用户确认流程，
    /// 绝不自动清理（产品红线）。
    func rebuildInterruptedCleanup(_ summary: InterruptedCleanupSummary) {
        guard !isPreflighting, !isCleaning, !isBatchCleaning else { return }
        guard
            let record = libraries.first(where: {
                $0.url.standardizedFileURL == summary.libraryURL.standardizedFileURL
            })
        else {
            showCleanupNotice(
                CleanupNotice(
                    title: String(localized: "无法重建待清计划"),
                    libraryCount: 1,
                    freedSize: 0,
                    cleanedItemCount: 0,
                    categories: [],
                    errorCount: 1,
                    errorMessage: String(format: String(localized: "资源库「%@」当前不在线或已从列表移除，请先连接磁盘"), String(summary.libraryName))
                ))
            return
        }
        preflight(record: record, plan: summary.plan, isRetry: false)
    }

    func discardInterruptedCleanup(_ summary: InterruptedCleanupSummary) {
        interruptedCleanups.removeAll { $0.id == summary.id }
        // 先等日志更新落盘再对账：否则对账会读到旧日志、把刚丢弃的计划重新建出来。
        Task {
            await cleanupJournal.finish(libraryURLs: [summary.libraryURL])
            reconcileInterruptedCleanup()
        }
    }

    private func preflight(record: LibraryRecord, plan: CleanupPlan, isRetry: Bool, initiallyIncludedURLs: Set<URL>? = nil) {
        isPreflighting = true
        record.cleanupError = nil
        record.preflightFailure = nil
        Task {
            do {
                cleanupPreparationCompleted = 0
                cleanupPreparationTotal = 1
                try await cleanupCoordinator.preflight(plan)
                cleanupPreparationCompleted = 1
                cleanConfirmation = CleanConfirmation(
                    record: record, plan: plan, isRetry: isRetry, initiallyIncludedURLs: initiallyIncludedURLs)
            } catch {
                showPreflightFailure(error, record: record)
            }
            isPreflighting = false
            cleanupPreparationCompleted = 0
            cleanupPreparationTotal = 0
        }
    }

    func showPreflightFailure(_ error: Error, record: LibraryRecord?) {
        let message = error.localizedDescription
        record?.cleanupError = message
        if let known = error as? CleanupError {
            record?.preflightFailure = .known(known)
        } else {
            record?.preflightFailure = .unknown
        }
        showCleanupNotice(
            CleanupNotice(
                title: String(localized: "清理前检查未通过"),
                libraryCount: record == nil ? 0 : 1,
                freedSize: 0,
                cleanedItemCount: 0,
                categories: [],
                errorCount: 1,
                errorMessage: message
            ))
    }

    /// 取消正在执行的清理（单库/批量）。引擎在条目边界停止，已完成部分
    /// 照常入账；剩余条目保留在事务日志中，可从历史页重建或经重试入口继续。
    func cancelCleanup() {
        cleanupTask?.cancel()
    }

    func performConfirmedCleanup(_ confirmation: CleanConfirmation) {
        guard !isCleaning else { return }
        cleanConfirmation = nil
        isCleaning = true
        let record = confirmation.record
        let recordID = record.id
        cleaningLibraryID = record.id
        singleCleanupCompleted = 0
        singleCleanupTotal = confirmation.plan.entries.count
        record.cleanupBeforeSize = record.scanResult?.totalAllocatedSize
        record.cleanupAfterSize = nil
        cleanupTask = Task {
            // 事务日志先于执行落盘（并等到写完）：崩溃/断电后可依据它与重扫差集重建待清计划
            await cleanupJournal.begin(plans: [confirmation.plan])
            // 单库清理同样不可被节流打断
            let cleanActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: String(localized: "FCP Cleaner 清理资源库")
            )
            defer { ProcessInfo.processInfo.endActivity(cleanActivity) }

            var cancelled = false
            do {
                let result = try await cleanupCoordinator.execute(
                    confirmation.plan, volumeID: record.volumeID, snapshotEnabled: cleanupSnapshotsEnabled,
                    vaultEnabled: vaultRetentionDays > 0,
                    onProgress: { completed, total in
                        Task { @MainActor in
                            guard self.cleaningLibraryID == recordID else { return }
                            self.singleCleanupCompleted = completed
                            self.singleCleanupTotal = total
                        }
                    }
                )
                record.lastCleanup = result
                cancelled = result.wasCancelled
                applyImmediateCleanupDelta(record, freed: result.freedAllocatedSize)

                let historyEntryID = cleanupHistory.append(
                    libraryName: record.displayName, libraryURL: record.url, plan: confirmation.plan, result: result,
                    volumeName: record.volumeName)
                record.failedCleanupPlan =
                    (result.errors.isEmpty && !result.wasCancelled)
                    ? nil
                    : confirmation.plan.retryingItemsNotCompleted(in: result)
                var notice = CleanupNotice(
                    title: result.wasCancelled ? String(localized: "清理已取消") : record.displayName,
                    libraryCount: 1,
                    freedSize: result.freedAllocatedSize,
                    cleanedItemCount: result.movedToTrash.count,
                    categories: Set(confirmation.plan.entries.map(\.item.category)),
                    errorCount: result.errors.count,
                    errorMessage: result.errors.first?.localizedDescription
                )
                // WP-1：单库清理产生隔离舱批次时，通知浮层提供「原位还原」快捷入口。
                if result.vaultID != nil { notice.undoHistoryEntryID = historyEntryID }
                showCleanupNotice(notice)
                record.cleanupError =
                    result.errors.isEmpty
                    ? nil
                    : result.errors.map(\.localizedDescription).joined(separator: "\n")
                scan(record, preserveLastCleanup: true, force: true)
                // 取消不是成功也不是失败：不发成功触觉与系统通知，界面通知已说明。
                if !result.wasCancelled {
                    // v5.0 5.2：清理成功的触觉反馈（系统设置开启"触觉反馈"时生效）。
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    NotificationController.shared.cleanupFinished(
                        freedSize: result.freedAllocatedSize,
                        libraryCount: 1,
                        errorCount: result.errors.count,
                        enabled: notificationsEnabled
                    )
                }
            } catch {
                record.cleanupError = error.localizedDescription
                record.failedCleanupPlan = confirmation.plan
                cleanupHistory.appendFailure(libraryName: record.displayName, libraryURL: record.url, plan: confirmation.plan, error: error)
                showCleanupNotice(
                    CleanupNotice(
                        title: record.displayName,
                        libraryCount: 1,
                        freedSize: 0,
                        cleanedItemCount: 0,
                        categories: Set(confirmation.plan.entries.map(\.item.category)),
                        errorCount: 1,
                        errorMessage: error.localizedDescription
                    ))
                // v5.0 5.2：清理成功的触觉反馈（系统设置开启"触觉反馈"时生效）。
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                NotificationController.shared.cleanupFinished(
                    freedSize: 0,
                    libraryCount: 1,
                    errorCount: 1,
                    enabled: notificationsEnabled
                )
            }
            // 事务已有结局（成功或已记录的失败），日志使命完成；
            // 取消时保留剩余条目，供中断重建/重试入口继续。
            if !cancelled {
                await cleanupJournal.finish(libraryURLs: [confirmation.plan.libraryURL])
            }
            // 清理完成后清退过期隔离舱（P1-2），并立即重查废纸篓孤儿批次。
            cleanupHistory.purgeExpiredVaults(keeping: libraries.map(\.url), retentionDays: vaultRetentionDays)
            await refreshOrphanedVaultEntries()
            reconcileInterruptedCleanup()
            isCleaning = false
            cleaningLibraryID = nil
            singleCleanupCompleted = 0
            singleCleanupTotal = 0
            cleanupTask = nil
        }
    }

    func remove(_ records: [LibraryRecord]) {
        let ids = Set(records.map(\.id))

        let removedURLs = records.map(\.url)
        // 移除库时清掉未消费的归档意图（P0-4 取消路径）。
        for record in records where pendingArchiveIntent == record.url {
            pendingArchiveIntent = nil
        }
        for record in records {
            scanQueue.removePending(record)
            record.scanControl?.cancel()
            record.eventRefreshTask?.cancel()
            record.liveEvents = nil
            record.eventWatchID = UUID()
            bookmarks.endAccess(key: record.url)
        }
        libraries.removeAll { ids.contains($0.id) }
        batchSelectedIDs.subtract(ids)
        selectedID = nil
        reconcileFilteredLibraries()
        saveRecents()
        // 缓存清理与列表变更解耦：慢盘上删除文件也不阻塞界面。
        let scanCache = scanCache
        Task {
            for url in removedURLs {
                await scanCache.removeCache(for: url)
            }
        }
    }

    func reconcileFilteredLibraries() {
        let waitingIDs = Set(waitingLibraries.map(\.id))
        batchSelectedIDs.formIntersection(waitingIDs)

        let filteredIDs = Set(filteredLibraries.map(\.id))
        if let selectedID, filteredIDs.contains(selectedID) { return }
        selectedID = filteredLibraries.first?.id
    }

    func knownCleanableSize(for record: LibraryRecord) -> Int64 {
        record.cleanableDisplaySize
    }

    /// 待清理列表中周增长最大者（须为正增长），供列表突出显示。
    var fastestGrowingLibraryID: LibraryRecord.ID? {
        let records = waitingLibraries
        let growthByURL = LibrarySizeTrend.weeklyGrowthByLibrary(records.map(\.url))

        var bestID: LibraryRecord.ID?
        var bestGrowth: Int64 = 0
        for record in records {
            guard let growth = growthByURL[record.url.standardizedFileURL], growth > bestGrowth else { continue }
            bestGrowth = growth
            bestID = record.id
        }
        return bestID
    }

    func effectiveCleanableSize(for record: LibraryRecord) -> Int64 {
        record.cleanableDisplaySize
    }

    func estimatedCleanupDuration(forBytes bytes: Int64, volumeID: String?) -> Double? {
        guard let volumeID,
            let bytesPerSecond = CleanupThroughputStore.averageBytesPerSecond(volumeID: volumeID),
            bytesPerSecond > 0
        else { return nil }
        return Double(bytes) / bytesPerSecond
    }

    /// Batch ETA sums per-entry estimates; nil when any involved volume lacks history.
    func estimatedBatchCleanupDuration(entries: [(bytes: Int64, volumeID: String?)]) -> Double? {
        guard !entries.isEmpty else { return nil }

        var total = 0.0
        for entry in entries {
            guard let duration = estimatedCleanupDuration(forBytes: entry.bytes, volumeID: entry.volumeID) else {
                return nil
            }
            total += duration
        }
        return total
    }

    func applyImmediateCleanupDelta(_ record: LibraryRecord, freed: Int64) {
        guard freed > 0 else { return }
        record.pendingFreedSize += freed
        // 兜底基数取未扣 penalty 的原始值，避免与 cleanableDisplaySize 的扣减重复。
        let known = record.lastKnownCleanableSize ?? record.scanResult?.confirmedCleanableSize ?? 0
        record.lastKnownCleanableSize = max(0, known - freed)
        if let total = record.lastKnownTotalSize {
            record.lastKnownTotalSize = max(0, total - freed)
        }
        saveRecents()
    }

    /// WP-1：清理完成通知上的「原位还原」快捷入口。复用历史页同一条
    /// 还原链路（后台 lsof + 指纹核验），成功后强制重扫该库刷新占用。
    func restoreVaultFromNotice(entryID: UUID) {
        guard !isCleaning, !isPreflighting, !cleanupHistory.isBusy,
            let entry = cleanupHistory.entries.first(where: { $0.id == entryID }),
            entry.vaultID != nil
        else { return }
        let libraryURL = entry.libraryURL
        Task {
            let message = await cleanupHistory.restoreFromVault(entry)

            let restored = cleanupHistory.entries.first(where: { $0.id == entryID })?.vaultID == nil
            if restored,
                let record = libraries.first(where: { $0.url.standardizedFileURL == libraryURL.standardizedFileURL })
            {
                scan(record, preserveLastCleanup: true, force: true)
            }
            showCleanupNotice(
                CleanupNotice(
                    title: restored ? String(localized: "原位还原完成") : String(localized: "原位还原未完成"),
                    libraryCount: 1,
                    freedSize: 0,
                    cleanedItemCount: 0,
                    categories: [],
                    errorCount: restored ? 0 : 1,
                    errorMessage: restored ? nil : message,
                    customSummary: restored ? message : ""
                ))
        }
    }
}

enum CleanupEventSelection {
    static func matchingURLs(in plan: CleanupPlan, eventName: String) -> Set<URL> {
        Set(
            plan.entries.compactMap { entry -> URL? in
                let location = FCPStructureRules.candidateLocation(for: entry.item.url, ruleID: entry.item.ruleID)
                return location?.eventName == eventName ? entry.item.url : nil
            })
    }
}
