// [INPUT]: CleanupHistoryStore 的孤儿批次检测 / 批量释放、LibraryStore 的感知与释放动作。
// [OUTPUT]: P0-2.3 行为验证：废纸篓清空 → 识别孤儿；废纸篓还在 → 不误报；释放后 vaultID 解除。
// [POS]: App 测试；临时目录内构造历史档案与废纸篓样本。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct OrphanVaultTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-orphan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func entry(name: String, vaultID: UUID?, trashURL: URL?) -> CleanupHistoryEntry {
        var entry = CleanupHistoryEntry(
            id: UUID(), date: Date(), libraryName: name,
            libraryURL: URL(fileURLWithPath: "/tmp/\(name).fcpbundle"),
            freedSize: 4_000, itemCount: 1, categories: [.renderFiles], errorMessages: [],
            trashedItems: [], vaultID: vaultID)
        if let trashURL {
            entry.trashedItems = [
                CleanupHistoryFile(originalURL: entry.libraryURL.appendingPathComponent("Render Files"), trashURL: trashURL)
            ]
        }
        return entry
    }

    @Test("废纸篓文件已清空的批次被识别为孤儿；文件还在的批次不误报")
    func detectsOrphansOnlyWhenTrashEmptied() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("History.json")
        let goneTrash = directory.appendingPathComponent("gone-item", isDirectory: true)
        let liveTrash = directory.appendingPathComponent("live-item", isDirectory: true)
        try FileManager.default.createDirectory(at: liveTrash, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: liveTrash.appendingPathComponent("f"))

        let entries = [
            entry(name: "孤儿", vaultID: UUID(), trashURL: goneTrash),
            entry(name: "在册", vaultID: UUID(), trashURL: liveTrash),
            entry(name: "无舱", vaultID: nil, trashURL: goneTrash),
        ]
        try JSONEncoder().encode(entries).write(to: storageURL)

        let store = CleanupHistoryStore(storageURL: storageURL)
        await store.waitForLoad()
        let orphans = await store.orphanedVaultEntries()
        #expect(orphans.map(\.libraryName) == ["孤儿"], "只有「废纸篓空 + 有 vaultID」算孤儿，实际 \(orphans.map(\.libraryName))")
    }

    @Test("释放孤儿批次：vaultID 解除并落盘，返回释放估算；再次检测为空")
    func releaseClearsAssociations() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("History.json")
        let orphan = entry(name: "孤儿", vaultID: UUID(), trashURL: directory.appendingPathComponent("gone", isDirectory: true))
        try JSONEncoder().encode([orphan]).write(to: storageURL)

        let store = CleanupHistoryStore(storageURL: storageURL)
        await store.waitForLoad()
        #expect(await store.orphanedVaultEntries().count == 1)

        let freed = await store.releaseOrphanedVaults([orphan])
        #expect(freed == orphan.freedSize)
        #expect(store.entries.first { $0.id == orphan.id }?.vaultID == nil)
        #expect(await store.orphanedVaultEntries().isEmpty)
        // 落盘：重新加载后关联仍为 nil。
        #expect(await store.persistImmediately())
        let reloaded = CleanupHistoryStore(storageURL: storageURL)
        await reloaded.waitForLoad()
        #expect(reloaded.entries.first { $0.id == orphan.id }?.vaultID == nil)
    }

    @Test("store 感知刷新：废纸篓清空后孤儿条目出现在列表，释放动作走完整链路")
    func storeLevelRefreshAndRelease() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("History.json")
        let trashURL = directory.appendingPathComponent("item", isDirectory: true)
        try FileManager.default.createDirectory(at: trashURL, withIntermediateDirectories: true)
        let orphan = entry(name: "孤儿", vaultID: UUID(), trashURL: trashURL)
        try JSONEncoder().encode([orphan]).write(to: storageURL)

        let store = LibraryStore()
        store.cleanupHistory.overrideEntriesForTesting([orphan], storageURL: storageURL)
        // 废纸篓文件还在：不算孤儿。
        await store.refreshOrphanedVaultEntries()
        #expect(store.orphanedVaultEntries.isEmpty)
        // 用户清空废纸篓：识别为孤儿。
        try FileManager.default.removeItem(at: trashURL)
        await store.refreshOrphanedVaultEntries()
        #expect(store.orphanedVaultEntries.map(\.id) == [orphan.id])
        // 释放：关联解除、列表清空、弹出通知。
        await store.releaseOrphanedVaults()
        #expect(store.orphanedVaultEntries.isEmpty)
        #expect(store.cleanupNotice != nil)
        #expect(store.cleanupNotice?.customSummary?.isEmpty == false)
    }
}
