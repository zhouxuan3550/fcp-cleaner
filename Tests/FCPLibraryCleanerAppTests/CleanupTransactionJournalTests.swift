// [INPUT]: 临时事务日志与清理计划。
// [OUTPUT]: 覆盖独立轮次提交与日志兼容。
// [POS]: App 清理恢复回归。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerApp
@testable import FCPLibraryCleanerCore

@MainActor
struct CleanupTransactionJournalTests {
    @Test("journal round-trips the confirmed plans and clears atomically")

    func saveLoadClear() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-journal-\(UUID().uuidString)", isDirectory: true)
        let journal = CleanupTransactionJournal(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        await #expect(journal.load() == nil)

        let libraryURL = URL(fileURLWithPath: "/Volumes/RAID/项目.fcpbundle")

        let plan = try makePlan(libraryURL: libraryURL)

        let startedAt = Date(timeIntervalSinceReferenceDate: 700_000_000)

        await journal.save(CleanupTransaction(startedAt: startedAt, plans: [plan]))

        let loaded = await journal.load()
        #expect(loaded?.startedAt == startedAt)
        #expect(loaded?.plans.count == 1)
        #expect(loaded?.plans.first?.libraryURL == libraryURL)
        #expect(loaded?.plans.first?.spaceToFree == 50)

        await journal.finish(ids: Set(loaded?.runs.map(\.id) ?? []))
        await #expect(journal.load() == nil)
    }

    @Test("finishing one recovered library preserves the other interrupted plans")

    func finishOnePlanPreservesOthers() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-journal-multi-\(UUID().uuidString)", isDirectory: true)
        let journal = CleanupTransactionJournal(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firstURL = URL(fileURLWithPath: "/Volumes/RAID/第一库.fcpbundle")

        let secondURL = URL(fileURLWithPath: "/Volumes/RAID/第二库.fcpbundle")
        let runs = await journal.begin(plans: [try makePlan(libraryURL: firstURL), try makePlan(libraryURL: secondURL)])
        let started = try #require(runs)
        try #require(started.count == 2)

        await journal.finish(ids: [started[0].id])
        await #expect(journal.load()?.plans.map(\.libraryURL) == [secondURL])

        await journal.finish(ids: [started[1].id])
        await #expect(journal.load() == nil)
    }

    private func makePlan(libraryURL: URL) throws -> CleanupPlan {
        let snapshot = CoreDataSnapshot(
            url: libraryURL.appendingPathComponent("CurrentVersion.flexolibrary"),
            size: 10,
            modificationTime: 1
        )

        let result = LibraryScanResult(
            libraryURL: libraryURL,
            totalAllocatedSize: 50,
            totalLogicalSize: 50,
            coreDataSnapshots: [snapshot],
            cacheItems: [
                CacheItem(
                    url: libraryURL.appendingPathComponent("Render Files"),
                    category: .renderFiles,
                    allocatedSize: 50,
                    logicalSize: 50,
                    confidence: .confirmed,
                    ruleID: "test.renderFiles",
                    storage: .library,
                    fingerprint: FileFingerprint(allocatedSize: 50, logicalSize: 50, entryCount: 1, contentsSignature: 3)
                )
            ],
            observedCacheItems: [],
            protectedItems: [],
            issues: []
        )
        return try CleanupPlan(scanResult: result, categories: Set(CacheCategory.cleanableCases))
    }
}
