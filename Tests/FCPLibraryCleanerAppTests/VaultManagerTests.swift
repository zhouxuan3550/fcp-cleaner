// [INPUT]: 临时资源库、独立舱根、受控文件系统故障。
// [OUTPUT]: 批次身份、清退计数、分次还原与并发回归测试。
// [POS]: App 测试层，验证 Core 隔离舱公开接口。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

/// v5.0 蓝图 2.1 隔离舱 + T-PERF-03。
@Suite(.serialized)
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

    private func snapshot(count: Int = 1) async throws -> VaultRecord {
        let library = try makeLibrary(entries: count, bytesPerFile: 4096)
        let urls = (0..<count).map { library.appendingPathComponent("Event One/Render Files/batch\($0)", isDirectory: true) }
        let plan = try makePlan(libraryURL: library, itemURLs: urls)
        let record = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot)
        return try #require(record)
    }

    private func cleanFixture() {
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(at: vaultRoot)
    }

    private func batch(of record: VaultRecord) -> URL {
        record.entries[0].vaultURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    private func editManifest(in directory: URL, _ edit: (inout [String: Any]) throws -> Void) throws {
        let url = directory.appendingPathComponent("manifest.json")
        var fields = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        try edit(&fields)
        try JSONSerialization.data(withJSONObject: fields).write(to: url, options: .atomic)
    }

    @Test("复制到另一舱根的过期清单不能删除仍有效的原批次")
    func copiedManifestNeverPurgesSource() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let copyRoot = base.appendingPathComponent("copy")
        try FileManager.default.copyItem(at: vaultRoot, to: copyRoot)
        let copy = copyRoot.appendingPathComponent(batch(of: record).deletingLastPathComponent().lastPathComponent)
            .appendingPathComponent(record.id.uuidString)
        try editManifest(in: copy) { $0["createdAt"] = "2000-01-01T00:00:00Z" }
        #expect(VaultManager.purgeExpiredSnapshots(in: copyRoot, olderThan: 60) == 0)
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
        #expect(VaultManager.loadRecord(id: record.id, in: copyRoot) == nil)
        #expect(await VaultManager.summary(in: [copyRoot]).batchCount == 0)
        #expect(await VaultManager.purgeAllSnapshots(in: [copyRoot]) == 0)
        try editManifest(in: batch(of: record)) { $0["createdAt"] = "2000-01-01T00:00:00Z" }
        #expect(VaultManager.purgeExpiredConfirmed(in: [vaultRoot, copyRoot], olderThan: 60).isEmpty)
        #expect(await VaultManager.purgeAllConfirmed(in: [copyRoot, vaultRoot]).isEmpty)
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
        #expect(FileManager.default.fileExists(atPath: copy.path))
    }

    private final class Faults: FileManager, @unchecked Sendable {
        let unreadable: URL?
        let protected: URL?

        init(unreadable: URL? = nil, protected: URL? = nil) {
            self.unreadable = unreadable
            self.protected = protected
            super.init()
        }

        override func contentsOfDirectory(
            at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: DirectoryEnumerationOptions = []
        ) throws -> [URL] {
            if url.lastPathComponent == unreadable?.lastPathComponent { throw CocoaError(.fileReadNoPermission) }
            return try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        }

        override func removeItem(at url: URL) throws {
            if url.lastPathComponent == protected?.lastPathComponent { throw CocoaError(.fileWriteNoPermission) }
            try super.removeItem(at: url)
        }
    }

    @Test("枚举时间戳目录失败不能递归删除仍有内容的目录")
    func enumerationFailureKeepsChildren() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let stamp = batch(of: record).deletingLastPathComponent()
        let fm = Faults(unreadable: stamp)
        #expect(VaultManager.purgeExpiredSnapshots(in: vaultRoot, olderThan: 60, fileManager: fm) == 0)
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
    }

    @Test("删除失败不计任何释放量")
    func failedRemovalDoesNotCount() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let fm = Faults(protected: batch(of: record))
        let bytes = VaultManager.purgeExpiredSnapshots(
            in: vaultRoot, olderThan: 1, now: record.createdAt.addingTimeInterval(5), fileManager: fm)
        #expect(bytes == 0)
        #expect(!VaultManager.removeBatch(id: record.id, in: vaultRoot, fileManager: fm))
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
    }

    @Test("部分还原后重开批次只核验剩余项，重复使用旧记录也不会重复搬移")
    func reopenPartialRestore() async throws {
        defer { cleanFixture() }
        let record = try await snapshot(count: 2)
        let a = record.entries[0]
        let b = record.entries[1]
        try FileManager.default.removeItem(at: a.originalURL)
        let first = VaultManager.restoreSnapshot(record)
        #expect(first.restored == [a.originalURL])
        #expect(first.conflicts == [b.originalURL])
        let reopened = try #require(VaultManager.loadRecord(id: record.id, in: vaultRoot))
        #expect(reopened.entries == [b])
        #expect(await VaultManager.summary(in: [vaultRoot]).estimatedBytes == b.fingerprint.allocatedSize)
        try FileManager.default.removeItem(at: b.originalURL)
        let second = VaultManager.restoreSnapshot(reopened)
        #expect(second == VaultRestoreResult(restored: [b.originalURL], conflicts: [], integrityFailures: []))
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot)?.entries.isEmpty == true)
        #expect(VaultManager.restoreSnapshot(record) == VaultRestoreResult(restored: [], conflicts: [], integrityFailures: []))
    }

    @Test("旧版分次还原与写清单前中断，只承认回到原位且签名相同的项目", arguments: [true, false])
    func previousManifestAfterRestore(legacy: Bool) async throws {
        defer { cleanFixture() }
        let record = try await snapshot(count: 2)
        let fm = FileManager.default
        let first = record.entries[0]
        let second = record.entries[1]
        if legacy {
            let oldEntries = record.entries.map {
                VaultEntry(
                    originalURL: $0.originalURL, vaultURL: $0.vaultURL, fingerprint: $0.fingerprint,
                    vaultFingerprint: $0.vaultFingerprint, relativeFingerprint: nil)
            }
            let old = VaultRecord(id: record.id, createdAt: record.createdAt, libraryURL: record.libraryURL, entries: oldEntries)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(old).write(to: batch(of: record).appendingPathComponent("manifest.json"), options: .atomic)
        }
        try fm.removeItem(at: first.originalURL)
        try fm.removeItem(at: second.originalURL)
        let unexpected = base.appendingPathComponent("unexpected")
        try fm.moveItem(at: first.vaultURL, to: unexpected)
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == nil)
        #expect(!VaultManager.removeBatch(id: record.id, in: vaultRoot))
        try fm.moveItem(at: unexpected, to: first.originalURL)
        let reopened = try #require(VaultManager.loadRecord(id: record.id, in: vaultRoot))
        #expect(reopened.entries.map(\.vaultURL) == [second.vaultURL])
        #expect(VaultManager.restoreSnapshot(reopened).restored == [second.originalURL])
    }

    @Test("拒绝符号链接舱根以及经过链接的上级目录")
    func rejectLinkedRoots() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let fm = FileManager.default
        let alias = base.appendingPathComponent("alias")
        let aliasParent = base.appendingPathComponent("aliasParent")
        try fm.createSymbolicLink(at: alias, withDestinationURL: vaultRoot)
        try fm.createSymbolicLink(at: aliasParent, withDestinationURL: vaultRoot.deletingLastPathComponent())
        let roots = [alias, aliasParent.appendingPathComponent(vaultRoot.lastPathComponent)]
        for root in roots {
            #expect(VaultManager.loadRecord(id: record.id, in: root) == nil)
            #expect(await VaultManager.summary(in: [root]).batchCount == 0)
        }
        #expect(await VaultManager.purgeAllSnapshots(in: roots) == 0)
        #expect(fm.fileExists(atPath: record.entries[0].vaultURL.path))
    }

    @Test("真实候选目录移走后仍能按 Event、共享与外置缓存规则原位还原")
    func missingCandidateDirectories() async throws {
        defer { cleanFixture() }
        let library = try makeLibrary(entries: 1, bytesPerFile: 4096)
        let fm = FileManager.default
        let cache = base.appendingPathComponent("VaultLib.fcpcache", isDirectory: true)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: library.appendingPathComponent(".fcpcache"), withDestinationURL: cache)
        let external = try #require(FCPStructureRules.externalCacheRoot(for: library))
        let directories = [
            library.appendingPathComponent("Event One/Render Files", isDirectory: true),
            library.appendingPathComponent("Event One/Transcoded Media/Proxy Media", isDirectory: true),
            library.appendingPathComponent("Shared Render Files", isDirectory: true),
            external.appendingPathComponent("Event One/Render Files", isDirectory: true),
            external.appendingPathComponent("Shared Proxy Media", isDirectory: true),
        ]
        for directory in directories {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("cache".utf8).write(to: directory.appendingPathComponent("cache.dat"))
        }
        let classifier = CacheClassifier()
        let candidates =
            classifier.confirmedCandidates(inEvent: library.appendingPathComponent("Event One"))
            + classifier.confirmedSharedCandidates(inLibrary: library)
            + classifier.confirmedExternalCandidates(cacheRoot: external, eventNames: ["Event One"])
        let urls = candidates.map(\.1)
        #expect(Set(urls) == Set(directories))
        let plan = try makePlan(libraryURL: library, itemURLs: urls)
        let record = try #require(await VaultManager.createVaultSnapshot(for: plan, vaultRoot: vaultRoot))
        #expect(record.entries.count == urls.count)
        for url in urls { try fm.removeItem(at: url) }
        let reopened = try #require(VaultManager.loadRecord(id: record.id, in: vaultRoot))
        let result = VaultManager.restoreSnapshot(reopened)
        #expect(Set(result.restored) == Set(urls))
        #expect(result.conflicts.isEmpty && result.integrityFailures.isEmpty)
        for url in urls { #expect(fm.fileExists(atPath: url.appendingPathComponent("cache.dat").path)) }
    }

    @Test("允许集合逐项匹配原路径，跳过项原样保留，空集合不执行还原")
    func allowedOriginalsOnly() async throws {
        defer { cleanFixture() }
        let record = try await snapshot(count: 2)
        let a = record.entries[0]
        let b = record.entries[1]
        for item in record.entries { try FileManager.default.removeItem(at: item.originalURL) }
        let empty = VaultRestoreResult(restored: [], conflicts: [], integrityFailures: [])
        #expect(VaultManager.restoreSnapshot(record, allowedOriginalURLs: []) == empty)
        #expect(VaultManager.restoreSnapshot(record, allowedOriginalURLs: [a.originalURL.deletingLastPathComponent()]) == empty)
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == record)
        let allowed = URL(fileURLWithPath: a.originalURL.path, isDirectory: false)
        let first = VaultManager.restoreSnapshot(record, allowedOriginalURLs: [allowed])
        #expect(first == VaultRestoreResult(restored: [a.originalURL], conflicts: [], integrityFailures: []))
        #expect(FileManager.default.fileExists(atPath: a.originalURL.path))
        #expect(!FileManager.default.fileExists(atPath: b.originalURL.path))
        #expect(FileManager.default.fileExists(atPath: b.vaultURL.path))
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot)?.entries == [b])
        #expect(VaultManager.restoreSnapshot(record, allowedOriginalURLs: [allowed]) == empty)
        #expect(VaultManager.restoreSnapshot(record, allowedOriginalURLs: [b.originalURL]).restored == [b.originalURL])
    }

    @Test("批次、时间戳、entries、克隆和清单替换成链接后均不可操作")
    func linkedComponentsRejected() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let fm = FileManager.default
        let directory = batch(of: record)
        let clone = record.entries[0].vaultURL
        let targets = [
            directory.deletingLastPathComponent(), directory, directory.appendingPathComponent("manifest.json"),
            clone.deletingLastPathComponent(), clone,
        ]
        for target in targets {
            let parked = base.appendingPathComponent(UUID().uuidString, isDirectory: target.hasDirectoryPath)
            try fm.moveItem(at: target, to: parked)
            try fm.createSymbolicLink(at: target, withDestinationURL: parked)
            #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == nil)
            #expect(!VaultManager.removeBatch(id: record.id, in: vaultRoot))
            #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot]).isEmpty)
            #expect(fm.fileExists(atPath: parked.path))
            try fm.removeItem(at: target)
            try fm.moveItem(at: parked, to: target)
        }
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == record)
    }

    @Test("换卷、批次 inode 变化和清单 ID 不一致时均不可清退")
    func mismatchedIdentities() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let batch = batch(of: record)
        let manifest = batch.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifest)
        for key in ["volumeUUID", "batchFileID", "id"] {
            try editManifest(in: batch) { fields in
                #expect(fields[key] != nil)
                if key == "batchFileID" { fields[key] = 0 } else { fields[key] = UUID().uuidString }
                fields["createdAt"] = "2000-01-01T00:00:00Z"
            }
            #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == nil)
            #expect(VaultManager.purgeExpiredConfirmed(in: vaultRoot, olderThan: 1).isEmpty)
            #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot]).isEmpty)
            #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
            try data.write(to: manifest, options: .atomic)
        }
        #expect(VaultManager.removeBatch(id: record.id, in: vaultRoot))
        #expect(!VaultManager.removeBatch(id: record.id, in: vaultRoot))
    }

    @Test("单层旧清单须绑定本目录，且不能吞掉兄弟批次或未登记文件")
    func legacyBatchBoundToActualDirectory() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let fm = FileManager.default
        let directory = batch(of: record)
        let stamp = directory.deletingLastPathComponent()
        let clone = record.entries[0]
        let oldURL = stamp.appendingPathComponent("entries").appendingPathComponent(clone.vaultURL.lastPathComponent, isDirectory: true)
        try fm.moveItem(at: directory.appendingPathComponent("entries"), to: stamp.appendingPathComponent("entries"))
        let legacyID = UUID()
        func writeLegacy(cloneURL: URL) throws {
            let entry = VaultEntry(
                originalURL: clone.originalURL, vaultURL: cloneURL, fingerprint: clone.fingerprint,
                vaultFingerprint: try CleanupPlan.fingerprint(for: oldURL), relativeFingerprint: nil)
            let legacy = VaultRecord(id: legacyID, createdAt: .distantPast, libraryURL: record.libraryURL, entries: [entry])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(legacy).write(to: stamp.appendingPathComponent("manifest.json"), options: .atomic)
        }
        try writeLegacy(cloneURL: oldURL)
        #expect(!VaultManager.removeBatch(id: legacyID, in: vaultRoot))
        #expect(fm.fileExists(atPath: directory.path))
        try fm.removeItem(at: directory)
        try writeLegacy(cloneURL: clone.vaultURL)
        #expect(VaultManager.purgeExpiredConfirmed(in: vaultRoot, olderThan: 1).isEmpty)
        try writeLegacy(cloneURL: oldURL)
        let extra = stamp.appendingPathComponent("unrelated.txt")
        try Data("保留".utf8).write(to: extra)
        #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot]).isEmpty)
        #expect(fm.fileExists(atPath: extra.path))
        try fm.removeItem(at: extra)
        let loaded = try #require(VaultManager.loadRecord(id: legacyID, in: vaultRoot))
        let copyRoot = base.appendingPathComponent("copied-legacy", isDirectory: true)
        try fm.copyItem(at: vaultRoot, to: copyRoot)
        #expect(VaultManager.loadRecord(id: legacyID, in: copyRoot) == nil)
        #expect(VaultManager.purgeExpiredConfirmed(in: [vaultRoot, copyRoot], olderThan: 60).isEmpty)
        #expect(await VaultManager.purgeAllConfirmed(in: [copyRoot, vaultRoot]).isEmpty)
        #expect(fm.fileExists(atPath: oldURL.path))
        #expect(fm.fileExists(atPath: copyRoot.appendingPathComponent(stamp.lastPathComponent).path))
        try fm.removeItem(at: clone.originalURL)
        #expect(VaultManager.restoreSnapshot(loaded).restored == [clone.originalURL])
        #expect(VaultManager.removeBatch(id: legacyID, in: vaultRoot))
        #expect(fm.fileExists(atPath: vaultRoot.path))
    }

    @Test("同一批次 ID 对应不同目录时不按时间或根目录代替判断")
    func ambiguousBatches() async throws {
        defer { cleanFixture() }
        let record = try await snapshot()
        let otherRoot = base.appendingPathComponent("other", isDirectory: true)
        let other = otherRoot.appendingPathComponent("20000101-000000_VaultLib", isDirectory: true)
            .appendingPathComponent(record.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let old = VaultRecord(id: record.id, createdAt: .distantPast, libraryURL: record.libraryURL, entries: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(old).write(to: other.appendingPathComponent("manifest.json"))
        try #require(VaultManager.loadRecord(id: record.id, in: otherRoot) != nil)
        #expect(VaultManager.purgeExpiredConfirmed(in: [vaultRoot, otherRoot], olderThan: 60).isEmpty)
        #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot, otherRoot]).isEmpty)
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(FileManager.default.fileExists(atPath: record.entries[0].vaultURL.path))
    }

    @Test("清退返回值只含成功删除的 ID，过期与全部清退均可重复调用")
    func confirmedIDs() async throws {
        defer { cleanFixture() }
        let expired = try await snapshot()
        let fresh = try await snapshot()
        try editManifest(in: batch(of: expired)) { $0["createdAt"] = "2000-01-01T00:00:00Z" }
        #expect(VaultManager.purgeExpiredConfirmed(in: nil, olderThan: 60).isEmpty)
        #expect(VaultManager.purgeExpiredConfirmed(in: vaultRoot, olderThan: 0).isEmpty)
        #expect(VaultManager.purgeExpiredConfirmed(in: vaultRoot, olderThan: 60) == [expired.id])
        #expect(VaultManager.purgeExpiredConfirmed(in: vaultRoot, olderThan: 60).isEmpty)
        #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot, vaultRoot]) == [fresh.id])
        #expect(await VaultManager.purgeAllConfirmed(in: [vaultRoot]).isEmpty)
    }

    @Test("并发清退只能有一次成功，原位还原要么完成整批，要么不移动")
    func concurrentRestoreAndPurge() async throws {
        defer { cleanFixture() }
        let initial = try await snapshot(count: 4)
        try editManifest(in: batch(of: initial)) { $0["createdAt"] = "2000-01-01T00:00:00Z" }
        let record = try #require(VaultManager.loadRecord(id: initial.id, in: vaultRoot))
        for entry in record.entries { try FileManager.default.removeItem(at: entry.originalURL) }
        let root = vaultRoot
        async let restored = VaultManager.restoreSnapshot(record)
        async let expired = VaultManager.purgeExpiredConfirmed(in: root, olderThan: 60)
        async let all = VaultManager.purgeAllConfirmed(in: [root])
        async let single = VaultManager.removeBatch(id: record.id, in: root)
        let (result, expiredIDs, allIDs, deleted) = await (restored, expired, all, single)
        #expect(expiredIDs.count + allIDs.count + (deleted ? 1 : 0) == 1)
        #expect(result.restored.isEmpty || result.restored.count == record.entries.count)
        let present = record.entries.filter { FileManager.default.fileExists(atPath: $0.originalURL.path) }
        #expect(present.count == result.restored.count)
        #expect(VaultManager.loadRecord(id: record.id, in: root) == nil)
    }

    @Test("原目录的中间层被替换为链接时不往目标写入，未授权的损坏克隆也不参与核验")
    func redirectedDestinationAndUnselectedClone() async throws {
        defer { cleanFixture() }
        let record = try await snapshot(count: 2)
        let a = record.entries[0]
        let b = record.entries[1]
        let fm = FileManager.default
        for entry in record.entries { try fm.removeItem(at: entry.originalURL) }
        try Data("changed".utf8).write(to: b.vaultURL.appendingPathComponent("clip.mov"))
        let render = a.originalURL.deletingLastPathComponent()
        let parked = base.appendingPathComponent("parked", isDirectory: true)
        try fm.moveItem(at: render, to: parked)
        try fm.createSymbolicLink(at: render, withDestinationURL: parked)
        let rejected = VaultManager.restoreSnapshot(record, allowedOriginalURLs: [a.originalURL])
        #expect(rejected == VaultRestoreResult(restored: [], conflicts: [], integrityFailures: [a.originalURL]))
        #expect(try fm.contentsOfDirectory(atPath: parked.path).isEmpty)
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot) == record)
        try fm.removeItem(at: render)
        try fm.moveItem(at: parked, to: render)
        let result = VaultManager.restoreSnapshot(record, allowedOriginalURLs: [a.originalURL])
        #expect(result == VaultRestoreResult(restored: [a.originalURL], conflicts: [], integrityFailures: []))
        #expect(VaultManager.restoreSnapshot(record).integrityFailures == [b.originalURL])
        #expect(VaultManager.loadRecord(id: record.id, in: vaultRoot)?.entries == [b])
    }
}
