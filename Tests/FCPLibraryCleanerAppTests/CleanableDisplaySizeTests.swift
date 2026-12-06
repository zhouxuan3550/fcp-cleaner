// [INPUT]: LibraryRecord 的扫描结果、清理落账与 Store 的口径入口。
// [OUTPUT]: 「可清理」唯一派生属性的回归断言（侧栏/chip/详情同源）。
// [POS]: App 口径收敛测试；不访问真实 FCP 资源库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import Foundation
import Testing
import FCPLibraryCleanerCore
@testable import FCPLibraryCleanerApp

@MainActor
struct CleanableDisplaySizeTests {
    private func makeScannedRecord() -> LibraryRecord {
        let url = URL(fileURLWithPath: "/tmp/display-size.fcpbundle")
        let database = CoreDataSnapshot(url: url.appendingPathComponent("CurrentVersion.flexolibrary"), size: 1, modificationTime: 0)
        let fingerprint = FileFingerprint(allocatedSize: 100, logicalSize: 100, entryCount: 1, contentsSignature: 1)
        let confirmed = CacheItem(url: url.appendingPathComponent("Render Files"), category: .renderFiles,
                                  allocatedSize: 500, logicalSize: 500, confidence: .confirmed,
                                  ruleID: "library.render-files", fingerprint: fingerprint)
        let likely = CacheItem(url: url.appendingPathComponent("Unknown Cache"), category: .otherCache,
                               allocatedSize: 900, logicalSize: 900, confidence: .likely,
                               ruleID: "test.likely", fingerprint: fingerprint)
        let result = LibraryScanResult(libraryURL: url, totalAllocatedSize: 1400, totalLogicalSize: 1400,
                                       coreDataSnapshots: [database], cacheItems: [confirmed, likely],
                                       observedCacheItems: [], protectedItems: [], issues: [])
        let record = LibraryRecord(url: url)
        record.scanResult = result
        return record
    }

    @Test("展示口径只统计 confirmed 候选，与 confirmedCleanableSize 同源")
    func confirmedOnly() {
        let record = makeScannedRecord()
        #expect(record.spaceToFree == 500)
        #expect(record.cleanableDisplaySize == 500)
        #expect(record.cleanableDisplaySize == record.scanResult?.confirmedCleanableSize)
    }

    @Test("清理落账后侧栏/chip/详情三个口径入口一致扣减")
    func deltaKeepsAllEntryPointsConsistent() {
        let store = LibraryStore()
        let record = makeScannedRecord()
        store.applyImmediateCleanupDelta(record, freed: 200)
        #expect(record.cleanableDisplaySize == 300)
        #expect(store.knownCleanableSize(for: record) == 300)
        #expect(store.effectiveCleanableSize(for: record) == 300)
    }

    @Test("实时事件失效后回退持久值，不重复扣 penalty")
    func fallbackAfterInvalidationDoesNotDoubleSubtract() {
        let store = LibraryStore()
        let record = makeScannedRecord()
        store.applyImmediateCleanupDelta(record, freed: 200)
        record.scanResult = nil
        #expect(record.lastKnownCleanableSize == 300)
        #expect(record.cleanableDisplaySize == 300)
        #expect(store.knownCleanableSize(for: record) == 300)
    }

    @Test("无扫描且无持久值时为零")
    func bareRecordIsZero() {
        let record = LibraryRecord(url: URL(fileURLWithPath: "/tmp/never-scanned-display.fcpbundle"))
        #expect(record.cleanableDisplaySize == 0)
    }
}