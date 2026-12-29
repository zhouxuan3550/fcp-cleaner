// [INPUT]: Core 候选、卷与目录身份、原片审计、剪辑保护和最近增长。
// [OUTPUT]: 只读盘归属、收益排序、空间区间与可执行范围。
// [POS]: App 共用的统计与清理范围策略。不会移动文件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import Darwin
import Foundation
import FCPLibraryCleanerCore

struct StorageLocation: Sendable, Equatable {
    let volume: URL
    let uuid: String?
    let object: String
    let verified: Bool

    static func resolve(_ url: URL) -> Self {
        let path = url.standardizedFileURL.path
        let values = try? url.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
        let root = values?.volume ?? VolumeMetadata.derived(fromPath: path).volumeURL
        var info = stat()
        let verified = values?.volume != nil && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
        return Self(volume: root.standardizedFileURL, uuid: values?.volumeUUIDString,
                    object: verified ? "\(info.st_dev)/\(info.st_ino)" : path, verified: verified)
    }
}

struct StorageInventory: Sendable {
    var items: [URL: StorageLocation] = [:]
    var origins: [URL: Int] = [:]
    var externalRoot: URL?
    var dependencies: [URL: String] = [:]

    static func read(_ result: LibraryScanResult) -> Self {
        var inventory = Self()
        for item in result.cacheItems {
            let location = StorageLocation.resolve(item.url)
            inventory.items[item.url] = location
            if let uuid = location.uuid { inventory.dependencies[location.volume] = uuid }
        }
        let link = result.libraryURL.appendingPathComponent(FCPStructureRules.cacheLinkName)
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            let target = URL(fileURLWithPath: destination, relativeTo: result.libraryURL).standardizedFileURL
            let location = StorageLocation.resolve(target)
            inventory.externalRoot = location.verified ? location.volume : VolumeMetadata.derived(fromPath: target.path).volumeURL
            if location.verified, let uuid = location.uuid { inventory.dependencies[location.volume] = uuid }
        }
        for group in result.externalOriginalMedia?.locationGroups ?? [] {
            let path = URL(fileURLWithPath: group.rootPath, isDirectory: true)
            let location = StorageLocation.resolve(path)
            let root = location.verified ? location.volume : VolumeMetadata.derived(fromPath: group.rootPath).volumeURL
            inventory.origins[root, default: 0] += group.count
            if location.verified, let uuid = location.uuid { inventory.dependencies[root] = uuid }
        }
        return inventory
    }
}

struct DiskCapacity: Sendable {
    var available: Int64?
    var total: Int64?
    var uuid: String?
    var usage: Double? {
        guard let available, let total, total > 0 else { return nil }
        return max(0, min(1, 1 - Double(available) / Double(total)))
    }
    static func read(_ root: URL) -> Self {
        let url = URL(fileURLWithPath: root.path, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeUUIDStringKey])
        return Self(available: values?.volumeAvailableCapacity.map(Int64.init),
                    total: values?.volumeTotalCapacity.map(Int64.init), uuid: values?.volumeUUIDString)
    }
}

struct SpaceRange {
    let bytes: Int64
    let minimum: Int64?
    let maximum: Int64?

    init(_ items: [CacheItem]) {
        bytes = items.reduce(0) { $0 + $1.allocatedSize }
        let estimates = items.compactMap(\.reclaimableEstimate)
        minimum = estimates.count == items.count ? estimates.reduce(0) { $0 + $1.minimumBytes } : nil
        maximum = estimates.count == items.count ? estimates.reduce(0) { $0 + $1.maximumBytes } : nil
    }
}

struct DiskCandidate: Identifiable {
    let recordID: UUID
    let name: String
    let item: CacheItem
    let age: TimeInterval
    let returning: Bool
    let exclusion: String?
    var id: URL { item.url }
    var media: Bool { item.category == .proxyMedia || item.category == .optimizedMedia }

    // 先选久未更新的可重建项目。原片即使当前在线，代理和优化媒体也要用户亲自勾选。
    var score: Double {
        let size = Double(item.reclaimableEstimate?.minimumBytes ?? item.allocatedSize)
        let ageBonus = 1 + min(6, max(0, age) / (14 * 86400))
        return size * ageBonus * (returning ? 0.08 : 1) * (media ? 0.01 : 1)
    }
    var reason: String {
        if let exclusion { return exclusion }
        if media { return String(localized: "手动选择") }
        if returning { return String(localized: "清理后回涨") }
        if age < 0 { return String(localized: "时间未知") }
        if age >= 30 * 86400 { return String(localized: "长期未更新") }
        return String(localized: "近期更新")
    }
    static func recommend(_ candidates: [Self], gap: Int64) -> Set<URL> {
        var remaining = gap
        var picked = Set<URL>()
        for c in candidates.sorted(by: { $0.score == $1.score ? $0.id.path < $1.id.path : $0.score > $1.score }) {
            if remaining <= 0 { break }
            guard c.exclusion == nil, !c.media, c.score > 0, picked.insert(c.id).inserted else { continue }
            remaining -= c.item.reclaimableEstimate?.minimumBytes ?? c.item.allocatedSize
        }
        return picked
    }
}

extension LibraryRecord {
    var displaySnapshot: LibraryScanResult? { scanResult ?? previousSnapshot }
    var relatedVolumes: Set<URL> {
        Set(inventory.items.values.map(\.volume)).union(inventory.origins.keys).union([volumeURL, inventory.externalRoot ?? volumeURL])
    }
    func exclusion(_ item: CacheItem) -> String? {
        if editingLock || item.eventName.map(editingEvents.contains) == true {
            return String(localized: "剪辑中 · 已保护")
        }
        if (item.category == .proxyMedia || item.category == .optimizedMedia)
            && (!unavailableVolumes.isDisjoint(with: inventory.origins.keys)
                || scanResult?.externalOriginalMedia?.protects(item) == true) {
            return String(localized: "原片待核实 · 已保留")
        }
        if sharedURLs.contains(item.url) { return String(localized: "共享缓存 · 仅查看") }
        if unavailableVolumes.contains(inventory.items[item.url]?.volume ?? volumeURL)
            || inventory.items[item.url]?.verified == false {
            return String(localized: "目录待核实")
        }
        return nil
    }
    func isPermitted(_ item: CacheItem) -> Bool {
        item.confidence == .confirmed && exclusion(item) == nil
    }
    func permits(_ plan: CleanupPlan) -> Bool {
        !editingLock && accessReport?.mounted != false && !plan.entries.isEmpty
            && plan.libraryURL.standardizedFileURL == url.standardizedFileURL
            && plan.entries.allSatisfy { isPermitted($0.item) }
    }
    func restrictedPlan(result: LibraryScanResult, categories: Set<CacheCategory>, scope: Set<URL>? = nil) throws -> CleanupPlan {
        let plan = try CleanupPlan(scanResult: result, categories: categories)
        let urls = Set(plan.entries.filter { isPermitted($0.item) && (scope?.contains($0.id) ?? true) }.map(\.id))
        var identities: [String: String] = [:]
        identities[url.path] = volumeID
        for candidate in urls { identities[candidate.path] = inventory.items[candidate]?.uuid }
        return plan.filtering(keeping: urls).bindingVolumes(identities)
    }
}

extension LibraryStore {
    func toggleProtection(_ record: LibraryRecord, event: String? = nil) {
        guard !isBatchSelectionLocked, batchCleanConfirmation == nil, cleanConfirmation == nil else { return }
        if let event {
            if !record.editingEvents.insert(event).inserted { record.editingEvents.remove(event) }
        } else {
            record.editingLock.toggle()
        }
        preferences.setProtection(record)
        batchSelectedIDs.remove(record.id)
        record.blockedRequest = nil
        reconcileFilteredLibraries()
        evaluateLowSpace()
    }

    func reconcileSharedCaches() {
        var owners = [String: Set<UUID>]()
        for r in libraries {
            for location in r.inventory.items.values { owners[location.object, default: []].insert(r.id) }
        }
        for r in libraries {
            let shared = Set(r.inventory.items.compactMap { (key, value) -> URL? in
                (owners[value.object]?.count ?? 0) > 1 ? key : nil
            })
            if r.sharedURLs != shared { r.sharedURLs = shared }
        }
    }

    var storageVolumes: Set<URL> {
        var roots = libraries.reduce(into: Set<URL>()) { $0.formUnion($1.relatedVolumes) }
        roots.formUnion(possibleOrphanCaches.map { VolumeMetadata.derived(fromPath: $0.url.path).volumeURL })
        roots.insert(VolumeMetadata.derived(fromPath: NSHomeDirectory()).volumeURL)
        return roots
    }

    func volumeTotals() -> [URL: Int64] {
        var totals: [URL: Int64] = [:]
        var seen = Set<String>()
        for r in libraries where canCleanRecord(r) && !isLibraryIgnored(r) && r.pendingFreedSize == 0 {
            for item in r.scanResult?.cacheItems ?? [] where r.isPermitted(item) && planCategories.contains(item.category) {
                let location = r.inventory.items[item.url]
                guard seen.insert(location?.object ?? item.url.path).inserted else { continue }
                totals[location?.volume ?? r.volumeURL, default: 0] += item.allocatedSize
            }
        }
        return totals
    }

    func diskRows(_ root: URL) -> [DiskCandidate] {
        var rows: [DiskCandidate] = []
        var seen = Set<String>()
        for r in libraries where !isLibraryIgnored(r) {
            guard let result = r.displaySnapshot, !r.inventory.items.isEmpty || r.scanResult != nil else { continue }
            let active = canCleanRecord(r) && r.pendingFreedSize == 0
            for item in result.cacheItems where item.confidence == .confirmed && planCategories.contains(item.category) {
                let loc = r.inventory.items[item.url]
                guard (loc?.volume ?? r.volumeURL) == root, seen.insert(loc?.object ?? item.url.path).inserted else { continue }
                let date = item.eventName.flatMap { result.eventModifiedDates?[$0] } ?? r.lastActivity
                let blocked = r.exclusion(item) ?? (active ? nil : String(localized: "未达门槛或待复核"))
                rows.append(DiskCandidate(recordID: r.id, name: r.displayName, item: item, age: date.map { -$0.timeIntervalSinceNow } ?? -1,
                    returning: r.growth.contains { $0.key == GrowthKey(item) && $0.afterCleanup }, exclusion: blocked))
            }
        }
        return rows.sorted { $0.score == $1.score ? $0.id.path < $1.id.path : $0.score > $1.score }
    }
}
