// [INPUT]: CleanupPlan、Event 修改时间表与 EventAgePreset。
// [OUTPUT]: 验证 P3-5.3 按活跃期智能 Event 预选（只缩不扩、保护热剪辑 Event 与共享缓存）。
// [POS]: App 确认弹窗预选策略单元测试。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

struct SmartEventPreselectionTests {
    private func makeItem(url: URL, ruleID: String) -> CacheItem {
        CacheItem(
            url: url,
            category: .renderFiles,
            allocatedSize: 1000,
            logicalSize: 1000,
            confidence: .confirmed,
            ruleID: ruleID,
            storage: .library,
            fingerprint: FileFingerprint(allocatedSize: 1000, logicalSize: 1000, entryCount: 1, contentsSignature: 1)
        )
    }

    @Test("olderThan7Days and olderThan30Days exclude recently modified Events and shared folders")
    func smartAgePreselectionFiltersCorrectly() throws {
        let lib = URL(fileURLWithPath: "/tmp/Smart.fcpbundle", isDirectory: true)
        let activeRender = lib.appendingPathComponent("ActiveEvent/Render Files", isDirectory: true)
        let midRender = lib.appendingPathComponent("MidEvent/Render Files", isDirectory: true)
        let oldRender = lib.appendingPathComponent("OldEvent/Render Files", isDirectory: true)
        let sharedRender = lib.appendingPathComponent("Shared Render Files", isDirectory: true)

        let scan = LibraryScanResult(
            libraryURL: lib,
            totalAllocatedSize: 4000,
            totalLogicalSize: 4000,
            coreDataSnapshots: [
                CoreDataSnapshot(
                    url: lib.appendingPathComponent(FCPStructureRules.libraryDatabaseName),
                    size: 16,
                    modificationTime: 1_800_000_000
                )
            ],
            cacheItems: [
                makeItem(url: activeRender, ruleID: "event.render-files"),
                makeItem(url: midRender, ruleID: "event.render-files"),
                makeItem(url: oldRender, ruleID: "event.render-files"),
                makeItem(url: sharedRender, ruleID: "library.shared-render-files"),
            ],
            observedCacheItems: [],
            protectedItems: [],
            issues: []
        )
        let plan = try CleanupPlan(scanResult: scan, categories: Set(CacheCategory.cleanableCases))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dates: [String: Date] = [
            "ActiveEvent": now.addingTimeInterval(-2 * 86_400),
            "MidEvent": now.addingTimeInterval(-15 * 86_400),
            "OldEvent": now.addingTimeInterval(-45 * 86_400),
        ]

        let all = CleanupPreview.includedURLs(for: plan, eventModifiedDates: dates, preset: .all, now: now)
        #expect(all.count == 4)

        let older7 = CleanupPreview.includedURLs(for: plan, eventModifiedDates: dates, preset: .olderThan7Days, now: now)
        #expect(older7 == [midRender, oldRender])

        let older30 = CleanupPreview.includedURLs(for: plan, eventModifiedDates: dates, preset: .olderThan30Days, now: now)
        #expect(older30 == [oldRender])
    }
}
