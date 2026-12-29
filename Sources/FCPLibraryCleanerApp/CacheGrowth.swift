// [INPUT]: 通过校验的扫描汇总、清理回执、来源卷和分类模式。
// [OUTPUT]: 相同口径的增长条目，区分上次扫描与清理后增长。
// [POS]: 只保留汇总，不持久化逐帧文件路径。所有文件存取在 actor 内进行。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import FCPLibraryCleanerCore
import Foundation

struct GrowthKey: Hashable, Codable, Sendable {
    let event: String?
    let category: CacheCategory
    init(_ item: CacheItem) { event = item.eventName; category = item.category }
}

struct CacheGrowth: Identifiable, Sendable {
    let key: GrowthKey
    let delta: Int64
    let since: Date
    let afterCleanup: Bool
    var id: GrowthKey { key }
}

actor GrowthHistory {
    static let shared = GrowthHistory()
    private let directory: URL
    init(directory: URL = AppStateDirectory.defaultDirectory) { self.directory = directory }

    struct Sample: Codable, Sendable {
        let date: Date
        let scope: String
        let totals: [GrowthKey: Int64]
    }
    private struct History: Codable {
        let last: Sample
        var cleaned: [GrowthKey: Sample]
    }

    static func compare(_ latest: Sample, with previous: Sample?, cleaned: [GrowthKey: Sample]) -> [CacheGrowth] {
        latest.totals.compactMap { key, value -> CacheGrowth? in
            let base = cleaned[key] ?? previous
            guard let base, base.scope == latest.scope, base.date < latest.date else { return nil }
            let delta = value - (base.totals[key] ?? 0)
            return delta > 0 ? CacheGrowth(key: key, delta: delta, since: base.date, afterCleanup: cleaned[key] != nil) : nil
        }.sorted { $0.delta > $1.delta }
    }

    func record(_ result: LibraryScanResult, volumeID: String?, split: Bool, moved: [CacheItem]) -> [CacheGrowth] {
        let key = ScanResultCache.stableKey(result.libraryURL.standardizedFileURL.path)
        let path = directory.appendingPathComponent("growth-\(key).plist")
        let prior = (try? Data(contentsOf: path)).flatMap { try? PropertyListDecoder().decode(History.self, from: $0) }
        guard let volumeID, result.issues.isEmpty, result.externalOriginalMedia?.incomplete != true else { return [] }
        var totals: [GrowthKey: Int64] = [:]
        for item in result.cacheItems where item.confidence == .confirmed { totals[GrowthKey(item), default: 0] += item.allocatedSize }
        let now = Date()
        let scope = "\(volumeID)/\(split)"
        let latest = Sample(date: now, scope: scope, totals: totals)
        var cleaned = prior?.cleaned.filter { $0.value.scope == scope && now.timeIntervalSince($0.value.date) < 90 * 86400 } ?? [:]
        for item in moved {
            let key = GrowthKey(item)
            cleaned[key] = Sample(date: now, scope: scope, totals: [key: totals[key] ?? 0])
        }
        let changes = Self.compare(latest, with: prior?.last, cleaned: cleaned)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(History(last: latest, cleaned: cleaned)).write(to: path, options: .atomic)
        } catch { return changes }
        return changes
    }
}
