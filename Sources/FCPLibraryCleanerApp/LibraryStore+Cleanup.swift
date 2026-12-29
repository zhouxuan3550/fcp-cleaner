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
        guard !isPreflighting, !isCleaning, canCleanRecord(record), let result = record.scanResult else { return }
        do {
            var plan = try record.restrictedPlan(result: result, categories: planCategories)
            if let selectedEventName {
                plan = plan.filtering(keeping: CleanupEventSelection.matchingURLs(in: plan, eventName: selectedEventName))
            }
            guard !plan.entries.isEmpty else { return }
            preflight(record: record, request: CleanupRequest(plan: plan, isRetry: false))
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
        if !batchSelectedIDs.isEmpty { return !selectedBatchRecords.isEmpty }
        guard let selected = selectedLibrary else { return false }
        return canCleanRecord(selected)
    }

    var hasSelectableBatchCandidates: Bool {
        !batchCleanableLibraries.isEmpty && !isPreflighting && !isCleaning && !isBatchCleaning
    }

    func requestRetry(_ record: LibraryRecord) {
        guard !isPreflighting, !isCleaning, !record.isScanning, !record.isQueued else { return }
        if let request = record.blockedRequest {
            preflight(record: record, request: request)
        } else if record.preflightFailure == nil, let plan = record.failedCleanupPlan {
            preflight(record: record, request: CleanupRequest(plan: plan, isRetry: true, resuming: record.failedCleanupRunID))
        }
    }

    // MARK: - 中断事务恢复

    func reconcileInterruptedCleanup() {
        guard !isCleaning else { return }
        interruptedReconciliationID = UUID()
        let reconciliationID = interruptedReconciliationID
        Task { [weak self] in
            guard let self else { return }
            await cleanupHistory.waitForLoad()
            let transaction = await cleanupJournal.load()
            guard reconciliationID == interruptedReconciliationID, !isCleaning else { return }
            guard let transaction else {
                interruptedCleanups = []
                return
            }
            let committed = await cleanupHistory.recoverMoves(transaction.runs)
            guard reconciliationID == interruptedReconciliationID, !isCleaning else { return }
            let history = cleanupHistory.entries
            var delivered: [UUID: Set<URL>] = [:]
            for run in transaction.runs {
                guard let entry = history.first(where: { $0.id == run.id }) else { continue }
                let completed = Set(entry.completedOriginalURLs ?? entry.trashedItems.map(\.originalURL))
                if run.plan.entries.contains(where: { completed.contains($0.id) }) { delivered[run.id] = completed }
            }
            var ready = committed
            if ready { ready = await cleanupJournal.acknowledge(delivered) }
            guard reconciliationID == interruptedReconciliationID, !isCleaning else { return }
            let historyReady = ready
            let pending = await Task.detached(priority: .utility) {
                transaction.runs.compactMap { run in
                    run.pending(history: history.first { $0.id == run.id }, historyReady: historyReady)
                }
            }.value
            guard reconciliationID == interruptedReconciliationID, !isCleaning else { return }
            interruptedCleanups = pending
            if !ready {
                showPreflightFailure(CleanupError.recoveryWriteFailed, record: nil)
            }
        }
    }

    func rebuildInterruptedCleanup(_ summary: InterruptedCleanupSummary) {
        guard !isPreflighting, !isCleaning, summary.isAvailable,
            interruptedCleanups.contains(where: { $0.id == summary.id && $0.isAvailable })
        else { return }
        guard
            let record = libraries.first(where: {
                $0.url.standardizedFileURL == summary.libraryURL.standardizedFileURL
            })
        else {
            showPreflightFailure(CleanupError.volumeOffline(summary.libraryURL), record: nil)
            return
        }
        guard !record.isQueued, !record.isScanning else { return }
        preflight(record: record, request: CleanupRequest(plan: summary.plan, isRetry: true, resuming: summary.id))
    }

    func discardInterruptedCleanup(_ summary: InterruptedCleanupSummary) {
        guard !isCleaning else { return }
        Task {
            guard await cleanupHistory.persistImmediately(), await cleanupJournal.finish(ids: [summary.id]) else {
                showPreflightFailure(CleanupError.recoveryWriteFailed, record: nil)
                return
            }
            for record in libraries {
                if record.failedCleanupRunID == summary.id {
                    record.failedCleanupPlan = nil
                    record.failedCleanupRunID = nil
                }
                if record.blockedRequest?.resuming == summary.id { record.blockedRequest = nil }
            }
            reconcileInterruptedCleanup()
        }
    }

    private func preflight(record: LibraryRecord, request: CleanupRequest) {
        guard record.permits(request.plan) else {
            showPreflightFailure(CleanupError.scanIncomplete(record.url), record: record)
            return
        }
        isPreflighting = true
        record.cleanupError = nil
        record.preflightFailure = nil
        record.blockedRequest = nil
        Task {
            defer {
                isPreflighting = false
                cleanupPreparationCompleted = 0
                cleanupPreparationTotal = 0
            }
            do {
                cleanupPreparationCompleted = 0
                cleanupPreparationTotal = 1
                try await cleanupCoordinator.preflight(request.plan)
                guard libraries.contains(where: { $0 === record }), !record.isScanning, !record.isQueued else {
                    throw CleanupError.scanIncomplete(record.url)
                }
                cleanConfirmation = CleanConfirmation(
                    record: record, plan: request.plan, isRetry: request.isRetry, resuming: request.resuming)
            } catch {
                showPreflightFailure(error, record: record, request: request)
            }
        }
    }

    func showPreflightFailure(_ error: Error, record: LibraryRecord?, request: CleanupRequest? = nil, notify: Bool = true) {
        record?.blockedRequest = request
        let message = error.localizedDescription
        record?.cleanupError = message
        if let known = error as? CleanupError {
            record?.preflightFailure = .known(known)
        } else {
            record?.preflightFailure = .unknown
        }
        guard notify else { return }
        showCleanupNotice(
            CleanupNotice(
                title: record?.displayName ?? String(localized: "清理前检查未通过"),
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
        guard !isCleaning, !isPreflighting else { return }
        guard !cleanupHistory.isBusy else {
            showPreflightFailure(CleanupError.recoveryWriteFailed, record: nil)
            return
        }
        cleanConfirmation = nil
        guard confirmation.record.permits(confirmation.plan), !confirmation.record.isScanning, !confirmation.record.isQueued,
            libraries.contains(where: { $0 === confirmation.record })
        else {
            showPreflightFailure(CleanupError.scanIncomplete(confirmation.record.url), record: confirmation.record)
            return
        }
        interruptedReconciliationID = UUID()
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
            defer {
                isCleaning = false
                cleaningLibraryID = nil
                singleCleanupCompleted = 0
                singleCleanupTotal = 0
                cleanupTask = nil
                reconcileInterruptedCleanup()
            }
            guard let run = await cleanupJournal.begin(plans: [confirmation.plan], resuming: confirmation.resuming)?.first else {
                showPreflightFailure(CleanupError.recoveryWriteFailed, record: record)
                return
            }
            // 单库清理同样不可被节流打断
            let cleanActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: String(localized: "FCP Cleaner 清理资源库")
            )
            defer { ProcessInfo.processInfo.endActivity(cleanActivity) }

            do {
                let result = try await cleanupCoordinator.executeRecorded(
                    run, journal: cleanupJournal, history: cleanupHistory, record: record, snapshotEnabled: cleanupSnapshotsEnabled,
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
                applyImmediateCleanupDelta(record, freed: result.freedAllocatedSize)

                let historyEntryID = run.id
                record.failedCleanupPlan = confirmation.plan.retryingItemsNotCompleted(in: result)
                record.failedCleanupRunID = record.failedCleanupPlan == nil ? nil : run.id
                var notice = CleanupNotice(
                    title: result.wasCancelled ? String(localized: "清理已取消") : record.displayName,
                    libraryCount: 1,
                    freedSize: result.freedAllocatedSize,
                    cleanedItemCount: result.movedToTrash.count,
                    categories: Set(confirmation.plan.entries.map(\.item.category)),
                    errorCount: result.errors.count,
                    errorMessage: result.errors.first?.localizedDescription, wasCancelled: result.wasCancelled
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
                record.failedCleanupRunID = run.id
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
                NotificationController.shared.cleanupFinished(
                    freedSize: 0,
                    libraryCount: 1,
                    errorCount: 1,
                    enabled: notificationsEnabled
                )
            }
            // 清理完成后清退过期隔离舱（P1-2），并立即重查废纸篓孤儿批次。
            cleanupHistory.purgeExpiredVaults(keeping: libraries.map(\.url), retentionDays: vaultRetentionDays)
            await refreshOrphanedVaultEntries()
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
        reconcileSharedCaches()
        evaluateLowSpace()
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
        let waitingIDs = Set(libraries.filter {
            $0.isScanning || $0.isQueued || $0.accessReport?.mounted == false ||
                (!$0.editingLock && !isLibraryIgnored($0) && knownCleanableSize(for: $0) >= Self.minimumCleanableSize)
        }.map(\.id))
        if !isPreflighting && !isCleaning { batchSelectedIDs.formIntersection(waitingIDs) }

        if let selectedID, libraries.contains(where: { $0.id == selectedID && ($0.isScanning || $0.isQueued) }) { return }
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
