// [INPUT]: 扫描结果产出的体积样本；旧版 UserDefaults 键用于一次性无缝迁移。
// [OUTPUT]: 每库每日体积采样序列（State/LibrarySizeSamplesV1.plist）与周增长计算。
// [POS]: App 趋势分析持久化层；绝不主动触碰资源库文件系统，清理链路不读取本模块。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization

/// 每库每日一个体积采样点，驱动详情页"周增长"徽标与列表"增长最快"标记。
/// 生产数据落盘至 `Application Support/com.fcpcleaner.app/State/LibrarySizeSamplesV1.plist`
///（binary plist + `AtomicFileStore` 防抖写入），首次加载时自动从旧版 UserDefaults 迁移。
enum LibrarySizeTrend {
    struct Sample: Codable, Sendable, Equatable {
        /// 当地日历的当日零点，同日重复扫描覆盖该点。
        var day: Date
        var totalAllocatedSize: Int64
        var cleanableSize: Int64
    }

    static let legacyStorageKey = "librarySizeSamplesV1"
    static let fileName = "LibrarySizeSamplesV1.plist"
    static let maxSamplesPerLibrary = 90

    /// 周增长基线窗口：取 6 天前或更早的最新样本作基线；基线早于 14 天视为过期，不计算趋势。
    static let baselineMinAge: TimeInterval = 6 * 86_400
    static let baselineMaxAge: TimeInterval = 14 * 86_400

    private static let cache = Mutex<[String: [Sample]]?>(nil)
    private static let defaultStore = AtomicFileStore<[String: [Sample]]>(
        url: AppStateDirectory.fileURL(fileName),
        format: .binaryPlist,
        debounce: .milliseconds(300)
    )

    /// 与扫描缓存共享同一 FNV 路径哈希实现（见 ScanResultCache.stableKey）。
    static func key(for libraryURL: URL) -> String {
        ScanResultCache.stableKey(libraryURL.standardizedFileURL.path)
    }

    static func samples(for libraryURL: URL, defaults: UserDefaults = .standard) -> [Sample] {
        index(defaults)[key(for: libraryURL)] ?? []
    }

    /// 一次解码全部样本后计算多个资源库，避免侧栏刷新时为每一行重复解析。
    static func weeklyGrowthByLibrary(
        _ libraryURLs: [URL],
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) -> [URL: Int64] {
        let all = index(defaults)
        return libraryURLs.reduce(into: [:]) { result, url in
            guard let growth = weeklyGrowth(samples: all[key(for: url)] ?? [], now: now) else { return }
            result[url.standardizedFileURL] = growth
        }
    }

    static func record(
        libraryURL: URL,
        totalAllocatedSize: Int64,
        cleanableSize: Int64,
        now: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        var all = index(defaults)
        let entryKey = key(for: libraryURL)
        var list = all[entryKey] ?? []
        let day = Calendar.current.startOfDay(for: now)

        let sample = Sample(day: day, totalAllocatedSize: totalAllocatedSize, cleanableSize: cleanableSize)
        if let lastIndex = list.indices.last, list[lastIndex].day == day {
            list[lastIndex] = sample
        } else {
            list.append(sample)
        }
        if list.count > maxSamplesPerLibrary {
            list.removeFirst(list.count - maxSamplesPerLibrary)
        }
        all[entryKey] = list
        persist(all, defaults: defaults)
    }

    /// 移除不再对应任何现役资源库的样本序列（键为路径哈希无法反查，按集合差清理）。
    /// 现役序列一律保留；无孤儿时不动存储。
    static func prune(keepingKeys keys: Set<String>, defaults: UserDefaults = .standard) {
        var all = index(defaults)
        let orphans = all.keys.filter { !keys.contains($0) }
        guard !orphans.isEmpty else { return }
        for orphan in orphans {
            all.removeValue(forKey: orphan)
        }
        persist(all, defaults: defaults)
    }

    /// 周增长：最新样本 − 基线样本（总分配体积）。样本不足或基线过期返回 nil。
    static func weeklyGrowth(samples: [Sample], now: Date = Date()) -> Int64? {
        guard let current = samples.max(by: { $0.day < $1.day }) else { return nil }
        let cutoff = now.addingTimeInterval(-baselineMinAge)
        let staleLimit = Calendar.current.startOfDay(for: now.addingTimeInterval(-baselineMaxAge))
        guard let baseline = samples.filter({ $0.day <= cutoff }).max(by: { $0.day < $1.day }),
            baseline.day >= staleLimit
        else { return nil }
        return current.totalAllocatedSize - baseline.totalAllocatedSize
    }

    /// 加载文件状态；文件不存在时从旧版 UserDefaults 一次性迁移并移除旧键。
    static func loadOrMigrate(fileURL: URL, legacyDefaults: UserDefaults) -> [String: [Sample]] {
        if let data = try? Data(contentsOf: fileURL),
            let decoded = try? PropertyListDecoder().decode([String: [Sample]].self, from: data)
        {
            return decoded
        }
        if let legacyData = legacyDefaults.data(forKey: legacyStorageKey),
            let migrated = try? JSONDecoder().decode([String: [Sample]].self, from: legacyData)
        {
            saveSynchronously(migrated, to: fileURL)
            legacyDefaults.removeObject(forKey: legacyStorageKey)
            return migrated
        }
        return [:]
    }

    static func saveSynchronously(_ all: [String: [Sample]], to fileURL: URL) {
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(all)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // 趋势采样写入失败不得影响扫描与清理。
        }
    }

    private static func persist(_ all: [String: [Sample]], defaults: UserDefaults) {
        if defaults == UserDefaults.standard {
            cache.withLock { $0 = all }
            defaultStore.schedule(all)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: legacyStorageKey)
        }
    }

    private static func index(_ defaults: UserDefaults) -> [String: [Sample]] {
        if defaults == UserDefaults.standard {
            if let cached = cache.withLock({ $0 }) {
                return cached
            }
            let loaded = loadOrMigrate(
                fileURL: AppStateDirectory.fileURL(fileName),
                legacyDefaults: .standard
            )
            cache.withLock { $0 = loaded }
            return loaded
        }
        guard let data = defaults.data(forKey: legacyStorageKey),
            let decoded = try? JSONDecoder().decode([String: [Sample]].self, from: data)
        else {
            return [:]
        }
        return decoded
    }
}
