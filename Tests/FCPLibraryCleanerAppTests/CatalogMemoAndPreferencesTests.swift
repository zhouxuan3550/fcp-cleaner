// [INPUT]: AppPreferencesStore、CleanupWorkflowState、CatalogFilterMemo 与隔离构造的 LibraryStore。
// [OUTPUT]: 验证 P4-6.1 偏好隔离、清理状态转发与派生列表/计数 memoization 精确失效。
// [POS]: App 层状态机架构测试；无需访问真实资源库或全局 UserDefaults。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct CatalogMemoAndPreferencesTests {
    @Test("AppPreferencesStore isolates persistence to injected UserDefaults with sane defaults")
    func preferencesIsolationAndDefaults() throws {
        let suiteName = "fcpc-prefs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = AppPreferencesStore(defaults: defaults)
        #expect(prefs.lowSpaceWarningGB == 100)
        #expect(prefs.vaultRetentionDays == 3)
        #expect(prefs.appearanceMode == .dark)
        #expect(prefs.notificationsEnabled)
        #expect(prefs.cleanupSnapshotsEnabled)
        #expect(!prefs.lowValueCacheSplitEnabled)

        prefs.lowSpaceWarningGB = 250
        prefs.vaultRetentionDays = 7
        prefs.librarySort = .name
        prefs.ignoredLibraryDirectories = ["/Volumes/Archive"]

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.lowSpaceWarningGB == 250)
        #expect(reloaded.vaultRetentionDays == 7)
        #expect(reloaded.librarySort == .name)
        #expect(reloaded.ignoredLibraryDirectories == ["/Volumes/Archive"])
    }

    @Test("CatalogFilterMemo avoids redundant sorts on repeated reads and invalidates immediately on change")
    func catalogMemoHitsAndInvalidates() throws {
        let suiteName = "fcpc-memo-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-memo-state-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: stateDir)
        }

        let store = LibraryStore(
            preferences: AppPreferencesStore(defaults: defaults),
            bookmarks: SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults),
            restoreOnInit: false
        )
        let r1 = LibraryRecord(url: URL(fileURLWithPath: "/tmp/Alpha.fcpbundle"))
        r1.lastKnownCleanableSize = 500 * 1_024 * 1_024
        let r2 = LibraryRecord(url: URL(fileURLWithPath: "/tmp/Beta.fcpbundle"))
        r2.lastKnownCleanableSize = 800 * 1_024 * 1_024
        store.libraries = [r1, r2]

        // 连续 5 次读取 filteredLibraries 与 countsByFilter：只应各计算 1 次。
        for _ in 0..<5 {
            let list = store.filteredLibraries
            #expect(list.map(\.displayName) == ["Beta", "Alpha"])
            #expect(store.countsByFilter[.waiting] == 2)
        }
        #expect(store.catalogMemo.filterComputeCount == 1)
        #expect(store.catalogMemo.countsComputeCount == 1)

        // 修改搜索词后立刻失效重算。
        store.searchText = "Alp"
        #expect(store.filteredLibraries.map(\.displayName) == ["Alpha"])
        #expect(store.catalogMemo.filterComputeCount == 2)

        // 修改条目大小后立刻失效重算（零脏缓存风险）。
        store.searchText = ""
        r1.lastKnownCleanableSize = 1_200 * 1_024 * 1_024
        #expect(store.filteredLibraries.map(\.displayName) == ["Alpha", "Beta"])
        #expect(store.catalogMemo.filterComputeCount == 3)
    }

    @Test("inactivityCutoff caches within 60 seconds based on computedAt instead of cutoff date")
    func inactivityCutoffCacheHitsWithinWindow() {
        let memo = CatalogFilterMemo()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let first = memo.inactivityCutoff(for: .days30, now: t0)
        let second = memo.inactivityCutoff(for: .days30, now: t0.addingTimeInterval(30))
        let third = memo.inactivityCutoff(for: .days30, now: t0.addingTimeInterval(61))

        #expect(first != nil)
        #expect(first == second)
        #expect(third != first)
    }

    @Test("LibraryStore forwards CleanupWorkflowState mutations symmetrically")
    func cleanupWorkflowStateForwarding() throws {
        let suiteName = "fcpc-wf-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-wf-state-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: stateDir)
        }
        let store = LibraryStore(
            preferences: AppPreferencesStore(defaults: defaults),
            bookmarks: SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults),
            restoreOnInit: false
        )
        store.isCleaning = true
        store.singleCleanupCompleted = 2
        store.singleCleanupTotal = 5
        #expect(store.cleanupState.isCleaning)
        #expect(store.cleanupState.singleCleanupCompleted == 2)
        #expect(store.cleanupState.singleCleanupTotal == 5)
    }
}
