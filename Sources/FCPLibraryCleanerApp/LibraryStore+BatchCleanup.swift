// [INPUT]: LibraryStore 的批量勾选、Core 清理计划和 CleanupCoordinator。
// [OUTPUT]: 批量清理的预检、逐库执行与协作式取消状态流。
// [POS]: 自 LibraryStore+Cleanup.swift 拆分；单库链路见该文件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation

extension LibraryStore {
    func requestBatchClean(scope: [UUID: Set<URL>]? = nil, goalGap: Int64? = nil) {
        guard !isPreflighting, !isCleaning else { return }
        let records = scope.map { frozen in libraries.filter { frozen[$0.id] != nil } } ?? selectedBatchRecords
        guard scope == nil || records.count == scope?.count else { return }
        guard !records.isEmpty else { return }
        let selection = Set(records.map(\.id))
        let categories = planCategories
        isPreflighting = true
        cleanupPreparationCompleted = 0
        cleanupPreparationTotal = records.count
        Task {
            defer {
                isPreflighting = false
                cleanupPreparationCompleted = 0
                cleanupPreparationTotal = 0
            }
            let useSnapshot = await cleanupCoordinator.batchSnapshot()
            var entries: [BatchCleanupEntry] = []
            var blocked: [BatchCleanConfirmation.Blocked] = []
            for record in records {
                defer { cleanupPreparationCompleted += 1 }
                record.cleanupError = nil
                record.preflightFailure = nil
                record.blockedRequest = nil
                var request: CleanupRequest?
                do {
                    guard canCleanRecord(record), let result = record.scanResult else {
                        throw CleanupError.scanIncomplete(record.url)
                    }
                    let plan = try record.restrictedPlan(result: result, categories: categories, scope: scope?[record.id])
                    if let kept = scope?[record.id], Set(plan.entries.map(\.id)) != kept {
                        throw CleanupError.scanIncomplete(record.url)
                    }
                    guard !plan.entries.isEmpty else { throw CleanupError.scanIncomplete(record.url) }
                    request = CleanupRequest(plan: plan, isRetry: false)
                    try await cleanupCoordinator.preflight(plan, useSnapshot: useSnapshot)
                    entries.append(BatchCleanupEntry(record: record, plan: plan))
                } catch {
                    showPreflightFailure(error, record: record, request: request, notify: false)
                    let advice = (record.preflightFailure ?? .unknown).advice
                    blocked.append(.init(id: record.id, name: record.displayName, reason: error.localizedDescription + " " + advice))
                }
            }
            guard (scope != nil || selection == Set(selectedBatchRecords.map(\.id))), categories == planCategories else {
                showPreflightFailure(CleanupError.scanIncomplete(records[0].url), record: nil)
                return
            }
            batchCleanConfirmation = BatchCleanConfirmation(entries: entries, blocked: blocked, scope: scope, goalGap: goalGap)
        }
    }

    func performConfirmedBatchCleanup(_ confirmation: BatchCleanConfirmation) {
        guard !isCleaning, !isPreflighting, !confirmation.entries.isEmpty else { return }
        guard !cleanupHistory.isBusy else {
            showPreflightFailure(CleanupError.recoveryWriteFailed, record: nil)
            return
        }
        batchCleanConfirmation = nil
        let selected = Set(selectedBatchRecords.map(\.id))
        guard confirmation.entries.allSatisfy({ entry in
            let record = entry.record
            guard libraries.contains(where: { $0 === record }), canCleanRecord(record), record.permits(entry.plan) else { return false }
            if let scope = confirmation.scope {
                guard let allowed = scope[record.id] else { return false }
                return Set(entry.plan.entries.map(\.id)).isSubset(of: allowed)
            }
            return selected.contains(record.id)
        }) else {
            showPreflightFailure(CleanupError.scanIncomplete(confirmation.entries[0].record.url), record: nil)
            return
        }
        interruptedReconciliationID = UUID()
        isBatchCleaning = true
        isCleaning = true
        batchCleanupCompleted = 0
        batchCleanupTotal = confirmation.entries.count
        cleanupTask = Task {
            // 批量事务一并落盘（并等到写完），中断后按库分组重建
            defer {
                isBatchCleaning = false
                isCleaning = false
                batchCleanupCompleted = 0
                batchCleanupTotal = 0
                cleanupTask = nil
                reconcileInterruptedCleanup()
            }
            guard let runs = await cleanupJournal.begin(plans: confirmation.entries.map(\.plan)) else {
                showPreflightFailure(CleanupError.recoveryWriteFailed, record: nil)
                return
            }
            let batchStart = ContinuousClock.now
            var freedSize: Int64 = 0
            var cleanedItemCount = 0
            var errorCount = 0
            var firstErrorMessage: String?
            var categories = Set<CacheCategory>()

            var recordsToRescan: [LibraryRecord] = []
            var summaryLibraries: [CleanupSummaryLibrary] = []
            var cancelled = false
            var recoveryFailure = false
            for (entry, run) in zip(confirmation.entries, runs) {
                if Task.isCancelled {
                    cancelled = true
                    break
                }

                let record = entry.record
                record.cleanupBeforeSize = record.scanResult?.totalAllocatedSize
                record.cleanupAfterSize = nil
                do {
                    let result = try await cleanupCoordinator.executeRecorded(
                        run, journal: cleanupJournal, history: cleanupHistory, record: record, snapshotEnabled: cleanupSnapshotsEnabled,
                        vaultEnabled: vaultRetentionDays > 0)
                    if result.wasCancelled { cancelled = true }
                    record.lastCleanup = result
                    applyImmediateCleanupDelta(record, freed: result.freedAllocatedSize)
                    recoveryFailure = result.hasRecoveryFailure
                    record.failedCleanupPlan = entry.plan.retryingItemsNotCompleted(in: result)
                    record.failedCleanupRunID = record.failedCleanupPlan == nil ? nil : run.id
                    freedSize += result.freedAllocatedSize
                    cleanedItemCount += result.movedToTrash.count
                    errorCount += result.errors.count
                    firstErrorMessage = firstErrorMessage ?? result.errors.first?.localizedDescription
                    categories.formUnion(entry.plan.entries.map(\.item.category))
                    record.cleanupError =
                        result.errors.isEmpty
                        ? nil
                        : result.errors.map(\.localizedDescription).joined(separator: "\n")
                    recordsToRescan.append(record)
                    summaryLibraries.append(.outcome(name: record.displayName, result: result))
                } catch {
                    errorCount += 1
                    firstErrorMessage = firstErrorMessage ?? error.localizedDescription
                    record.failedCleanupPlan = entry.plan
                    record.failedCleanupRunID = run.id
                    record.cleanupError = error.localizedDescription
                    if case CleanupError.recoveryWriteFailed = error { recoveryFailure = true }
                    summaryLibraries.append(
                        CleanupSummaryLibrary(
                            name: record.displayName,
                            freedSize: 0,
                            itemCount: 0,
                            errorMessage: error.localizedDescription,
                            succeeded: false
                        ))
                }
                if !cancelled { batchCleanupCompleted += 1 }
                if cancelled || recoveryFailure { break }
            }

            let batchElapsed = ContinuousClock.now - batchStart
            let batchSeconds = Double(batchElapsed.components.seconds) + Double(batchElapsed.components.attoseconds) / 1e18
            batchSelectedIDs.subtract(confirmation.entries.map(\.record.id))
            for record in recordsToRescan {
                scan(record, preserveLastCleanup: true, force: true)
            }

            let outcomeTitle =
                recoveryFailure
                ? String(localized: "批量清理已暂停")
                : (cancelled ? String(localized: "批量清理已取消") : String(localized: "批量清理完成"))
            if recoveryFailure { firstErrorMessage = CleanupError.recoveryWriteFailed.localizedDescription }
            showCleanupNotice(
                CleanupNotice(
                    title: outcomeTitle,
                    libraryCount: summaryLibraries.count,
                    freedSize: freedSize,
                    cleanedItemCount: cleanedItemCount,
                    categories: categories,
                    errorCount: errorCount,
                    errorMessage: firstErrorMessage, wasCancelled: cancelled
                ))
            cleanupSummary = CleanupSummary(
                title: outcomeTitle,
                libraryCount: summaryLibraries.count,
                totalFreedSize: freedSize,
                totalItemCount: cleanedItemCount,
                categories: categories,
                errorCount: errorCount,
                elapsedSeconds: batchSeconds,
                libraries: summaryLibraries, wasCancelled: cancelled
            )
            // 取消不是成功也不是失败：不发成功触觉与系统通知，界面通知已说明。
            if !cancelled && !recoveryFailure {
                // v5.0 5.2：清理成功的触觉反馈（系统设置开启"触觉反馈"时生效）。
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                NotificationController.shared.cleanupFinished(
                    freedSize: freedSize,
                    libraryCount: summaryLibraries.count,
                    errorCount: errorCount,
                    enabled: notificationsEnabled
                )
            }
            // 清理完成后清退过期隔离舱（P1-2：非通知开关路径），并重查废纸篓孤儿批次。
            cleanupHistory.purgeExpiredVaults(keeping: libraries.map(\.url), retentionDays: vaultRetentionDays)
            await refreshOrphanedVaultEntries()
        }
    }
}
