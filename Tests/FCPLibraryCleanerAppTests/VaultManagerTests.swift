import Darwin
import Foundation
import Testing
import FCPLibraryCleanerCore
@testable import FCPLibraryCleanerApp

/// v5.0 蓝图 2.1 隔离舱 + T-PERF-03。
struct VaultManagerTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let vaultRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("vault-\(UUID().uuidString)", isDirectory: true)

    /// 造一个含渲染缓存的库 fixture（约 24MB，够测 CoW 瞬时性）。
    private func makeLibrary(entries: Int = 12, bytesPerFile: Int = 1_000_000) throws -> URL {
        let library = base.appendingPathComponent("VaultLib.fcpbundle", isDirectory: true)
        let event = library.appendingPathComponent("Event One")
        let render = event.appendingPathComponent("Render Files")
        try FileManager.default.createDirectory(at: render, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        var itemURLs: [URL] = []
        for index in 0..<entries {
            let dir = render.appendingPathComponent("batch\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: bytesPerFile).write(to: dir.appendingPathComponent("clip.mov"))
            itemURLs.append(dir)
        }
        _ = itemURLs
        return library
    }

    private func makePlan(libraryURL: URL, itemURLs: [URL]) throws -> CleanupPlan {
        let database = CoreDataSnapshot(url: libraryURL.appendingPathComponent("CurrentVersion.flexolibrary"), size: 1, modificationTime: 0)
        var cacheItems: [CacheItem] = []
        for url in itemURLs {
            cacheItems.append(CacheItem(
                url: url,
                category: .renderFiles,
                allocatedSize: 1_000_000,
                logicalSize: 1_000_000,
                confidence: .confirmed,
                ruleID: "event.render-files",
                fingerprint: try CleanupPlan.fingerprint(for: url)))
        }
        let result = LibraryScanResult(libraryURL: libraryURL, totalAllocatedSize: Int64(itemURLs.count) * 1_000_000,
                                       totalLogicalSize: Int64(itemURLs.count) * 1_000_000,
                                       coreDataSnapshots: [database], cacheItems: cacheItems,
                                       observedCacheItems: [], protectedItems: [], issues: [])
        return try CleanupPlan(scanResult: result, categories: [.renderFiles])
    }

    @Test("T-PERF-03: 24MB 候选的 clonefile 隔离在 150ms 内完成")
    func cloneIsInstant() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let render = library.appendingPathComponent("Event One/Render Files")
        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        // 12MB 数据量级：蓝图 T-PERF-03 要求 50GB 隔离 <150ms（CoW 元数据操作）。
        let start = ContinuousClock.now
        let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot)
        let elapsedMs = (ContinuousClock.now - start) / .seconds(1) * 1000
        #expect(record != nil)
        #expect(elapsedMs < 150, "隔离耗时 \(elapsedMs)ms 超出 150ms")
    }

    @Test("隔离舱克隆与原位还原闭环")
    func cloneAndRestoreInPlace() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let render = library.appendingPathComponent("Event One/Render Files")
        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)

        guard let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot) else {
            Issue.record("隔离舱创建失败")
            return
        }
        #expect(record.entries.count == itemURLs.count)

        // 模拟清理：候选目录从原路径移除（进废纸篓）
        for entry in record.entries {
            try FileManager.default.moveItem(at: entry.originalURL, to: base.appendingPathComponent("trash-\(entry.originalURL.lastPathComponent)"))
        }
        for entry in record.entries {
            #expect(!FileManager.default.fileExists(atPath: entry.originalURL.path))
        }

        // 原位还原：克隆按原路径移回，内容指纹一致
        let outcome = VaultManager.restoreSnapshot(record)
        #expect(outcome.restored.count == record.entries.count)
        #expect(outcome.conflicts.isEmpty && outcome.integrityFailures.isEmpty)
        // CoW 克隆产生新 inode（fileID 变化），指纹不可比——直接断言内容原位还原。
        for entry in record.entries {
            let restoredFile = entry.originalURL.appendingPathComponent("clip.mov")
            #expect((try? Data(contentsOf: restoredFile)) == Data(repeating: 0x41, count: 1_000_000))
        }
    }

    @Test("原路径被占用时报冲突，克隆保留")
    func occupiedPathReportsConflict() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let render = library.appendingPathComponent("Event One/Render Files")
        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        guard let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot) else {
            Issue.record("隔离舱创建失败")
            return
        }
        // 原路径被新内容占用（重新渲染场景）
        for entry in record.entries {
            try FileManager.default.removeItem(at: entry.originalURL)
            try FileManager.default.createDirectory(at: entry.originalURL, withIntermediateDirectories: true)
            try Data("rerendered".utf8).write(to: entry.originalURL.appendingPathComponent("new.mov"))
        }

        let outcome = VaultManager.restoreSnapshot(record)
        #expect(outcome.conflicts.count == record.entries.count)
        for entry in record.entries {
            #expect(try Data(contentsOf: entry.originalURL.appendingPathComponent("new.mov")) == Data("rerendered".utf8))
            #expect(FileManager.default.fileExists(atPath: entry.vaultURL.path))
        }
    }

    @Test("过期批次被清退并按指纹累计释放量")
    func purgeRemovesExpiredOnly() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let render = library.appendingPathComponent("Event One/Render Files")
        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        guard let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot) else {
            Issue.record("隔离舱创建失败")
            return
        }
        _ = itemURLs

        // 刚创建：1 天保留期不清退
        let freedNow = VaultManager.purgeExpiredSnapshots(in: vaultRoot, olderThan: 86_400, now: Date())
        #expect(freedNow == 0)
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.deletingLastPathComponent().deletingLastPathComponent().path))

        // 8 天后：3 天保留期清退
        let freed = VaultManager.purgeExpiredSnapshots(in: vaultRoot, olderThan: 3 * 86_400,
                                                       now: Date().addingTimeInterval(8 * 86_400))
        #expect(freed >= Int64(record.entries.count) * 1_000_000)
        for entry in record.entries {
            #expect(!FileManager.default.fileExists(atPath: entry.vaultURL.path))
        }
    }

    @Test("按 ID 查找批次记录")
    func loadRecordById() async throws {
        let library = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let render = library.appendingPathComponent("Event One/Render Files")
        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        guard let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot) else {
            Issue.record("隔离舱创建失败")
            return
        }
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == record)
        #expect(VaultManager.loadRecord(id: UUID(), in: vaultRoot) == nil)
    }
}
