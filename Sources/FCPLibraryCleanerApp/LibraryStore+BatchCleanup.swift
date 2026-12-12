// [INPUT]: LibraryStore 的批量勾选、Core 清理计划和 CleanupCoordinator。
// [OUTPUT]: 批量清理的预检、逐库执行与协作式取消状态流。
// [POS]: 自 LibraryStore+Cleanup.swift 拆分；单库链路见该文件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation

extension LibraryStore {
    func requestBatchClean() {
        guard !isPreflighting, !isCleaning else { return }
        isPreflighting = true
        cleanupPreparationCompleted = 0
        cleanupPreparationTotal = batchSelectedIDs.count
        var entries: [BatchCleanupEntry] = []
        for record in libraries where batchSelectedIDs.contains(record.id) {
            record.cleanupError = nil
            record.preflightFailure = nil
            guard let result = record.scanResult,
                record.cleanableDisplaySize >= Self.minimumCleanableSize
            else { continue }
            do {
                let plan = try CleanupPlan(scanResult: result, categories: planCategories)
                if !plan.entries.isEmpty {
                    entries.append(BatchCleanupEntry(record: record, plan: plan))
                }
            } catch {
                showPreflightFailure(error, record: record)
            }
        }
        guard !entries.isEmpty else {
            isPreflighting = false
            cleanupPreparationTotal = 0
            return
        }
        cleanupPreparationTotal = entries.count
        Task {
            // 移动大目录期间避免系统休眠/节流
            let batchActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: String(localized: "FCP Cleaner 批量预检与清理")
            )
            defer { ProcessInfo.processInfo.endActivity(batchActivity) }

            // 占用检测只扫一遍宿主进程：全部候选共用一份快照，逐库判断是纯内存前缀匹配
            // （131 个库不再各扫一次 FCP 的地址空间）。真正执行前仍由引擎实时复核。
            let useSnapshot = await Task.detached(priority: .userInitiated) {
                LibraryUseDetector().snapshotActiveProcesses()
            }.value
            var failure: (Error, LibraryRecord)?
            for entry in entries {
                do {
                    try await cleanupCoordinator.preflight(entry.plan, useSnapshot: useSnapshot)
                } catch {
                    failure = (error, entry.record)
                    break
                }
                cleanupPreparationCompleted += 1
            }
            if let failure {
                showPreflightFailure(failure.0, record: failure.1)
            } else {
                batchCleanConfirmation = BatchCleanConfirmation(entries: entries)
            }
            isPreflighting = false
            cleanupPreparationCompleted = 0
            cleanupPreparationTotal = 0
        }
    }

    func performConfirmedBatchCleanup(_ confirmation: BatchCleanConfirmation) {
        guard !isCleaning else { return }
        batchCleanConfirmation = nil
        isBatchCleaning = true
        isCleaning = true
        batchCleanupCompleted = 0
        batchCleanupTotal = confirmation.entries.count
        cleanupTask = Task {
            // 批量事务一并落盘（并等到写完），中断后按库分组重建
            await cleanupJournal.begin(plans: confirmation.entries.map(\.plan))
            let batchStart = ContinuousClock.now
            var freedSize: Int64 = 0
            var cleanedItemCount = 0
            var errorCount = 0
            var firstErrorMessage: String?
            var categories = Set<CacheCategory>()

            var recordsToRescan: [LibraryRecord] = []
            var summaryLibraries: [CleanupSummaryLibrary] = []
            var cancelled = false
            // 只有完整处理（成功或已记录失败）的库才结束事务；取消时剩余
            // 条目保留在日志中，供中断重建入口继续。
            var completedLibraryURLs: Set<URL> = []
            for entry in confirmation.entries {
                if Task.isCancelled {
                    cancelled = true
                    break
                }

                let record = entry.record
                record.cleanupBeforeSize = record.scanResult?.totalAllocatedSize
                record.cleanupAfterSize = nil
                do {
                    let result = try await cleanupCoordinator.execute(
                        entry.plan, volumeID: entry.record.volumeID, snapshotEnabled: cleanupSnapshotsEnabled,
                        vaultEnabled: vaultRetentionDays > 0)
                    if result.wasCancelled { cancelled = true }
                    record.lastCleanup = result
                    applyImmediateCleanupDelta(record, freed: result.freedAllocatedSize)
                    cleanupHistory.append(
                        libraryName: record.displayName, libraryURL: record.url, plan: entry.plan, result: result,
                        volumeName: record.volumeName)
                    record.failedCleanupPlan =
                        result.errors.isEmpty
                        ? nil
                        : entry.plan.retryingItemsNotCompleted(in: result)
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
                    summaryLibraries.append(
                        CleanupSummaryLibrary(
                            name: record.displayName,
                            freedSize: result.freedAllocatedSize,
                            itemCount: result.movedToTrash.count,
                            errorMessage: result.errors.first?.localizedDescription,
                            succeeded: result.errors.isEmpty
                        ))
                    if !result.wasCancelled { completedLibraryURLs.insert(entry.plan.libraryURL) }
                } catch {
                    errorCount += 1
                    firstErrorMessage = firstErrorMessage ?? error.localizedDescription
                    record.failedCleanupPlan = entry.plan
                    record.cleanupError = error.localizedDescription
                    cleanupHistory.appendFailure(libraryName: record.displayName, libraryURL: record.url, plan: entry.plan, error: error)
                    summaryLibraries.append(
                        CleanupSummaryLibrary(
                            name: record.displayName,
                            freedSize: 0,
                            itemCount: 0,
                            errorMessage: error.localizedDescription,
                            succeeded: false
                        ))
                    completedLibraryURLs.insert(entry.plan.libraryURL)
                }
                batchCleanupCompleted += 1
                if cancelled { break }
            }

            let batchElapsed = ContinuousClock.now - batchStart
            let batchSeconds = Double(batchElapsed.components.seconds) + Double(batchElapsed.components.attoseconds) / 1e18
            batchSelectedIDs.removeAll()
            isBatchCleaning = false
            isCleaning = false
            batchCleanupCompleted = 0
            batchCleanupTotal = 0
            for record in recordsToRescan {
                scan(record, preserveLastCleanup: true, force: true)
            }

            let outcomeTitle = cancelled ? String(localized: "批量清理已取消") : String(localized: "批量清理完成")
            showCleanupNotice(
                CleanupNotice(
                    title: outcomeTitle,
                    libraryCount: confirmation.entries.count,
                    freedSize: freedSize,
                    cleanedItemCount: cleanedItemCount,
                    categories: categories,
                    errorCount: errorCount,
                    errorMessage: firstErrorMessage
                ))
            cleanupSummary = CleanupSummary(
                title: outcomeTitle,
                libraryCount: confirmation.entries.count,
                totalFreedSize: freedSize,
                totalItemCount: cleanedItemCount,
                categories: categories,
                errorCount: errorCount,
                elapsedSeconds: batchSeconds,
                libraries: summaryLibraries
            )
            // 取消不是成功也不是失败：不发成功触觉与系统通知，界面通知已说明。
            if !cancelled {
                // v5.0 5.2：清理成功的触觉反馈（系统设置开启"触觉反馈"时生效）。
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                NotificationController.shared.cleanupFinished(
                    freedSize: freedSize,
                    libraryCount: confirmation.entries.count,
                    errorCount: errorCount,
                    enabled: notificationsEnabled
                )
            }
            await cleanupJournal.finish(libraryURLs: completedLibraryURLs)
            // 清理完成后清退过期隔离舱（P1-2：非通知开关路径），并重查废纸篓孤儿批次。
            cleanupHistory.purgeExpiredVaults(keeping: libraries.map(\.url), retentionDays: vaultRetentionDays)
            await refreshOrphanedVaultEntries()
            reconcileInterruptedCleanup()
            cleanupTask = nil
        }
    }
}
