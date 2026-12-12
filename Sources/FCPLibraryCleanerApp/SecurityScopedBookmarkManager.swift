// [INPUT]: 资源库与工作目录的存档元数据、安全作用域书签；旧版 UserDefaults 键用于一次性无缝迁移。
// [OUTPUT]: 后台并行解析 / 创建书签并落盘至 State/*.plist（binary plist）；主线程只做安全域副作用与数据交接。
// [POS]: App 启动恢复与归档持久化；被 LibraryStore 持有。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization

struct RecentLibraryMetadata: Codable, Sendable {
    let url: URL
    let lastScanned: Date?
    let totalAllocatedSize: Int64?
    let cleanableSize: Int64?
    let lastActivity: Date?
    var discoverySourceRaw: String? = nil

    /// 存档时的卷 UUID：恢复时若当前同路径挂载的是另一块盘，则拒绝复活条目。
    var volumeUUIDRaw: String? = nil

    /// 「稍后提醒」到期时间；旧档案缺字段按 nil 解码，向后兼容。
    var ignoredUntil: Date? = nil
}

struct RestoredLibrary: Sendable {
    let metadata: RecentLibraryMetadata

    /// 后台解析书签时顺带取齐的卷信息与活动时间；主线程建档零文件系统调用。
    var prefetched: ValidatedLibraryCandidate? = nil
}

/// 一次归档的条目：复用缓存的书签数据，或为 `accessURL` 现场创建。
private struct ArchiveEntry: Sendable {
    let key: URL
    let metadata: RecentLibraryMetadata?
    let existing: Data?
    /// 非 nil 表示需要为这个 URL 现场创建书签。
    let accessURL: URL?
}

@MainActor
final class SecurityScopedBookmarkManager {
    static let legacyLibraryStorageKey = "recentLibraryBookmarks"
    static let legacyWorkDirectoryStorageKey = "workDirectoryBookmarks"
    static let libraryFileName = "RecentLibraryBookmarks.plist"
    static let workDirectoryFileName = "WorkDirectoryBookmarks.plist"

    private let libraryFileURL: URL
    private let workDirectoryFileURL: URL
    private let legacyDefaults: UserDefaults
    private let libraryStore: AtomicFileStore<[StoredBookmark]>
    private let workDirectoryStore: AtomicFileStore<[StoredURLBookmark]>

    /// 活跃安全作用域簿记：key = 条目标准化 URL，value = 实际调用
    /// startAccessing 的解析 URL（外置卷场景两者可能不同）。
    private var activeScopes: [URL: URL] = [:]
    private var libraryBookmarkData: [URL: Data] = [:]
    private var workDirectoryBookmarkData: [URL: Data] = [:]
    private var lastLibraryArchiveBytes: Int?
    private var lastWorkDirectoryArchiveBytes: Int?

    /// 归档代次：异步创建书签期间若有更新的归档请求，旧请求的结果直接作废，
    /// 保证落盘的永远是最新状态（不会出现旧状态后到覆盖新状态）。
    private var libraryArchiveGeneration = 0
    private var workDirectoryArchiveGeneration = 0

    private struct StoredBookmark: Codable, Sendable {
        let data: Data
        let metadata: RecentLibraryMetadata
    }

    private struct StoredURLBookmark: Codable, Sendable {
        let data: Data
    }

    private struct ResolvedBookmark: Sendable {
        let metadata: RecentLibraryMetadata
        let securityURL: URL
        let bookmarkData: Data
        let volume: VolumeMetadata
    }

    init(
        stateDirectory: URL = AppStateDirectory.defaultDirectory,
        legacyDefaults: UserDefaults = .standard
    ) {
        let libraryURL = AppStateDirectory.fileURL(Self.libraryFileName, in: stateDirectory)
        let workDirURL = AppStateDirectory.fileURL(Self.workDirectoryFileName, in: stateDirectory)
        self.libraryFileURL = libraryURL
        self.workDirectoryFileURL = workDirURL
        self.legacyDefaults = legacyDefaults
        self.libraryStore = AtomicFileStore<[StoredBookmark]>(url: libraryURL, format: .binaryPlist)
        self.workDirectoryStore = AtomicFileStore<[StoredURLBookmark]>(url: workDirURL, format: .binaryPlist)
    }

    // MARK: - 恢复

    /// 启动恢复资源库书签。文件读取、一次性旧版迁移、书签解析与卷信息探测全部在后台完成，
    /// 主线程只做安全域副作用与数据交接。
    func resolveStoredLibraries() async -> [RestoredLibrary] {
        let fileURL = libraryFileURL
        let legacyData = legacyDefaults.data(forKey: Self.legacyLibraryStorageKey)
        let (bookmarks, migrated, archiveBytes) = await Task.detached(priority: .userInitiated) {
            Self.loadOrMigrateLibraryBookmarks(fileURL: fileURL, legacyJSON: legacyData)
        }.value
        if migrated {
            legacyDefaults.removeObject(forKey: Self.legacyLibraryStorageKey)
        }
        lastLibraryArchiveBytes = archiveBytes
        guard !bookmarks.isEmpty else { return [] }

        let resolved = await Task.detached(priority: .userInitiated) { () -> [ResolvedBookmark] in
            let slots = Mutex<[ResolvedBookmark?]>(Array(repeating: nil, count: bookmarks.count))
            DispatchQueue.concurrentPerform(iterations: bookmarks.count) { index in
                slots.withLock { $0[index] = Self.resolveBookmark(bookmarks[index]) }
            }
            return slots.withLock { $0.compactMap { $0 } }
        }.value

        var restored: [RestoredLibrary] = []
        for item in resolved {
            beginAccess(securityURL: item.securityURL, key: item.metadata.url)
            libraryBookmarkData[item.metadata.url] = item.bookmarkData
            restored.append(
                RestoredLibrary(
                    metadata: item.metadata,
                    prefetched: ValidatedLibraryCandidate(url: item.metadata.url, metadata: item.volume)
                )
            )
        }
        return restored
    }

    nonisolated private static func loadOrMigrateLibraryBookmarks(
        fileURL: URL, legacyJSON: Data?
    ) -> (bookmarks: [StoredBookmark], migrated: Bool, bytes: Int?) {
        if let data = try? Data(contentsOf: fileURL),
            let decoded = try? PropertyListDecoder().decode([StoredBookmark].self, from: data)
        {
            return (decoded, false, data.count)
        }
        if let legacyJSON,
            let decoded = try? JSONDecoder().decode([StoredBookmark].self, from: legacyJSON)
        {
            let bytes = writeBinaryPlistSynchronously(decoded, to: fileURL)
            return (decoded, true, bytes ?? legacyJSON.count)
        }
        return ([], false, nil)
    }

    /// 纯解析，无共享状态：书签还原、卷信息、数据库时间戳都在调用线程完成。
    nonisolated private static func resolveBookmark(_ bookmark: StoredBookmark) -> ResolvedBookmark? {
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark.data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), !stale
        else { return nil }

        let standardizedURL = url.standardizedFileURL
        return ResolvedBookmark(
            metadata: RecentLibraryMetadata(
                url: standardizedURL,
                lastScanned: bookmark.metadata.lastScanned,
                totalAllocatedSize: bookmark.metadata.totalAllocatedSize,
                cleanableSize: bookmark.metadata.cleanableSize,
                lastActivity: bookmark.metadata.lastActivity,
                discoverySourceRaw: bookmark.metadata.discoverySourceRaw,
                volumeUUIDRaw: bookmark.metadata.volumeUUIDRaw,
                ignoredUntil: bookmark.metadata.ignoredUntil
            ),
            securityURL: url,
            bookmarkData: bookmark.data,
            volume: VolumeMetadataPrefetcher.metadata(for: standardizedURL)
        )
    }

    // MARK: - 归档（资源库）

    /// 归档资源库书签。新条目 / 被替换条目的书签创建与落盘均在后台完成；
    /// 其余条目复用内存缓存的书签数据。安全作用域在主线程先行开启。
    func save(_ metadata: [RecentLibraryMetadata], replacementURLs: [URL: URL] = [:]) async {
        libraryArchiveGeneration += 1
        let generation = libraryArchiveGeneration
        let entries = archiveEntries(metadata, replacementURLs: replacementURLs, cache: libraryBookmarkData)
        let created = await Task.detached(priority: .userInitiated) {
            Self.createBookmarkData(for: entries)
        }.value
        guard generation == libraryArchiveGeneration else { return }
        let stored = buildLibraryArchive(entries, created: created)
        try? await libraryStore.save(stored)
        guard generation == libraryArchiveGeneration else { return }
        lastLibraryArchiveBytes = encodedBinarySize(stored)
    }

    /// 应用退出路径：必须同步完成，允许短暂占用主线程。
    func saveSynchronously(_ metadata: [RecentLibraryMetadata], replacementURLs: [URL: URL] = [:]) {
        libraryArchiveGeneration += 1
        let entries = archiveEntries(metadata, replacementURLs: replacementURLs, cache: libraryBookmarkData)
        let stored = buildLibraryArchive(entries, created: Self.createBookmarkData(for: entries))
        lastLibraryArchiveBytes = Self.writeBinaryPlistSynchronously(stored, to: libraryFileURL)
    }

    private func archiveEntries(
        _ metadata: [RecentLibraryMetadata], replacementURLs: [URL: URL], cache: [URL: Data]
    ) -> [ArchiveEntry] {
        metadata.map { entry in
            let key = entry.url.standardizedFileURL
            if replacementURLs[key] == nil, let cached = cache[key] {
                return ArchiveEntry(key: key, metadata: entry, existing: cached, accessURL: nil)
            }
            let accessURL = replacementURLs[key]?.standardizedFileURL ?? key
            beginAccess(securityURL: accessURL, key: key)
            return ArchiveEntry(key: key, metadata: entry, existing: nil, accessURL: accessURL)
        }
    }

    nonisolated private static func createBookmarkData(for entries: [ArchiveEntry]) -> [URL: Data] {
        var created: [URL: Data] = [:]
        for entry in entries {
            guard let accessURL = entry.accessURL,
                let data = try? accessURL.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            else { continue }
            created[entry.key] = data
        }
        return created
    }

    private func buildLibraryArchive(_ entries: [ArchiveEntry], created: [URL: Data]) -> [StoredBookmark] {
        var retained: [URL: Data] = [:]
        let stored: [StoredBookmark] = entries.compactMap { entry in
            guard let metadata = entry.metadata, let data = entry.existing ?? created[entry.key] else { return nil }
            retained[entry.key] = data
            return StoredBookmark(data: data, metadata: metadata)
        }
        libraryBookmarkData = retained
        return stored
    }

    // MARK: - 归档（工作目录）

    /// 启动恢复工作目录书签；读取、迁移与解析在后台并行完成，主线程只做安全域副作用。
    func resolveStoredWorkDirectories() async -> [URL] {
        let fileURL = workDirectoryFileURL
        let legacyData = legacyDefaults.data(forKey: Self.legacyWorkDirectoryStorageKey)
        let (bookmarks, migrated, archiveBytes) = await Task.detached(priority: .userInitiated) {
            Self.loadOrMigrateWorkDirectoryBookmarks(fileURL: fileURL, legacyJSON: legacyData)
        }.value
        if migrated {
            legacyDefaults.removeObject(forKey: Self.legacyWorkDirectoryStorageKey)
        }
        lastWorkDirectoryArchiveBytes = archiveBytes
        guard !bookmarks.isEmpty else { return [] }

        let resolved = await Task.detached(priority: .userInitiated) { () -> [(url: URL, data: Data)] in
            let slots = Mutex<[(url: URL, data: Data)?]>(Array(repeating: nil, count: bookmarks.count))
            DispatchQueue.concurrentPerform(iterations: bookmarks.count) { index in
                slots.withLock { $0[index] = Self.resolveURLBookmark(bookmarks[index]) }
            }
            return slots.withLock { $0.compactMap { $0 } }
        }.value

        var urls: [URL] = []
        for item in resolved {
            let standardizedURL = item.url.standardizedFileURL
            beginAccess(securityURL: item.url, key: standardizedURL)
            workDirectoryBookmarkData[standardizedURL] = item.data
            urls.append(standardizedURL)
        }
        return urls
    }

    nonisolated private static func loadOrMigrateWorkDirectoryBookmarks(
        fileURL: URL, legacyJSON: Data?
    ) -> (bookmarks: [StoredURLBookmark], migrated: Bool, bytes: Int?) {
        if let data = try? Data(contentsOf: fileURL),
            let decoded = try? PropertyListDecoder().decode([StoredURLBookmark].self, from: data)
        {
            return (decoded, false, data.count)
        }
        if let legacyJSON,
            let decoded = try? JSONDecoder().decode([StoredURLBookmark].self, from: legacyJSON)
        {
            let bytes = writeBinaryPlistSynchronously(decoded, to: fileURL)
            return (decoded, true, bytes ?? legacyJSON.count)
        }
        return ([], false, nil)
    }

    nonisolated private static func resolveURLBookmark(_ bookmark: StoredURLBookmark) -> (url: URL, data: Data)? {
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark.data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ), !stale
        else { return nil }
        return (url, bookmark.data)
    }

    /// 归档工作目录书签；新条目的书签创建与落盘均在后台完成。
    func saveWorkDirectories(_ urls: [URL]) async {
        workDirectoryArchiveGeneration += 1
        let generation = workDirectoryArchiveGeneration
        let entries = workDirectoryEntries(urls)
        let created = await Task.detached(priority: .userInitiated) {
            Self.createBookmarkData(for: entries)
        }.value
        guard generation == workDirectoryArchiveGeneration else { return }
        let stored = buildWorkDirectoryArchive(entries, created: created)
        try? await workDirectoryStore.save(stored)
        guard generation == workDirectoryArchiveGeneration else { return }
        lastWorkDirectoryArchiveBytes = encodedBinarySize(stored)
    }

    /// 应用退出路径：必须同步完成。
    func saveWorkDirectoriesSynchronously(_ urls: [URL]) {
        workDirectoryArchiveGeneration += 1
        let entries = workDirectoryEntries(urls)
        let stored = buildWorkDirectoryArchive(entries, created: Self.createBookmarkData(for: entries))
        lastWorkDirectoryArchiveBytes = Self.writeBinaryPlistSynchronously(stored, to: workDirectoryFileURL)
    }

    private func workDirectoryEntries(_ urls: [URL]) -> [ArchiveEntry] {
        urls.map { url in
            let key = url.standardizedFileURL
            if let cached = workDirectoryBookmarkData[key] {
                return ArchiveEntry(key: key, metadata: nil, existing: cached, accessURL: nil)
            }
            beginAccess(securityURL: key, key: key)
            return ArchiveEntry(key: key, metadata: nil, existing: nil, accessURL: key)
        }
    }

    private func buildWorkDirectoryArchive(_ entries: [ArchiveEntry], created: [URL: Data]) -> [StoredURLBookmark] {
        var retained: [URL: Data] = [:]
        let stored: [StoredURLBookmark] = entries.compactMap { entry in
            guard let data = entry.existing ?? created[entry.key] else { return nil }
            retained[entry.key] = data
            return StoredURLBookmark(data: data)
        }
        workDirectoryBookmarkData = retained
        return stored
    }

    nonisolated private static func writeBinaryPlistSynchronously<T: Encodable>(_ value: T, to url: URL) -> Int? {
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(value)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return data.count
        } catch {
            return nil
        }
    }

    private func encodedBinarySize<T: Encodable>(_ value: T) -> Int? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return (try? encoder.encode(value))?.count
    }

    // MARK: - 安全作用域

    /// 幂等开启安全作用域：同一 key 已开启则跳过。startAccessing 是引用
    /// 计数的，重复 start 必须配对 stop 才不泄漏；应用语义上作用域随
    /// 条目存在，因此去重开启、条目移除/替换时经 endAccess 成对关闭。
    private func beginAccess(securityURL: URL, key url: URL) {
        guard activeScopes[url] == nil,
            securityURL.startAccessingSecurityScopedResource()
        else { return }
        activeScopes[url] = securityURL
    }

    /// 条目被移除时关闭其安全作用域；未开启的 key 是无害 no-op。
    func endAccess(key url: URL) {
        guard let securityURL = activeScopes.removeValue(forKey: url) else { return }
        securityURL.stopAccessingSecurityScopedResource()
    }

    // MARK: - 诊断

    /// 诊断包用：书签健康度的只读快照（零磁盘 I/O）。
    func statusReport() -> BookmarkStatusReport {
        BookmarkStatusReport(
            libraryBookmarkCount: libraryBookmarkData.count,
            workDirectoryBookmarkCount: workDirectoryBookmarkData.count,
            storedLibraryArchiveBytes: lastLibraryArchiveBytes,
            storedWorkDirectoryArchiveBytes: lastWorkDirectoryArchiveBytes
        )
    }
}
