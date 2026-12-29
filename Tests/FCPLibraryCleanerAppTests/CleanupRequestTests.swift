// [INPUT]: 短生命周期的双 Event 样本、可注入的预检快照和事务档案。
// [OUTPUT]: 断言确认范围、事务提交顺序和离线重建均与本轮用户选择一致。
// [POS]: App 层跨模块回归，所有目录位于独立临时根。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct CleanupRequestTests {
    private let dir =
        (ProcessInfo.processInfo.environment["FCP_PURGE_TEST_VOLUME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.temporaryDirectory).appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var historyFile: URL { dir.appendingPathComponent("History.json") }
    private var journalFile: URL { dir.appendingPathComponent("CleanupTransaction.json") }

    private func fixture(_ name: String) async throws -> LibraryRecord {
        let lib = dir.appendingPathComponent(name + ".fcpbundle", isDirectory: true)
        for folder in ["A/Render Files", "B/Render Files", "Shared Render Files"] {
            let url = lib.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(repeating: 3, count: 4096).write(to: url.appendingPathComponent("frame"))
            if folder.contains("/") {
                try Data("event".utf8).write(to: url.deletingLastPathComponent().appendingPathComponent("CurrentVersion.fcpevent"))
            }
        }
        try Data("db".utf8).write(to: lib.appendingPathComponent("CurrentVersion.flexolibrary"))
        let scan = try await LibraryScanner().scan(libraryURL: lib)
        let items = scan.cacheItems.map {
            CacheItem(
                url: $0.url, category: $0.category, allocatedSize: LibraryStore.minimumCleanableSize,
                logicalSize: $0.logicalSize, confidence: .confirmed, ruleID: $0.ruleID, fingerprint: $0.fingerprint)
        }
        let record = LibraryRecord(url: lib)
        record.scanResult = LibraryScanResult(
            libraryURL: lib, totalAllocatedSize: scan.totalAllocatedSize,
            totalLogicalSize: scan.totalLogicalSize, coreDataSnapshots: scan.coreDataSnapshots, cacheItems: items,
            observedCacheItems: [], protectedItems: [], issues: [])
        return record
    }

    private func store(_ coordinator: CleanupCoordinator) -> LibraryStore {
        LibraryStore(
            restoreOnInit: false, cleanupHistory: CleanupHistoryStore(storageURL: historyFile),
            cleanupJournal: CleanupTransactionJournal(directory: dir), cleanupCoordinator: coordinator)
    }

    private func waitForPreflight(_ store: LibraryStore) async throws {
        let limit = ContinuousClock.now + .seconds(4)
        while store.isPreflighting && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!store.isPreflighting)
    }

    @Test("Event A 因占用重试，始终只有 A，不取旧失败计划")
    func retryPreservesIntent() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Mutex(0)
        let store = store(
            CleanupCoordinator(check: { plan in
                #expect(plan.entries.count == 1)
                #expect(plan.entries.first?.id.deletingLastPathComponent().lastPathComponent == "A")
                if calls.withLock({
                    $0 += 1
                    return $0
                }) == 1 {
                    throw CleanupError.libraryInUse
                }
            }))
        let record = try await fixture("Example")
        store.libraries = [record]
        record.failedCleanupPlan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        store.requestClean(record, selectedEventName: "A")
        try await waitForPreflight(store)
        #expect(record.preflightFailure != nil)
        #expect(store.cleanConfirmation == nil)
        store.requestRetry(record)
        try await waitForPreflight(store)
        let confirmation = try #require(store.cleanConfirmation)
        #expect(confirmation.plan.entries.count == 1)
        #expect(confirmation.plan.entries.first?.id.deletingLastPathComponent().lastPathComponent == "A")
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("批量中间库占用仍检查最后一库，只允许确认通过的两库")
    func batchChecksEveryLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try await fixture("First")
        let second = try await fixture("Second")
        let third = try await fixture("Third")
        let path = second.url.appendingPathComponent("CurrentVersion.flexolibrary").path
        let store = store(CleanupCoordinator(batchSnapshot: { LibraryUseSnapshot(openPaths: [path], isComplete: true) }))
        store.libraries = [first, second, third]
        store.batchSelectedIDs = Set(store.libraries.map(\.id))
        store.searchText = first.displayName
        store.requestBatchClean()
        try await waitForPreflight(store)
        let confirmation = try #require(store.batchCleanConfirmation)
        #expect(confirmation.entries.map(\.record.id) == [first.id, third.id])
        #expect(confirmation.blocked.map(\.id) == [second.id])
        #expect(!store.isCleaning)
        #expect(await store.cleanupJournal.load() == nil)
    }

    @Test("指定测试卷上，两个库各自只移动 Event A，重启后可从系统废纸篓原位恢复")
    func recordedMovesRoundTripOnTestVolume() async throws {
        guard let root = ProcessInfo.processInfo.environment["FCP_PURGE_TEST_VOLUME"] else { return }
        try #require(root.hasPrefix("/Volumes/") && dir.path.hasPrefix(root + "/"))
        try #require(FileManager.default.fileExists(atPath: root))
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = CleanupTransactionJournal(directory: dir)
        let history = CleanupHistoryStore(storageURL: historyFile)
        let coordinator = CleanupCoordinator(recordThroughput: { _, _, _ in })
        let records = [try await fixture("First"), try await fixture("Second")]
        let plans = try records.map { record in
            let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
            return plan.filtering(keeping: CleanupEventSelection.matchingURLs(in: plan, eventName: "A"))
        }
        let runs = try #require(await journal.begin(plans: plans))
        try #require(runs.count == 2)
        for (record, run) in zip(records, runs) {
            try await coordinator.preflight(run.plan)
            let result = try await coordinator.executeRecorded(
                run, journal: journal, history: history,
                record: record, snapshotEnabled: false, vaultEnabled: false)
            #expect(result.errors.isEmpty)
            #expect(result.movedToTrash == run.plan.entries.map(\.id))
            let item = try #require(result.trashedItems.first)
            #expect(item.snapshot != nil)
            #expect(item.trashURL.path.hasPrefix(root + "/"))
            #expect(!FileManager.default.fileExists(atPath: item.originalURL.path))
            #expect(FileManager.default.fileExists(atPath: record.url.appendingPathComponent("B/Render Files/frame").path))
            #expect(FileManager.default.fileExists(atPath: record.url.appendingPathComponent("Shared Render Files/frame").path))
        }
        #expect(await journal.load() == nil)
        let reopened = CleanupHistoryStore(storageURL: historyFile)
        await reopened.waitForLoad()
        try #require(reopened.entries.count == 2)
        for entry in reopened.entries {
            let item = try #require(entry.trashedItems.first)
            let message = await reopened.restore(entry)
            #expect(FileManager.default.fileExists(atPath: item.originalURL.path), "\(message)")
            #expect(!FileManager.default.fileExists(atPath: item.trashURL.path))
            #expect(try TrashItemSnapshot.capture(at: item.originalURL) == item.snapshot)
        }
    }

    @Test("批量取消即使零错误也不计为成功，保留实际移动数量")
    func partialCancellationStatus() {
        var result = CleanupResult(movedToTrash: [dir], freedAllocatedSize: 4096, errors: [])
        result.wasCancelled = true
        let row = CleanupSummaryLibrary.outcome(name: "Example", result: result)
        #expect(row.cancelled && !row.succeeded)
        #expect(row.itemCount == 1 && row.freedSize == 4096)
        #expect(row.errorMessage != nil)
    }

    @Test("信息不全和命中占用都阻断，原因可区分，同前缀文件不遮挡子项")
    func occupancyReason() {
        let lib = dir.appendingPathComponent("Lib.fcpbundle")
        let incomplete = LibraryUseSnapshot(openPaths: [], isComplete: false)
        guard case .usageUnknown = incomplete.blockingError(for: lib) else {
            Issue.record("信息不全时应提示无法核实")
            return
        }
        let hit = LibraryUseSnapshot(openPaths: [lib.path + ".copy", lib.path + "/event"], isComplete: false)
        guard case .libraryInUse = hit.blockingError(for: lib) else {
            Issue.record("命中实际子项应提示正在使用")
            return
        }
        #expect(incomplete.isInUse(lib))
    }

    @Test("写前日志损坏时禁止开始，原文件内容保持不变")
    func cannotStartWithoutJournal() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = try await fixture("Example")
        let bad = Data("broken".utf8)
        try bad.write(to: journalFile)
        let calls = Mutex(0)
        let store = store(
            CleanupCoordinator(perform: { _, _ in
                calls.withLock { $0 += 1 }
                return CleanupResult(movedToTrash: [], freedAllocatedSize: 0, errors: [])
            }))
        store.libraries = [record]
        let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        store.performConfirmedCleanup(CleanConfirmation(record: record, plan: plan))
        await store.cleanupTask?.value
        #expect(calls.withLock { $0 } == 0)
        #expect(!store.isCleaning)
        #expect(try Data(contentsOf: journalFile) == bad)
        #expect(record.preflightFailure != nil)
    }

    @Test("中途回执能重建历史，同一路径上轮完成不影响本轮，离线与换盘不销账")
    func recoveryByRunAndVolume() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = try await fixture("Example")
        let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        let journal = CleanupTransactionJournal(directory: dir)
        let history = CleanupHistoryStore(storageURL: historyFile)
        let old = try #require(await journal.begin(plans: [plan])?.first)
        let first = try #require(plan.entries.first)
        let moved = TrashedItem(originalURL: first.id, trashURL: dir.appendingPathComponent("moved"))
        try await journal.recordMove(runID: old.id, originalURL: first.id, item: moved, vaultID: nil)
        let loaded = try #require(await journal.load()?.runs.first)
        #expect(await history.recoverMoves([loaded]))
        #expect(await history.recoverMoves([loaded]))
        #expect(history.entries.count == 1)
        #expect(history.entries.first?.trashedItems.first?.trashURL == moved.trashURL)
        #expect(loaded.pending(history: history.entries.first)?.pendingCount == plan.entries.count - 1)
        let next = try #require(await journal.begin(plans: [plan])?.first)
        #expect(next.pending(history: history.entries.first)?.pendingCount == plan.entries.count)
        let offline = dir.appendingPathComponent("Offline", isDirectory: true)
        try FileManager.default.moveItem(at: record.url, to: offline)
        #expect(next.pending(history: nil)?.isAvailable == false)
        #expect(await journal.load()?.runs.count == 2)
        try FileManager.default.moveItem(at: offline, to: record.url)
        #expect(next.pending(history: nil)?.isAvailable == true)
        var swapped = next.volumes
        swapped[record.url.path] = "foreign"
        let wrong = CleanupRun(id: next.id, startedAt: Date(), plan: plan, volumes: swapped)
        #expect(wrong.pending(history: nil)?.isAvailable == false)
        await journal.finish(ids: [old.id])
        #expect(await journal.load()?.runs.map(\.id) == [next.id])
    }

    @Test("执行前离线或部分移动后离线均保留本轮，在同卷重连后只接管未完成项", arguments: [false, true])
    func offlineDuringExecution(partial: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = try await fixture("Disconnect")
        let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        let journal = CleanupTransactionJournal(directory: dir)
        let run = try #require(await journal.begin(plans: [plan])?.first)
        let history = CleanupHistoryStore(storageURL: historyFile)
        let offline = dir.appendingPathComponent("Offline", isDirectory: true)
        let first = try #require(plan.entries.first?.id)
        let coordinator = CleanupCoordinator(
            perform: { plan, _ in
                try FileManager.default.moveItem(at: plan.libraryURL, to: offline)
                if !partial { throw CleanupError.volumeOffline(plan.libraryURL) }
                return CleanupResult(movedToTrash: [first], freedAllocatedSize: 1, errors: [.volumeOffline(plan.libraryURL)])
            }, recordThroughput: { _, _, _ in })
        do {
            let result = try await coordinator.executeRecorded(
                run, journal: journal, history: history,
                record: record, snapshotEnabled: false, vaultEnabled: false)
            #expect(partial && result.errors.count == 1)
        } catch CleanupError.volumeOffline {
            #expect(!partial)
        }
        let saved = try #require(await journal.load()?.runs.first)
        #expect(saved.id == run.id)
        let entry = history.entries.first { $0.id == saved.id }
        let pending = try #require(saved.pending(history: entry))
        #expect(!pending.isAvailable)
        #expect(pending.pendingCount == plan.entries.count - (partial ? 1 : 0))
        try FileManager.default.moveItem(at: offline, to: record.url)
        #expect(saved.pending(history: entry)?.isAvailable == true)
        let resumed = try #require(await journal.begin(plans: [pending.plan], resuming: saved.id)?.first)
        #expect(await journal.load()?.runs.map(\.id) == [resumed.id])
    }

    @Test("历史无法写入时，不允许重试覆盖唯一的废纸篓回执")
    func failedHistoryBlocksResume() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = try await fixture("Receipt")
        let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        let journal = CleanupTransactionJournal(directory: dir)
        let run = try #require(await journal.begin(plans: [plan])?.first)
        let first = try #require(plan.entries.first?.id)
        let receipt = TrashedItem(originalURL: first, trashURL: dir.appendingPathComponent("saved"))
        try await journal.recordMove(runID: run.id, originalURL: first, item: receipt, vaultID: nil)
        let history = CleanupHistoryStore(storageURL: historyFile)
        await history.waitForLoad()
        try FileManager.default.createDirectory(at: historyFile, withIntermediateDirectories: false)
        let saved = try #require(await journal.load()?.runs.first)
        #expect(await !history.recoverMoves([saved]))
        let pending = try #require(saved.pending(history: history.entries.first, historyReady: false))
        #expect(!pending.isAvailable)
        #expect(await journal.begin(plans: [pending.plan], resuming: saved.id) == nil)
        #expect(await journal.load()?.runs.first?.files.first?.trashURL == receipt.trashURL)
        try FileManager.default.removeItem(at: historyFile)
        #expect(await history.recoverMoves([saved]))
        #expect(await journal.acknowledge([saved.id: [first]]))
        #expect(await journal.begin(plans: [pending.plan], resuming: saved.id)?.count == 1)
    }

    @Test("历史写入失败时恢复日志仍在，不提交完成")
    func historyFailureRetainsRun() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = try await fixture("Example")
        let plan = try CleanupPlan(scanResult: #require(record.scanResult), categories: [.renderFiles])
        let journal = CleanupTransactionJournal(directory: dir)
        let run = try #require(await journal.begin(plans: [plan])?.first)
        let history = CleanupHistoryStore(storageURL: historyFile)
        await history.waitForLoad()
        try FileManager.default.createDirectory(at: historyFile, withIntermediateDirectories: false)
        let coordinator = CleanupCoordinator(
            perform: { _, _ in
                CleanupResult(movedToTrash: [], freedAllocatedSize: 0, errors: [])
            }, recordThroughput: { _, _, _ in })
        let result = try await coordinator.executeRecorded(
            run, journal: journal, history: history,
            record: record, snapshotEnabled: false, vaultEnabled: false)
        #expect(result.hasRecoveryFailure)
        #expect(await journal.load()?.runs.first?.id == run.id)
    }
}
