// [INPUT]: AtomicFileStore、CleanupHistoryStore、LibraryRecord、书签管理器、卷元数据预取器。
// [OUTPUT]: P0-2.2「主线程零磁盘 I/O」迁移后的行为验证：后台加载时序、加载前变更回放、
//          原子读改写、防抖合并、durable 落盘无残留、init 纯内存、后台回填。
// [POS]: App 测试；只访问临时目录。UserDefaults 键在用例内备份并还原。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

/// JSON 与二进制 plist 两种编码的存取、读改写原子性、防抖与 durable 落盘。
struct AtomicFileStoreTests {
    private struct Sample: Codable, Sendable, Equatable {
        var name: String
        var values: [Int]
    }

    private func temporaryFile(_ name: String = "store-\(UUID().uuidString).json") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-atomic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }

    @Test("save / load 往返：JSON 与二进制 plist")
    func roundTrip() async throws {
        let json = AtomicFileStore<Sample>(url: try temporaryFile())
        let plist = AtomicFileStore<Sample>(url: try temporaryFile("state.plist"), format: .binaryPlist)
        let value = Sample(name: "资源库", values: [1, 2, 3])
        try await json.save(value)
        try await plist.save(value)
        #expect(await json.load() == value)
        #expect(await plist.load() == value)
        try? FileManager.default.removeItem(at: json.url.deletingLastPathComponent())
    }

    @Test("文件不存在或内容损坏时 load 返回 nil，不抛错")
    func missingOrCorruptLoadsNil() async throws {
        let url = try temporaryFile()
        let store = AtomicFileStore<Sample>(url: url)
        #expect(await store.load() == nil)
        try Data("{not json".utf8).write(to: url)
        #expect(await store.load() == nil)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @Test("update 在 actor 内原子读改写：并发调用不会互相覆盖")
    func concurrentUpdatesDoNotLoseWrites() async throws {
        let store = AtomicFileStore<Sample>(url: try temporaryFile())
        try await store.save(Sample(name: "counter", values: []))
        // 16 个并发「读—追加—写」：串行化在 actor 上，最终恰好 16 个元素。
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask {
                    try? await store.update { current in
                        current?.values.append(index)
                    }
                }
            }
        }
        let loaded = try #require(await store.load())
        #expect(loaded.values.count == 16)
        #expect(Set(loaded.values) == Set(0..<16))
        try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent())
    }

    @Test("update 置 nil 即删除文件")
    func updateToNilRemovesFile() async throws {
        let store = AtomicFileStore<Sample>(url: try temporaryFile())
        try await store.save(Sample(name: "x", values: [1]))
        try await store.update { $0 = nil }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent())
    }

    @Test("schedule 防抖：连续 50 次调度合并为一次落盘，flush 后文件即最新值")
    func scheduleCoalesces() async throws {
        let store = AtomicFileStore<Sample>(url: try temporaryFile(), debounce: .milliseconds(200))
        for index in 0..<50 {
            store.schedule(Sample(name: "n\(index)", values: [index]))
        }
        // 尚未到防抖窗口：文件还不存在（没有任何一次中间写入落盘）。
        try await Task.sleep(for: .milliseconds(50))
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        try await store.flush()
        let loaded = try #require(await store.load())
        #expect(loaded.values == [49], "只应落盘最后一次调度的值")
        #expect(await store.lastWriteFailure == nil)
        try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent())
    }

    @Test("durable 落盘后目录里没有临时文件残留，内容完整")
    func durableWriteLeavesNoTemporaryFiles() async throws {
        let store = AtomicFileStore<Sample>(url: try temporaryFile(), durable: true)
        let value = Sample(name: "journal", values: Array(0...2_000))
        try await store.save(value)
        #expect(await store.load() == value)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: store.url.deletingLastPathComponent().path)
        #expect(siblings == [store.url.lastPathComponent])
        try? FileManager.default.removeItem(at: store.url.deletingLastPathComponent())
    }
}

/// 清理历史的后台加载时序与「加载完成前的写入不丢」。
@MainActor
struct CleanupHistoryAsyncLoadTests {
    private struct Sample {}

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func entry(named name: String, vaultID: UUID? = nil) -> CleanupHistoryEntry {
        CleanupHistoryEntry(
            id: UUID(), date: Date(), libraryName: name, libraryURL: URL(fileURLWithPath: "/tmp/\(name).fcpbundle"),
            freedSize: 0, itemCount: 0, categories: [], errorMessages: [], trashedItems: [], vaultID: vaultID)
    }

    private func loadEntries(at url: URL) throws -> [CleanupHistoryEntry] {
        try JSONDecoder().decode([CleanupHistoryEntry].self, from: Data(contentsOf: url))
    }

    private func plan() throws -> CleanupPlan {
        let libraryURL = URL(fileURLWithPath: "/tmp/async-history.fcpbundle")
        let database = CoreDataSnapshot(
            url: libraryURL.appendingPathComponent("CurrentVersion.flexolibrary"), size: 1, modificationTime: 0)
        let result = LibraryScanResult(
            libraryURL: libraryURL, totalAllocatedSize: 0, totalLogicalSize: 0, coreDataSnapshots: [database],
            cacheItems: [], observedCacheItems: [], protectedItems: [], issues: [])
        return try CleanupPlan(scanResult: result, categories: [])
    }

    private func result() -> CleanupResult {
        CleanupResult(movedToTrash: [], freedAllocatedSize: 0, errors: [])
    }

    @Test("加载完成前到达的变更被缓冲，加载后按序回放并落盘——旧档案与早期写入都不丢")
    func mutationsBeforeLoadAreReplayed() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storageURL = directory.appendingPathComponent("History.json")
        let oldA = entry(named: "旧A")
        let oldB = entry(named: "旧B")
        try JSONEncoder().encode([oldA, oldB]).write(to: storageURL)

        let store = CleanupHistoryStore(storageURL: storageURL)
        // 加载尚未完成（init 刚返回）：此时追加一条、解除全部隔离舱关联。
        let appendedID = store.append(
            libraryName: "新C", libraryURL: URL(fileURLWithPath: "/tmp/新C.fcpbundle"), plan: try plan(), result: result())
        #expect(store.entries.isEmpty, "加载完成前对外不可见")
        await store.waitForLoad()

        let names = store.entries.map(\.libraryName)
        #expect(names.count == 3, "旧档案 2 条 + 加载前追加的 1 条，实际 \(names)")
        #expect(names.first == "新C", "回放的追加排在最前")
        #expect(Set(names) == ["旧A", "旧B", "新C"])
        #expect(store.entries.first { $0.id == appendedID } != nil)

        // 立即落盘后重新加载：早期写入没有被「稍后完成的加载」覆盖。
        #expect(await store.persistImmediately())
        let persisted = try loadEntries(at: storageURL)
        #expect(persisted.count == 3)

        let reloaded = CleanupHistoryStore(storageURL: storageURL)
        await reloaded.waitForLoad()
        #expect(Set(reloaded.entries.map(\.libraryName)) == ["旧A", "旧B", "新C"])
    }

    @Test("没有存档时加载完成后 isLoaded 为真，后续变更直接应用")
    func freshStoreLoads() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CleanupHistoryStore(storageURL: directory.appendingPathComponent("History.json"))
        await store.waitForLoad()
        #expect(store.isLoaded)
        #expect(store.entries.isEmpty)
        store.appendFailure(
            libraryName: "失败库", libraryURL: URL(fileURLWithPath: "/tmp/失败库.fcpbundle"), plan: try plan(),
            error: CleanupError.libraryInUse)
        #expect(store.entries.map(\.libraryName) == ["失败库"])
        #expect(await store.persistImmediately())
    }
}

/// LibraryRecord.init 零文件系统调用、卷元数据纯路径推导与后台回填、书签异步归档。
@MainActor
struct VolumeMetadataAndBookmarkTests {
    private struct Unused {}

    @Test("LibraryRecord.init 只做纯内存推导：不存在的路径也能建档，卷身份是路径占位值")
    func recordInitIsPureMemory() {
        let path = "/nonexistent-\(UUID().uuidString)/项目.fcpbundle"
        let record = LibraryRecord(url: URL(fileURLWithPath: path))
        #expect(record.volumeURL.path == "/")
        #expect(!record.hasResolvedVolumeMetadata)
        #expect(record.volumeID == nil)
        #expect(record.lastActivity == nil)
        // Debug 构建下若 init 偷偷做了主线程磁盘 I/O，MainThreadIOAssert 会在这里直接断言失败。
    }

    @Test("卷 URL 纯路径推导：/Volumes/<名>、/home/<名> 与启动卷")
    func derivedVolumePaths() {
        #expect(VolumeMetadata.derived(fromPath: "/Volumes/LaCie/剪辑/项目.fcpbundle").volumeURL.path == "/Volumes/LaCie")
        #expect(VolumeMetadata.derived(fromPath: "/Volumes/LaCie.fcpbundle").volumeURL.path == "/Volumes/LaCie.fcpbundle")
        #expect(VolumeMetadata.derived(fromPath: "/home/USER/share/项目.fcpbundle").volumeURL.path == "/home/USER")
        #expect(VolumeMetadata.derived(fromPath: "/Volumes/").volumeURL.path == "/")
        #expect(VolumeMetadata.derived(fromPath: "/tmp/项目.fcpbundle").volumeURL.path == "/")
        #expect(VolumeMetadata.derived(fromPath: "/tmp/项目.fcpbundle").volumeName == "/")
    }

    @Test("预取值优先：带 metadata 的候选建档即得到真实卷身份")
    func prefetchedMetadataWins() {
        let metadata = VolumeMetadata(
            volumeURL: URL(fileURLWithPath: "/Volumes/SSD"), volumeName: "SSD", volumeID: "ABCD",
            lastActivity: Date(timeIntervalSince1970: 5))
        let record = LibraryRecord(
            url: URL(fileURLWithPath: "/Volumes/SSD/项目.fcpbundle"),
            prefetched: ValidatedLibraryCandidate(url: URL(fileURLWithPath: "/Volumes/SSD/项目.fcpbundle"), metadata: metadata))
        #expect(record.volumeID == "ABCD")
        #expect(record.volumeName == "SSD")
        #expect(record.hasResolvedVolumeMetadata)
        #expect(record.lastActivity == Date(timeIntervalSince1970: 5))
    }

    @Test("后台回填把占位卷身份换成真实探测值")
    func backfillResolvesMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-backfill-\(UUID().uuidString)/项目.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        try Data("db".utf8).write(to: directory.appendingPathComponent("CurrentVersion.flexolibrary"))

        let store = LibraryStore()
        let record = LibraryRecord(url: directory)
        store.libraries.append(record)
        #expect(!record.hasResolvedVolumeMetadata)
        store.backfillVolumeMetadata(for: record)

        // 轮询等待后台回填（最多 3 秒）。
        let deadline = ContinuousClock.now + .seconds(3)
        while !record.hasResolvedVolumeMetadata, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(record.hasResolvedVolumeMetadata)
        let expected = URL(fileURLWithPath: directory.path).resolvingSymlinksInPath()
        _ = expected
        #expect(record.volumeURL.path == "/")
        #expect(record.volumeID != nil, "临时目录位于启动卷，应探测到卷 UUID")
        #expect(record.lastActivity != nil, "数据库修改时间应被回填")
        // 回填不覆盖已有的活动时间。
        let pinned = Date(timeIntervalSince1970: 1_000)
        record.lastActivity = pinned
        record.applyVolumeMetadata(VolumeMetadata(volumeURL: record.volumeURL, volumeName: "x", volumeID: nil, lastActivity: Date()))
        #expect(record.lastActivity == pinned)
    }

    @Test("书签归档与恢复往返：新条目后台创建书签，恢复时带出卷元数据")
    func bookmarkRoundTrip() async throws {
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-state-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "fcpc-bookmark-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-bookmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: stateDir)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let manager = SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults)
        let metadata = RecentLibraryMetadata(
            url: directory, lastScanned: Date(timeIntervalSince1970: 7), totalAllocatedSize: 10, cleanableSize: 4,
            lastActivity: nil, discoverySourceRaw: "manualAdd", volumeUUIDRaw: "STORED-UUID", ignoredUntil: nil)
        await manager.save([metadata])
        let archiveFile = AppStateDirectory.fileURL(SecurityScopedBookmarkManager.libraryFileName, in: stateDir)
        let raw = try Data(contentsOf: archiveFile)
        #expect(raw.starts(with: Data("bplist00".utf8)), "书签存档应以 binary plist 落盘至 State 目录")
        #expect(defaults.data(forKey: SecurityScopedBookmarkManager.legacyLibraryStorageKey) == nil, "不再写入 UserDefaults")

        let restored = await SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults).resolveStoredLibraries()
        let entry = try #require(restored.first)
        #expect(entry.metadata.url.standardizedFileURL.path == directory.standardizedFileURL.path)
        #expect(entry.metadata.volumeUUIDRaw == "STORED-UUID")
        #expect(entry.prefetched?.metadata?.volumeID != nil, "恢复流程顺带取齐真实卷 UUID")
        #expect(entry.prefetched?.metadata?.volumeURL.path == "/")

        // 工作目录：归档 → 恢复。
        await manager.saveWorkDirectories([directory])
        let workDirectories = await SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults)
            .resolveStoredWorkDirectories()
        #expect(workDirectories.map(\.standardizedFileURL.path) == [directory.standardizedFileURL.path])
    }

    @Test("归档代次：慢的旧归档不会覆盖之后发起的新归档")
    func newerArchiveWins() async throws {
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-state-\(UUID().uuidString)", isDirectory: true)
        let suiteName = "fcpc-archive-gen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let manager = SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults)
        // 书签只能为真实存在的目录创建。
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-archive-\(UUID().uuidString)", isDirectory: true)
        let firstURL = root.appendingPathComponent("one", isDirectory: true)
        let secondURL = root.appendingPathComponent("two", isDirectory: true)
        try FileManager.default.createDirectory(at: firstURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondURL, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: stateDir)
            defaults.removePersistentDomain(forName: suiteName)
        }
        let first = RecentLibraryMetadata(
            url: firstURL, lastScanned: nil, totalAllocatedSize: nil,
            cleanableSize: nil, lastActivity: nil)
        let second = RecentLibraryMetadata(
            url: secondURL, lastScanned: nil, totalAllocatedSize: nil,
            cleanableSize: nil, lastActivity: nil)
        // 按确定顺序在主线程启动两次归档：先启动 1 条，紧接着未等它完成就发起 2 条，
        // 保证第 2 次拿到更新的 generation，即便第 1 次后完成也不能覆写磁盘。
        let olderTask = Task { @MainActor in await manager.save([first]) }
        await Task.yield()
        let newerTask = Task { @MainActor in await manager.save([first, second]) }
        await olderTask.value
        await newerTask.value
        let restored = await SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults).resolveStoredLibraries()
        #expect(restored.count == 2, "最终落盘的应是最新的归档（2 条），实际 \(restored.count)")
    }
}
