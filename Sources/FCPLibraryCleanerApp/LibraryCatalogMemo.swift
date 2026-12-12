// [INPUT]: 资源库列表、筛选/排序条件与条目轻量状态指纹。
// [OUTPUT]: 零脏风险的派生列表与计数 memoization（CatalogFilterMemo），避免单帧重复排序和字符串比较。
// [POS]: 支撑 LibraryStore+Filtering；在 100+ 资源库场景下大幅降低重复筛选/排序开销。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

@MainActor
final class CatalogFilterMemo {
    struct FilterSignature: Equatable {
        let libraryFilter: LibraryFilter
        let inactivityFilter: InactivityFilter
        let selectedVolumeURL: URL?
        let librarySort: LibrarySort
        let searchText: String
        let ignoredDirectoryCount: Int
        let recordsHash: Int
    }

    struct CountsSignature: Equatable {
        let inactivityFilter: InactivityFilter
        let ignoredDirectoryCount: Int
        let recordsHash: Int
    }

    private var cachedFiltered: (signature: FilterSignature, records: [LibraryRecord])?
    private var cachedCounts: (signature: CountsSignature, counts: [LibraryFilter: Int])?
    private var inactivityCutoffCache: (filter: InactivityFilter, computedAt: Date, cutoff: Date)?

    /// 仅在测试/诊断中观测缓存命中情况。
    private(set) var filterComputeCount = 0
    private(set) var countsComputeCount = 0

    func inactivityCutoff(for filter: InactivityFilter, now: Date = Date()) -> Date? {
        guard filter != .all else { return nil }
        if let cached = inactivityCutoffCache,
            cached.filter == filter,
            abs(now.timeIntervalSince(cached.computedAt)) < 60
        {
            return cached.cutoff
        }
        let cutoff = Calendar.current.date(byAdding: .day, value: -filter.rawValue, to: now) ?? now
        inactivityCutoffCache = (filter, now, cutoff)
        return cutoff
    }

    func filtered(
        signature: FilterSignature,
        compute: () -> [LibraryRecord]
    ) -> [LibraryRecord] {
        if let cached = cachedFiltered, cached.signature == signature {
            return cached.records
        }
        let result = compute()
        filterComputeCount += 1
        cachedFiltered = (signature, result)
        return result
    }

    func counts(
        signature: CountsSignature,
        compute: () -> [LibraryFilter: Int]
    ) -> [LibraryFilter: Int] {
        if let cached = cachedCounts, cached.signature == signature {
            return cached.counts
        }
        let result = compute()
        countsComputeCount += 1
        cachedCounts = (signature, result)
        return result
    }

    /// 计算全量记录影响分组/筛选/排序字段的轻量值哈希（零字符串分配）。
    static func recordsHash(
        _ libraries: [LibraryRecord],
        ignoredDirectories: [String],
        cleanableSize: (LibraryRecord) -> Int64
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(libraries.count)
        for dir in ignoredDirectories {
            hasher.combine(dir)
        }
        for record in libraries {
            hasher.combine(record.id)
            hasher.combine(record.isScanning)
            hasher.combine(record.isQueued)
            hasher.combine(cleanableSize(record))
            hasher.combine(record.volumeURL)
            hasher.combine(record.lastActivity)
            hasher.combine(record.ignoredUntil)
            hasher.combine(record.displayName)
        }
        return hasher.finalize()
    }
}
