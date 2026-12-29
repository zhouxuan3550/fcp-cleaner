// [INPUT]: 临时隔离舱、清理历史及模式设置。
// [OUTPUT]: 验证清退闭环与模式切换。
// [POS]: App 隔离舱回归。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

/// WP-1/WP-2：隔离舱关联解除的持久化红线 + 低价值缓存模式切换即时重扫。
@MainActor
struct VaultClosureAndModeSwitchTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func makeLibrary() throws -> URL {
        let library = base.appendingPathComponent("ModeLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")
        try FileManager.default.createDirectory(at: event, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        return library
    }

    private func makeRecord(url: URL) -> LibraryRecord {
        let record = LibraryRecord(url: url)
        record.scanResult = LibraryScanResult(
            libraryURL: url, totalAllocatedSize: 1, totalLogicalSize: 1,
            coreDataSnapshots: [], cacheItems: [],
            observedCacheItems: [], protectedItems: [], issues: [])
        return record
    }

    @Test("WP-2: 运行期切换低价值模式——清空批量勾选并对已扫描库重扫")

    func modeSwitchClearsBatchAndRescans() throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = LibraryStore()

        let original = store.lowValueCacheSplitEnabled
        let record = makeRecord(url: library)
        store.libraries = [record]
        store.batchSelectedIDs = [record.id]

        store.lowValueCacheSplitEnabled = !original
        defer {
            record.scanControl?.cancel()
            store.isCleaning = true  // 复位开关时不再触发一轮重扫
            store.lowValueCacheSplitEnabled = original
            store.isCleaning = false
        }
        #expect(store.batchSelectedIDs.isEmpty)
        #expect(record.isScanning || record.isQueued)
    }

    @Test("WP-2: 清理/预检进行中切换模式不触发重扫、不清空勾选")

    func modeSwitchDeferredWhileCleaning() throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let store = LibraryStore()

        let original = store.lowValueCacheSplitEnabled
        let record = makeRecord(url: library)
        store.libraries = [record]
        store.batchSelectedIDs = [record.id]
        store.isCleaning = true
        defer {
            store.lowValueCacheSplitEnabled = original
            store.isCleaning = false
        }

        store.lowValueCacheSplitEnabled = !original
        #expect(store.batchSelectedIDs == [record.id])
        #expect(!record.isScanning && !record.isQueued)
    }

    @Test("WP-1: clearVaultAssociations 置 nil 后必须落盘（重启不复活）")

    func clearVaultAssociationsPersists() async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let storageURL = base.appendingPathComponent("History.json")

        let vaultID = UUID()

        let entries = [
            CleanupHistoryEntry(
                id: UUID(), date: Date(), libraryName: "A",
                libraryURL: URL(fileURLWithPath: "/tmp/a.fcpbundle"),
                freedSize: 10, itemCount: 1, categories: [.renderFiles],
                errorMessages: [], trashedItems: [], vaultID: vaultID),
            CleanupHistoryEntry(
                id: UUID(), date: Date().addingTimeInterval(-60), libraryName: "B",
                libraryURL: URL(fileURLWithPath: "/tmp/b.fcpbundle"),
                freedSize: 0, itemCount: 0, categories: [],
                errorMessages: [], trashedItems: []),
        ]
        try JSONEncoder().encode(entries).write(to: storageURL)

        let store = CleanupHistoryStore(storageURL: storageURL)
        // 历史在后台 actor 上加载：init 返回时档案尚未就位，等它加载完成。
        #expect(!store.isLoaded)
        await store.waitForLoad()
        #expect(store.isLoaded)
        #expect(store.entries.count == 2)
        store.clearVaultAssociations([vaultID])
        #expect(store.entries.allSatisfy { $0.vaultID == nil })

        // persist() 走串行异步队列：轮询等待落盘完成。
        var persisted: [CleanupHistoryEntry]?
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let data = try? Data(contentsOf: storageURL),
                let decoded = try? JSONDecoder().decode([CleanupHistoryEntry].self, from: data),
                decoded.count == 2, decoded.allSatisfy({ $0.vaultID == nil })
            {
                persisted = decoded
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(persisted != nil, "vaultID=nil 未持久化")
        // 重新加载（模拟重启）后关联仍为 nil
        let reloaded = CleanupHistoryStore(storageURL: storageURL)
        await reloaded.waitForLoad()
        #expect(reloaded.entries.allSatisfy { $0.vaultID == nil })
    }
}
