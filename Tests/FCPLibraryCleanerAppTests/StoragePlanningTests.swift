// [INPUT]: 隔离资源库样本、合成卷身份与空间估算。
// [OUTPUT]: 按盘建议、共享缓存、挂载复核、原片保护与趋势的回归断言。
// [POS]: App 跨模块安全与筛选测试，不操作真实资源库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import SwiftUI
import AppKit
import FCPLibraryCleanerCore
import Foundation
import Testing
@testable import FCPLibraryCleanerApp

@MainActor
struct StoragePlanningTests {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var lib: URL { dir.appendingPathComponent("剪辑.fcpbundle", isDirectory: true) }
    private let gb: Int64 = 1_000_000_000
    private func item(_ name: String, _ size: Int64, minimum: Int64? = nil, proxy: Bool = false) -> CacheItem {
        let url = lib.appendingPathComponent(name + (proxy ? "/Transcoded Media/Proxy Media" : "/Render Files"), isDirectory: true)
        return CacheItem(url: url, category: proxy ? .proxyMedia : .renderFiles,
            allocatedSize: size * gb, logicalSize: size * gb, confidence: .confirmed,
            ruleID: proxy ? "event.proxy-media" : "event.render-files",
            fingerprint: FileFingerprint(allocatedSize: size * gb, logicalSize: size * gb, entryCount: 1, contentsSignature: 0),
            reclaimableEstimate: minimum.map { ReclaimableSpaceEstimate(minimumBytes: $0 * gb, maximumBytes: size * gb) })
    }

    private func record(_ items: [CacheItem], url: URL? = nil) -> LibraryRecord {
        let record = LibraryRecord(url: url ?? lib)
        record.scanResult = LibraryScanResult(libraryURL: record.url, totalAllocatedSize: 0, totalLogicalSize: 0,
            coreDataSnapshots: [], cacheItems: items, observedCacheItems: [], protectedItems: [], issues: [])
        return record
    }

    private func fixture() async throws -> LibraryScanResult {
        for name in ["A/Render Files", "A/Transcoded Media/Proxy Media", "A/Original Media", "B/Optimized Media"] {
            let folder = lib.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: folder.appendingPathComponent("frame"))
        }
        for name in ["CurrentVersion.flexolibrary", "A/CurrentVersion.fcpevent", "B/CurrentVersion.fcpevent"] {
            try Data([1,2,3]).write(to: lib.appendingPathComponent(name))
        }
        return try await LibraryScanner().scan(libraryURL: lib)
    }

    @Test("目标可用量按下限累计，离线和需手选的媒体永远不补缺口")
    func recommendations() {
        let a = item("A", 52, minimum: 48), b = item("B", 36, minimum: 32), c = item("C", 16, minimum: 14)
        let proxy = item("D", 1000, proxy: true)
        let records = [a, b, c, proxy, item("E", 500)]
        let rows = records.enumerated().map { index, value in
            DiskCandidate(recordID: UUID(), name: "X", item: value, age: 120, returning: index == 2,
                          exclusion: index == 4 ? "locked" : nil)
        }
        #expect(DiskCandidate.recommend(rows, gap: 80 * gb) == [a.id, b.id])
        #expect(DiskCandidate.recommend(rows, gap: 0).isEmpty)
        #expect(DiskCandidate.recommend(rows, gap: 1000 * gb) == [a.id,b.id,c.id])
        #expect(SpaceRange([a,b]).minimum == 80 * gb)
        #expect(SpaceRange([a,b]).maximum == 88 * gb)
        #expect(SpaceRange([a,proxy]).minimum == nil)
        #expect(DiskCapacity(available: 20, total: 1000).usage == 0.98)
        #expect(DiskCapacity().usage == nil)
    }

    @Test("资源库与缓存分盘，别名重复项仅展示且不进入批量")
    func attribution() {
        let store = LibraryStore(restoreOnInit: false)
        let disk = URL(fileURLWithPath: "/Volumes/编辑", isDirectory: true)
        let a = item("A", 52), b = item("B", 8)
        let first = record([a,b])
        let location = StorageLocation(volume: disk, uuid: "disk", object: "1/5", verified: true)
        first.inventory.items[a.url] = location
        store.libraries = [first]
        #expect(store.volumeTotals()[disk] == 52 * gb)
        #expect(store.volumeTotals()[first.volumeURL] == 8 * gb)
        #expect(store.diskRows(disk).map(\.id) == [a.id])
        let alias = item("别名", 52)
        let second = record([alias], url: dir.appendingPathComponent("2.fcpbundle"))
        second.inventory.items[alias.url] = location
        store.libraries.append(second)
        store.reconcileSharedCaches()
        #expect(store.diskRows(disk).count == 1)
        #expect(store.diskRows(disk).first?.exclusion != nil)
        #expect(store.totalCleanableSize == 8 * gb)
        #expect(!store.canCleanRecord(second))
        first.isScanning = true
        #expect(store.totalCleanableSize == 0)
    }

    @Test("离线原片只保护关联事件，截断审计扩大保护，移动前重查")
    func protectOffline() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await fixture()
        let plan = try CleanupPlan(scanResult: result, categories: [.proxyMedia])
        try #require(plan.entries.count == 1)
        try FileManager.default.createSymbolicLink(at: lib.appendingPathComponent("A/Original Media/clip"),
            withDestinationURL: dir.appendingPathComponent("offline.mov"))
        let engine = CleanupEngine(isLibraryInUse: { _ in false })
        do {
            try await engine.preflight(plan: plan, verifyContents: false)
            Issue.record("未拦截原片离线")
        } catch CleanupError.originalsUnavailable { }
        let rescanned = try await LibraryScanner().scan(libraryURL: lib)
        let record = LibraryRecord(url: lib)
        record.scanResult = rescanned
        let safe = try record.restrictedPlan(result: rescanned, categories: Set(CacheCategory.cleanableCases))
        #expect(Set(safe.entries.map(\.item.category)) == [.renderFiles, .optimizedMedia])
        #expect(ExternalOriginalMediaSummary(externalSymlinkCount: 201, brokenSymlinkCount: 201).protects(item("C", 2, proxy: true)))
        #expect(FileManager.default.fileExists(atPath: plan.entries[0].id.path))
    }

    @Test("同路径卷身份变化时，即使确认后再次缩小范围也不能继续")
    func rejectReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await fixture()
        let plan = try CleanupPlan(scanResult: result, categories: [.renderFiles])
        let url = try #require(plan.entries.first?.id)
        let locked = plan.bindingVolumes([url.path: "different"]).filtering(keeping: [url])
        let decoded = try JSONDecoder().decode(CleanupPlan.self, from: JSONEncoder().encode(locked))
        do {
            try await CleanupEngine(isLibraryInUse: { _ in false }).preflight(plan: decoded, verifyContents: false)
            Issue.record("替换卷未被拦截")
        } catch CleanupError.volumeOffline { }
    }

    @Test("库和事件保护可重启恢复，并阻断历史请求")
    func persistence() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let preferences = AppPreferencesStore(defaults: defaults)
        let scan = try await fixture()
        let original = LibraryRecord(url: lib)
        original.scanResult = scan
        let before = try original.restrictedPlan(result: scan, categories: [.renderFiles])
        original.editingEvents = ["A"]
        preferences.setProtection(original)
        let restored = LibraryRecord(url: lib)
        restored.scanResult = scan
        preferences.restoreProtection(restored)
        #expect(!restored.permits(before))
        let partial = try restored.restrictedPlan(result: scan, categories: Set(CacheCategory.cleanableCases))
        #expect(partial.entries.map(\.item.eventName) == ["B"])
        restored.editingLock = true
        #expect(!restored.permits(partial))
        #expect(restored.cleanableDisplaySize == 0)
    }

    @Test("清理后的增长只比较相同口径的事件和类别")
    func growth() async {
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = GrowthHistory(directory: dir)
        let a = item("A", 5), b = item("B", 2)
        guard let before = record([a,b]).scanResult, let after = record([b]).scanResult else { return }
        _ = await history.record(before, volumeID: "disk", split: false, moved: [])
        _ = await history.record(after, volumeID: "disk", split: false, moved: [a])
        let changes = await history.record(before, volumeID: "disk", split: false, moved: [])
        #expect(changes.first?.delta == 5 * gb)
        #expect(changes.first?.afterCleanup == true)
        #expect(await history.record(before, volumeID: "other", split: false, moved: []).isEmpty)
    }

    @Test("复扫期间旧结果仅展示且不允许新建清理请求")
    func staleSnapshot() {
        let store = LibraryStore(restoreOnInit: false)
        let r = record([item("A", 52)])
        store.libraries = [r]
        r.isScanning = true
        #expect(r.displaySnapshot != nil)
        #expect(!store.canCleanRecord(r))
        r.scanResult = nil
        r.isScanning = false
        #expect(r.displaySnapshot != nil)
        #expect(store.totalCleanableSize == 0)
        #expect(!store.canCleanRecord(r))
    }

    @Test("独立 APFS 测试卷只把外置渲染目录交给批量预检")
    func externalScope() async throws {
        guard let path = ProcessInfo.processInfo.environment["FCP_PURGE_TEST_VOLUME"], path.hasPrefix("/Volumes/FCPC54-") else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let cache = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: cache) }
        _ = try await fixture()
        let folder = cache.appendingPathComponent("A/Render Files", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 8192).write(to: folder.appendingPathComponent("render"))
        try FileManager.default.createSymbolicLink(at: lib.appendingPathComponent(".fcpcache"), withDestinationURL: cache)
        let result = try await LibraryScanner().scan(libraryURL: lib)
        let items = result.cacheItems.map {
            CacheItem(url: $0.url, category: $0.category, allocatedSize: gb, logicalSize: $0.logicalSize, confidence: .confirmed,
                      ruleID: $0.ruleID, storage: $0.storage, fingerprint: $0.fingerprint)
        }
        let r = record(items)
        r.scanResult = LibraryScanResult(libraryURL: lib, totalAllocatedSize: result.totalAllocatedSize,
            totalLogicalSize: result.totalLogicalSize, coreDataSnapshots: result.coreDataSnapshots,
            cacheItems: items, observedCacheItems: [], protectedItems: [], issues: [])
        r.inventory = await Task.detached { StorageInventory.read(result) }.value
        let store = LibraryStore(restoreOnInit: false, cleanupHistory: CleanupHistoryStore(storageURL: dir.appendingPathComponent("H.json")))
        store.libraries = [r]
        let rows = store.diskRows(root)
        try #require(rows.count == 1)
        #expect(rows.first?.item.storage == .external)
        #expect(store.volumeTotals()[root] == gb)
        store.requestBatchClean(scope: [r.id: Set(rows.map(\.id))])
        let deadline = ContinuousClock.now + .seconds(6)
        while store.isPreflighting && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let confirmation = try #require(store.batchCleanConfirmation)
        #expect(confirmation.blocked.isEmpty)
        let plan = try #require(confirmation.entries.first?.plan)
        #expect(plan.entries.map(\.id) == rows.map(\.id))
        #expect(plan.volumeIDs?[folder.path] == DiskCapacity.read(root).uuid)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: lib.appendingPathComponent("A/Render Files/frame").path))
    }

    @Test("前台剪辑限流不丢任务，结束后恢复额度")
    func adaptiveQueue() throws {
        let queue = LibraryScanQueue()
        let one = LibraryRecord(url: lib)
        let two = LibraryRecord(url: URL(fileURLWithPath: "/Volumes/Test/2.fcpbundle"))
        queue.editingActive = true
        for r in [one, two] { queue.enqueue(r, preserveLastCleanup: false, force: false) }
        let first = try #require(queue.takeNext(preferredID: one.id))
        #expect(queue.takeNext(preferredID: nil) == nil)
        #expect(queue.pendingCount == 1)
        queue.editingActive = false
        queue.finish(first.record)
        #expect(queue.takeNext(preferredID: two.id)?.record === two)
    }

    @Test("按需在隔离的原生窗口渲染总览及批量清单")
    func nativeReview() async throws {
        guard let output = ProcessInfo.processInfo.environment["FCP_REVIEW_SCREENSHOTS"] else { return }
        _ = NSApplication.shared
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(restoreOnInit: false, cleanupHistory: CleanupHistoryStore(storageURL: dir.appendingPathComponent("H.json")))
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let a = record([item("海边夜景", 52, minimum: 48), item("访谈", 36, minimum: 32), item("代理", 24, proxy: true)])
        let b = record([item("主片", 16, minimum: 12)], url: dir.appendingPathComponent("胶片短片.fcpbundle"))
        a.editingEvents = ["代理"]
        store.libraries = [a,b]
        store.diskCapacities = [root: DiskCapacity(available: 20 * gb, total: 1000 * gb)]
        store.preferredDisk = root
        store.batchSelectedIDs = [a.id,b.id]
        let target = URL(fileURLWithPath: output, isDirectory: true)
        for (name, isDark, batch) in [("light",false,false),("dark",true,false),("batch",false,true)] {
            let content = Group {
                if batch { BatchChecklist(store: store) } else { DashboardView(store: store) }
            }.frame(width: 900, height: 530).padding(12).background(AppColor.workspace)
                .environment(\.colorScheme, isDark ? .dark : .light)
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 924, height: 554),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: target.appendingPathComponent(name + ".png"))
        }
    }
}
