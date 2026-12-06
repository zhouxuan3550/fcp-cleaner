// [INPUT]: 资源库与工作目录的存档元数据、安全作用域书签。
// [OUTPUT]: 后台并行解析 / 创建书签；主线程只做安全域副作用与数据交接。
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
    private static let storageKey = "recentLibraryBookmarks"
    private static let workDirectoryStorageKey = "workDirectoryBookmarks"

    /// 活跃安全作用域簿记：key = 条目标准化 URL，value = 实际调用
    /// startAccessing 的解析 URL（外置卷场景两者可能不同）。
    private var activeScopes: [URL: URL] = [:]
    private var libraryBookmarkData: [URL: Data] = [:]
    private var workDirectoryBookmarkData: [URL: Data] = [:]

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

    // MARK: - 恢复

    /// 启动恢复资源库书签。解析与卷信息探测是磁盘读（休眠机械盘 / 网络卷可达数秒），
    /// 在后台并行完成；主线程只做安全域副作用与数据交接——不再干等。
    func resolveStoredLibraries() async -> [RestoredLibrary] {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
            let bookmarks = try? JSONDecoder().decode([StoredBookmark].self, from: data),
            !bookmarks.isEmpty
        else {
            return []
        }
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

    /// 归档资源库书签。新条目 / 被替换条目的书签需要现场创建（磁盘读）——放后台；
    /// 其余条目复用内存里缓存的书签数据。安全作用域在主线程先行开启。
    func save(_ metadata: [RecentLibraryMetadata], replacementURLs: [URL: URL] = [:]) async {
        libraryArchiveGeneration += 1
        let generation = libraryArchiveGeneration
        let entries = archiveEntries(metadata, replacementURLs: replacementURLs, cache: libraryBookmarkData)
        let created = await Task.detached(priority: .userInitiated) {
            Self.createBookmarkData(for: entries)
        }.value
        guard generation == libraryArchiveGeneration else { return }
        commitLibraryArchive(entries, created: created)
    }

    /// 应用退出路径：必须同步完成，允许短暂占用主线程。
    func saveSynchronously(_ metadata: [RecentLibraryMetadata], replacementURLs: [URL: URL] = [:]) {
        libraryArchiveGeneration += 1
        let entries = archiveEntries(metadata, replacementURLs: replacementURLs, cache: libraryBookmarkData)
        commitLibraryArchive(entries, created: Self.createBookmarkData(for: entries))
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

    private func commitLibraryArchive(_ entries: [ArchiveEntry], created: [URL: Data]) {
        var retained: [URL: Data] = [:]
        let stored: [StoredBookmark] = entries.compactMap { entry in
            guard let metadata = entry.metadata, let data = entry.existing ?? created[entry.key] else { return nil }
            retained[entry.key] = data
            return StoredBookmark(data: data, metadata: metadata)
        }
        libraryBookmarkData = retained
        UserDefaults.standard.set(try? JSONEncoder().encode(stored), forKey: Self.storageKey)
    }

    // MARK: - 归档（工作目录）

    /// 启动恢复工作目录书签；解析在后台并行完成，主线程只做安全域副作用。
    func resolveStoredWorkDirectories() async -> [URL] {
        guard let data = UserDefaults.standard.data(forKey: Self.workDirectoryStorageKey),
            let bookmarks = try? JSONDecoder().decode([StoredURLBookmark].self, from: data),
            !bookmarks.isEmpty
        else {
            return []
        }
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
            // 缓存沿用存档里的书签数据：后续归档直接复用，不必重新创建。
            workDirectoryBookmarkData[standardizedURL] = item.data
            urls.append(standardizedURL)
        }
        return urls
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

    /// 归档工作目录书签；新条目的书签在后台创建。
    func saveWorkDirectories(_ urls: [URL]) async {
        workDirectoryArchiveGeneration += 1
        let generation = workDirectoryArchiveGeneration
        let entries = workDirectoryEntries(urls)
        let created = await Task.detached(priority: .userInitiated) {
            Self.createBookmarkData(for: entries)
        }.value
        guard generation == workDirectoryArchiveGeneration else { return }
        commitWorkDirectoryArchive(entries, created: created)
    }

    /// 应用退出路径：必须同步完成。
    func saveWorkDirectoriesSynchronously(_ urls: [URL]) {
        workDirectoryArchiveGeneration += 1
        let entries = workDirectoryEntries(urls)
        commitWorkDirectoryArchive(entries, created: Self.createBookmarkData(for: entries))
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

    private func commitWorkDirectoryArchive(_ entries: [ArchiveEntry], created: [URL: Data]) {
        var retained: [URL: Data] = [:]
        let stored: [StoredURLBookmark] = entries.compactMap { entry in
            guard let data = entry.existing ?? created[entry.key] else { return nil }
            retained[entry.key] = data
            return StoredURLBookmark(data: data)
        }
        workDirectoryBookmarkData = retained
        UserDefaults.standard.set(try? JSONEncoder().encode(stored), forKey: Self.workDirectoryStorageKey)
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

    /// 诊断包用：书签健康度的只读快照。
    func statusReport() -> BookmarkStatusReport {
        BookmarkStatusReport(
            libraryBookmarkCount: libraryBookmarkData.count,
            workDirectoryBookmarkCount: workDirectoryBookmarkData.count,
            storedLibraryArchiveBytes: UserDefaults.standard.data(forKey: Self.storageKey)?.count,
            storedWorkDirectoryArchiveBytes: UserDefaults.standard.data(forKey: Self.workDirectoryStorageKey)?.count
        )
    }
}
