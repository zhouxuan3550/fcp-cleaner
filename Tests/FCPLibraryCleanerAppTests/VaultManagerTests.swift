import Darwin
import FCPLibraryCleanerCore
import Foundation
import Testing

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
            cacheItems.append(
                CacheItem(
                    url: url,
                    category: .renderFiles,
                    allocatedSize: 1_000_000,
                    logicalSize: 1_000_000,
                    confidence: .confirmed,
                    ruleID: "event.render-files",
                    fingerprint: try CleanupPlan.fingerprint(for: url)))
        }

        let result = LibraryScanResult(
            libraryURL: libraryURL, totalAllocatedSize: Int64(itemURLs.count) * 1_000_000,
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
            try FileManager.default.moveItem(
                at: entry.originalURL, to: base.appendingPathComponent("trash-\(entry.originalURL.lastPathComponent)"))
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
        #expect(
            FileManager.default.fileExists(atPath: record.entries[0].vaultURL.deletingLastPathComponent().deletingLastPathComponent().path))

        // 8 天后：3 天保留期清退
        let freed = VaultManager.purgeExpiredSnapshots(
            in: vaultRoot, olderThan: 3 * 86_400,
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

    @Test("removeBatch 仅删除目标 uuidDir，保留同秒兄弟批次")

    func removeBatchPreservesSiblingInSameStampDir() async throws {
        let library = try makeLibrary(entries: 2, bytesPerFile: 4096)
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }

        let render = library.appendingPathComponent("Event One/Render Files")

        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil).map { $0 }) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)

        guard let first = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot) else {
            Issue.record("首批次创建失败")
            return
        }
        // 在同一 stampDir 下构造兄弟批次
        let firstBatchDir = first.entries[0].vaultURL.deletingLastPathComponent().deletingLastPathComponent()

        let stampDir = firstBatchDir.deletingLastPathComponent()

        let siblingID = UUID()

        let siblingDir = stampDir.appendingPathComponent(siblingID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)

        let siblingRecord = VaultRecord(id: siblingID, createdAt: first.createdAt, libraryURL: library, entries: [])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(siblingRecord).write(to: siblingDir.appendingPathComponent("manifest.json"))

        VaultManager.removeBatch(id: first.id, in: vaultRoot)
        #expect(VaultManager.loadRecord(id: first.id, in: vaultRoot) == nil)
        #expect(VaultManager.loadRecord(id: siblingID, in: vaultRoot) == siblingRecord)

        // 再删兄弟批次后，空 stampDir 随之清除
        VaultManager.removeBatch(id: siblingID, in: vaultRoot)
        #expect(!FileManager.default.fileExists(atPath: stampDir.path))
    }

    @Test("WP-1: summary 跨舱根汇总批次数与占用，根去重且缺失根跳过")

    func summaryAcrossRoots() async throws {
        let library = try makeLibrary(entries: 2, bytesPerFile: 4096)
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }

        let secondRoot = base.appendingPathComponent("vault2", isDirectory: true)

        let render = library.appendingPathComponent("Event One/Render Files")

        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil)) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        guard let first = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot),
            let second = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: secondRoot)
        else {
            Issue.record("隔离舱创建失败")
            return
        }

        let expectedBytes = (first.entries + second.entries).reduce(Int64(0)) { $0 + $1.fingerprint.allocatedSize }

        let missing = base.appendingPathComponent("missing-root", isDirectory: true)
        // 重复根只计一次；缺失根静默跳过
        let summary = await VaultManager.summary(in: [vaultRoot, secondRoot, vaultRoot, missing])
        #expect(summary.batchCount == 2)
        #expect(summary.estimatedBytes == expectedBytes)
        #expect(await VaultManager.summary(in: [missing]) == VaultSummary(batchCount: 0, estimatedBytes: 0))
        #expect(await VaultManager.summary(in: []) == VaultSummary(batchCount: 0, estimatedBytes: 0))
    }

    @Test("WP-1: purgeAllSnapshots 清空全部舱根并清理空时间戳目录")

    func purgeAllClearsEveryRoot() async throws {
        let library = try makeLibrary(entries: 2, bytesPerFile: 4096)
        defer { try? FileManager.default.removeItem(at: base) }
        defer { try? FileManager.default.removeItem(at: vaultRoot) }

        let secondRoot = base.appendingPathComponent("vault2", isDirectory: true)

        let render = library.appendingPathComponent("Event One/Render Files")

        let itemURLs = (try? FileManager.default.contentsOfDirectory(at: render, includingPropertiesForKeys: nil)) ?? []
        let plan = try makePlan(libraryURL: library, itemURLs: itemURLs)
        guard let first = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot),
            let second = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: secondRoot)
        else {
            Issue.record("隔离舱创建失败")
            return
        }

        let expectedBytes = (first.entries + second.entries).reduce(Int64(0)) { $0 + $1.fingerprint.allocatedSize }

        let stampDir = first.entries[0].vaultURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        let missing = base.appendingPathComponent("missing-root", isDirectory: true)

        let freed = await VaultManager.purgeAllSnapshots(in: [vaultRoot, secondRoot, vaultRoot, missing])
        #expect(freed == expectedBytes)
        for entry in first.entries + second.entries {
            #expect(!FileManager.default.fileExists(atPath: entry.vaultURL.path))
        }
        // 空时间戳目录一并清除
        #expect(!FileManager.default.fileExists(atPath: stampDir.path))
        #expect(await VaultManager.summary(in: [vaultRoot, secondRoot]).batchCount == 0)
        // 原片不受影响
        #expect(FileManager.default.fileExists(atPath: render.appendingPathComponent("batch0/clip.mov").path))
    }
}
