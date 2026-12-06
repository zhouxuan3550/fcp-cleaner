import FCPLibraryCleanerCore
import Foundation

/// 每库每日一个体积采样点（UserDefaults JSON），驱动详情页"周增长"徽标与列表"增长最快"标记。
/// 采样来自扫描结果，本模块绝不主动触碰文件系统；清理链路不读取本模块。
enum LibrarySizeTrend {
    struct Sample: Codable, Sendable, Equatable {
        /// 当地日历的当日零点，同日重复扫描覆盖该点。
        var day: Date
        var totalAllocatedSize: Int64
        var cleanableSize: Int64
    }

    private static let storageKey = "librarySizeSamplesV1"
    static let maxSamplesPerLibrary = 90

    /// 周增长基线窗口：取 6 天前或更早的最新样本作基线；基线早于 14 天视为过期，不计算趋势。
    static let baselineMinAge: TimeInterval = 6 * 86_400
    static let baselineMaxAge: TimeInterval = 14 * 86_400

    /// 与扫描缓存共享同一 FNV 路径哈希实现（见 ScanResultCache.stableKey）。
    static func key(for libraryURL: URL) -> String {
        ScanResultCache.stableKey(libraryURL.standardizedFileURL.path)
    }

    static func samples(for libraryURL: URL, defaults: UserDefaults = .standard) -> [Sample] {
        index(defaults)[key(for: libraryURL)] ?? []
    }

    /// 一次解码全部样本后计算多个资源库，避免侧栏刷新时为每一行重复解析整份 JSON。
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

        let key = key(for: libraryURL)

        var list = all[key] ?? []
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
        all[key] = list
        // 生产路径全量重编码可达数百 KB，编码与写入都放后台串行队列
        // （快照按调用顺序入队，末次写入即最新）；注入的测试套件保持
        // 同步写，保证 record() 后立即可读。
        if defaults == UserDefaults.standard {
            // UserDefaults 本身线程安全，仅为跨过 Sendable 边界做一次轻包装。
            let target = UncheckedSendable(defaults)

            let key = storageKey
            // var all 直接入闭包会触发 Swift 6 SendableClosureCaptures 警告；
            // 先固化为不可变快照再交给串行队列。
            let snapshot = all
            persistQueue.async {
                if let data = try? JSONEncoder().encode(snapshot) {
                    target.value.set(data, forKey: key)
                }
            }
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: storageKey)
        }
        lock.lock()
        if defaults == UserDefaults.standard {
            inMemoryCache = all
        }
        lock.unlock()
    }

    /// 移除不再对应任何现役资源库的样本序列（键为路径哈希无法反查，按集合差清理）。
    /// 现役序列一律保留；无孤儿时不动存储。
    static func prune(keepingKeys keys: Set<String>, defaults: UserDefaults = .standard) {
        var all = index(defaults)

        let orphans = all.keys.filter { !keys.contains($0) }
        guard !orphans.isEmpty else { return }
        for key in orphans {
            all.removeValue(forKey: key)
        }
        lock.lock()
        if defaults == UserDefaults.standard {
            inMemoryCache = all
        }
        lock.unlock()
        if let data = try? JSONEncoder().encode(all) {
            if defaults == UserDefaults.standard {
                let target = UncheckedSendable(defaults)

                let key = storageKey
                persistQueue.async {
                    target.value.set(data, forKey: key)
                }
            } else {
                defaults.set(data, forKey: storageKey)
            }
        }
    }

    private static let persistQueue = DispatchQueue(label: "com.fcpcleaner.library-size-trend", qos: .utility)

    private struct UncheckedSendable<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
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

    private static let lock = NSLock()
    private nonisolated(unsafe) static var inMemoryCache: [String: [Sample]]?

    private static func index(_ defaults: UserDefaults) -> [String: [Sample]] {
        lock.lock()
        defer { lock.unlock() }
        if defaults == UserDefaults.standard, let cached = inMemoryCache {
            return cached
        }
        guard let data = defaults.data(forKey: storageKey),
            let decoded = try? JSONDecoder().decode([String: [Sample]].self, from: data)
        else {
            if defaults == UserDefaults.standard { inMemoryCache = [:] }
            return [:]
        }
        if defaults == UserDefaults.standard {
            inMemoryCache = decoded
        }
        return decoded
    }
}
