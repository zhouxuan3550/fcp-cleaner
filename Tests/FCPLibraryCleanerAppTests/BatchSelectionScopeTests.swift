// [INPUT]: 临时目录下的模拟扫描结果、筛选条件与清理状态。
// [OUTPUT]: 批量勾选范围、可清理门槛与操作冻结的回归断言。
// [POS]: App 层选择状态测试，不启动扫描或清理。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct BatchSelectionScopeTests {
    private func withSample(_ check: (LibraryStore, LibraryRecord, LibraryRecord) -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "BatchSelectionScopeTests.\(root.lastPathComponent)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(
            preferences: AppPreferencesStore(defaults: defaults),
            bookmarks: SecurityScopedBookmarkManager(stateDirectory: root, legacyDefaults: defaults),
            restoreOnInit: false
        )
        // 主线程首次让出前将历史标为已加载，跳过默认档案与中断日志恢复。
        store.cleanupHistory.overrideEntriesForTesting([], storageURL: root.appendingPathComponent("History.json"))

        func record(_ name: String, size: Int64) throws -> LibraryRecord {
            let volume = root.appendingPathComponent(name, isDirectory: true)
            let url = volume.appendingPathComponent("\(name).fcpbundle", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let record = LibraryRecord(url: url)
            record.applyVolumeMetadata(VolumeMetadata(volumeURL: volume, volumeName: name, volumeID: name, lastActivity: nil))
            let item = CacheItem(
                url: url.appendingPathComponent("Render Files"), category: .renderFiles,
                allocatedSize: size, logicalSize: size, confidence: .confirmed,
                ruleID: "library.render-files",
                fingerprint: FileFingerprint(allocatedSize: size, logicalSize: size, entryCount: 1, contentsSignature: 1))
            record.scanResult = LibraryScanResult(
                libraryURL: url, totalAllocatedSize: size, totalLogicalSize: size,
                coreDataSnapshots: [], cacheItems: [item], observedCacheItems: [], protectedItems: [], issues: [])
            return record
        }

        let first = try record("Alpha", size: LibraryStore.minimumCleanableSize)
        let second = try record("Beta", size: LibraryStore.minimumCleanableSize * 2)
        store.libraries = [first, second]
        check(store, first, second)
    }

    @Test("全选仅作用于当前列表，搜索、分组、时间和磁盘筛选保留跨列表勾选")
    func filtersPreserveSelection() throws {
        try withSample { store, first, second in
            first.lastActivity = .distantPast
            second.lastActivity = .now
            let total = first.cleanableDisplaySize + second.cleanableDisplaySize
            store.toggleSelectAllCleanableLibraries()
            store.searchText = first.displayName
            #expect(store.selectedBatchRecords.map(\.id) == [first.id, second.id])
            #expect(store.selectedBatchSpace == total)
            #expect(store.areAllCleanableLibrariesSelected)
            store.toggleSelectAllCleanableLibraries()
            #expect(store.batchSelectedIDs == [second.id])
            #expect(store.selectedBatchRecords.map(\.id) == [second.id])
            #expect(store.selectedBatchSpace == second.cleanableDisplaySize)
            store.toggleSelectAllCleanableLibraries()
            store.searchText = ""
            store.setFilter(.scanning)
            #expect(store.filteredLibraries.isEmpty)
            #expect(store.selectedBatchSpace == total)
            store.setFilter(.waiting)
            store.setInactivityFilter(.days30)
            #expect(store.filteredLibraries.map(\.id) == [first.id])
            #expect(store.selectedBatchSpace == total)
            store.setInactivityFilter(.all)
            store.selectVolume(second.volumeURL)
            #expect(store.filteredLibraries.map(\.id) == [second.id])
            #expect(store.selectedBatchSpace == total)
        }
    }

    @Test("排队重扫保留旧结果时仍拒绝单选、全选与已选汇总")
    func queuedResultIsIneligible() throws {
        try withSample { store, first, second in
            store.scanQueue.enqueue(first, preserveLastCleanup: false, force: true)
            store.setFilter(.scanning)
            #expect(store.selectedLibrary?.id == first.id)
            #expect(!store.canCleanRecord(first))
            #expect(!store.canToggleSelectedLibraryInBatch)
            #expect(store.batchCleanableLibraries.isEmpty)
            store.toggleBatchSelection(first)
            #expect(store.batchSelectedIDs.isEmpty)
            store.batchSelectedIDs = [second.id]
            store.toggleSelectAllCleanableLibraries()
            #expect(store.batchSelectedIDs == [second.id])
            store.batchSelectedIDs = [first.id, second.id]
            #expect(store.selectedBatchRecords.map(\.id) == [second.id])
            #expect(store.selectedBatchSpace == second.cleanableDisplaySize)
        }
    }

    @Test("预检、单库执行和批量执行期间不能增减勾选或全选")
    func busySelectionIsFrozen() throws {
        try withSample { store, first, second in
            for flag in [\LibraryStore.isPreflighting, \.isCleaning, \.isBatchCleaning] {
                store[keyPath: flag] = true
                store.batchSelectedIDs = [first.id]
                #expect(store.isBatchSelectionLocked)
                #expect(store.canCleanRecord(first))
                #expect(store.selectedBatchRecords.map(\.id) == [first.id])
                store.toggleBatchSelection(first)
                #expect(store.batchSelectedIDs == [first.id])
                store.toggleBatchSelection(second)
                #expect(store.batchSelectedIDs == [first.id])
                store.toggleSelectAllCleanableLibraries()
                #expect(store.batchSelectedIDs == [first.id])
                store.clearBatchSelection()
                #expect(store.batchSelectedIDs == [first.id])
                store.selectVolume(second.volumeURL)
                store.setInactivityFilter(.days90)
                #expect(store.batchSelectedIDs == [first.id])
                store[keyPath: flag] = false
            }
            store.clearBatchSelection()
            #expect(store.batchSelectedIDs.isEmpty)
        }
    }

    @Test("门槛按扣减后体积判断，扫描中、仅有估算和已移除记录不参与汇总")
    func eligibilityTracksCurrentRecordState() throws {
        try withSample { store, first, second in
            store.batchSelectedIDs = [first.id, second.id, UUID()]
            #expect(store.canCleanRecord(first))
            first.pendingFreedSize = 1
            #expect(!store.canCleanRecord(first))
            second.isScanning = true
            #expect(!store.canCleanRecord(second))
            #expect(store.selectedBatchRecords.isEmpty)
            second.isScanning = false
            second.lastKnownCleanableSize = second.cleanableDisplaySize
            second.scanResult = nil
            #expect(!store.canCleanRecord(second))
            #expect(store.selectedBatchSpace == 0)
            first.pendingFreedSize = 0
            #expect(store.selectedBatchRecords.map(\.id) == [first.id])
            store.libraries.removeAll()
            #expect(store.selectedBatchRecords.isEmpty)
        }
    }

    @Test("批量执行时即使勾选与列表已经清空，操作条仍可取消任务")
    func cancellationSurvivesSelectionChanges() throws {
        try withSample { store, first, _ in
            store.toggleBatchSelection(first)
            #expect(store.showsBatchActionBar)
            store.isCleaning = true
            store.isBatchCleaning = true
            store.lowValueCacheSplitEnabled.toggle()
            #expect(store.batchSelectedIDs == [first.id])
            #expect(!store.isScanPending)
            first.pendingFreedSize = first.cleanableDisplaySize
            store.batchSelectedIDs.removeAll()
            store.libraries.removeAll()
            #expect(store.selectedBatchRecords.isEmpty)
            #expect(store.showsBatchActionBar)
            let task = Task<Void, Never> {}
            store.cleanupTask = task
            store.cancelCleanup()
            #expect(task.isCancelled)
            store.isBatchCleaning = false
            store.isCleaning = false
            #expect(!store.showsBatchActionBar)
        }
    }
}
