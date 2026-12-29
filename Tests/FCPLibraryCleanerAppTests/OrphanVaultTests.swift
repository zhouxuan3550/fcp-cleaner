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
    private struct Fixture {
        let base: URL
        let library: URL
        let root: URL
        let trash: URL
        let history: URL
        let batch: VaultRecord
        let entry: CleanupHistoryEntry
        let access: HistoryVaultAccess

        init() async throws {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let vault = dir.appendingPathComponent("vault", isDirectory: true)
            let bin = dir.appendingPathComponent("trash", isDirectory: true)
            let lib = dir.appendingPathComponent("Example.fcpbundle", isDirectory: true)
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            for name in ["A", "B"] {
                let event = lib.appendingPathComponent(name, isDirectory: true)
                let render = event.appendingPathComponent("Render Files", isDirectory: true)
                try fm.createDirectory(at: render, withIntermediateDirectories: true)
                try Data("db".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
                try Data(repeating: 7, count: 4096).write(to: render.appendingPathComponent("media"))
            }
            try Data("db".utf8).write(to: lib.appendingPathComponent("CurrentVersion.flexolibrary"))
            let result = try await LibraryScanner().scan(libraryURL: lib)
            let plan = try CleanupPlan(scanResult: result, categories: [.renderFiles])
            let created = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vault)
            let record = try #require(created)
            try #require(record.entries.count == 2)
            let run = CleanupRun.capture(plan, startedAt: Date())
            var files: [CleanupHistoryFile] = []
            for original in plan.entries.map(\.id) {
                let destination = bin.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try fm.moveItem(at: original, to: destination)
                files.append(
                    CleanupHistoryFile(
                        originalURL: original, trashURL: destination,
                        snapshot: try TrashItemSnapshot.capture(at: destination)))
            }
            base = dir
            library = lib
            root = vault
            trash = bin
            history = dir.appendingPathComponent("History.json")
            batch = record
            entry = CleanupHistoryEntry(
                id: run.id, date: Date(), libraryName: "Example", libraryURL: lib,
                freedSize: plan.spaceToFree, itemCount: files.count, categories: [.renderFiles], errorMessages: [],
                trashedItems: files, vaultID: record.id, volumes: run.volumes)
            access = HistoryVaultAccess(root: { _ in vault }, trash: { _ in bin })
            try JSONEncoder().encode([entry]).write(to: history)
        }

        func empty() throws {
            for item in entry.trashedItems { try FileManager.default.removeItem(at: item.trashURL) }
        }
    }

    @Test("只有原卷和批次均可核实且所有废纸篓条目确实不存在才可释放")
    func detectsOrphansOnlyWhenTrashEmptied() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let store = CleanupHistoryStore(storageURL: f.history, vaultAccess: f.access)
        await store.waitForLoad()
        #expect(await store.orphanedVaultEntries().isEmpty)
        try f.empty()
        #expect(await store.orphanedVaultEntries().map(\.id) == [f.entry.id])
        #expect(store.orphanCloneSizes[f.entry.id] == f.batch.estimatedBytes)
        var swapped = f.entry
        swapped.volumes?[f.entry.trashedItems[0].originalURL.path] = "different-volume"
        #expect(f.access.orphanSize(swapped) == nil)
        try FileManager.default.removeItem(at: f.trash)
        #expect(await store.orphanedVaultEntries().isEmpty)
        #expect(await store.releaseOrphanedVaults([f.entry]) == 0)
        #expect(store.entries.first?.vaultID == f.batch.id)
        #expect(VaultManager.loadRecord(id: f.batch.id, in: f.root) != nil)
    }

    @Test("实际释放后才解除并落盘，失败保留关联")
    func releaseClearsAssociations() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        try f.empty()
        let store = CleanupHistoryStore(storageURL: f.history, vaultAccess: f.access)
        await store.waitForLoad()
        let freed = await store.releaseOrphanedVaults([f.entry])
        #expect(freed == f.entry.freedSize)
        #expect(VaultManager.loadRecord(id: f.batch.id, in: f.root) == nil)
        let reloaded = CleanupHistoryStore(storageURL: f.history, vaultAccess: f.access)
        await reloaded.waitForLoad()
        #expect(reloaded.entries.count == 1)
        #expect(reloaded.entries.first?.vaultID == nil)
    }

    @Test("部分清空只处理已验证项目，余下副本可在重启后完整还原")
    func partialPurgeKeepsRemainingClones() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let survivor = f.entry.trashedItems[1]
        try Data("changed".utf8).write(to: survivor.trashURL.appendingPathComponent("new"))
        let outcome = TrashPurgeService.purge(f.entry.trashedItems, trashRoot: { _ in f.trash })
        try #require(outcome.removed == [f.entry.trashedItems[0]] && outcome.failedCount == 1)
        #expect(!f.access.removeAfterPurge(f.entry, outcome: outcome))
        let batch = try #require(VaultManager.loadRecord(id: f.batch.id, in: f.root))
        let restored = VaultManager.restoreSnapshot(batch, allowedOriginalURLs: [survivor.originalURL])
        #expect(restored.restored == [survivor.originalURL])
        #expect(!FileManager.default.fileExists(atPath: f.entry.trashedItems[0].originalURL.path))
    }

    @Test("所有条目明确清空后可释放整批")
    func fullPurgeReleasesBatch() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let outcome = TrashPurgeService.purge(f.entry.trashedItems, trashRoot: { _ in f.trash })
        #expect(f.access.removeAfterPurge(f.entry, outcome: outcome))
        #expect(VaultManager.loadRecord(id: f.batch.id, in: f.root) == nil)
    }

    @Test("清空后刷新孤儿提示并显式释放")
    func storeLevelRefreshAndRelease() async throws {
        let f = try await Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let history = CleanupHistoryStore(storageURL: f.history, vaultAccess: f.access)
        await history.waitForLoad()
        let store = LibraryStore(restoreOnInit: false, cleanupHistory: history)
        await store.refreshOrphanedVaultEntries()
        #expect(store.orphanedVaultEntries.isEmpty)
        try f.empty()
        await store.refreshOrphanedVaultEntries()
        #expect(store.orphanedVaultEntries.map(\.id) == [f.entry.id])
        await store.releaseOrphanedVaults()
        #expect(store.orphanedVaultEntries.isEmpty)
        #expect(store.cleanupNotice?.errorCount == 0)
    }
}
