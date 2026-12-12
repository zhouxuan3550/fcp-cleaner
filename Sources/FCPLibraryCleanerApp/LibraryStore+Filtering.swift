// [INPUT]: LibraryStore 的资源库记录与筛选/排序偏好。
// [OUTPUT]: 分层列表、计数、选择与批量勾选状态。
// [POS]: 自 LibraryStore.swift 拆分的筛选计算扩展。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

enum LibraryFilter: String, CaseIterable, Identifiable {
    case waiting
    case scanning
    case skipped
    case ignored

    var id: Self { self }

    var title: String {
        switch self {
        case .waiting: String(localized: "待清理")

        case .scanning: String(localized: "扫描中")

        case .skipped: String(localized: "已跳过")

        case .ignored: String(localized: "已忽略")
        }
    }
}

enum InactivityFilter: Int, CaseIterable, Identifiable {
    case all = 0
    case days30 = 30
    case days90 = 90
    case days180 = 180

    var id: Self { self }

    var title: String { self == .all ? String(localized: "全部时间") : String(format: String(localized: "%@ 天未使用"), String(rawValue)) }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case sizeDescending
    case name
    case recentActivity

    var id: Self { self }

    var title: String {
        switch self {
        case .sizeDescending: String(localized: "按大小")

        case .name: String(localized: "按名称")

        case .recentActivity: String(localized: "按最近使用")
        }
    }
}

extension LibraryStore {
    var selectedLibrary: LibraryRecord? {
        if let selectedID,
            let selected = filteredLibraries.first(where: { $0.id == selectedID })
        {
            return selected
        }
        return filteredLibraries.first
    }

    var waitingLibraries: [LibraryRecord] {
        libraries.filter { record in
            !record.isScanning && !record.isQueued
                && !isLibraryIgnored(record)
                && knownCleanableSize(for: record) >= Self.minimumCleanableSize
        }
    }

    var scanningLibraries: [LibraryRecord] {
        libraries.filter { $0.isScanning || $0.isQueued }
    }

    /// 还有排队或运行中的扫描（定时检查与 Shortcuts 意图据此等待静默）。
    var isScanPending: Bool {
        scanQueue.isPending
    }

    var skippedLibraries: [LibraryRecord] {
        libraries.filter { record in
            !record.isScanning && !record.isQueued
                && !isLibraryIgnored(record)
                && knownCleanableSize(for: record) < Self.minimumCleanableSize
        }
    }

    var ignoredLibraries: [LibraryRecord] {
        libraries.filter { record in
            !record.isScanning && !record.isQueued && isLibraryIgnored(record)
        }
    }

    var filteredLibraries: [LibraryRecord] {
        let recordsHash = CatalogFilterMemo.recordsHash(
            libraries,
            ignoredDirectories: ignoredLibraryDirectories,
            cleanableSize: { knownCleanableSize(for: $0) }
        )
        let signature = CatalogFilterMemo.FilterSignature(
            libraryFilter: libraryFilter,
            inactivityFilter: inactivityFilter,
            selectedVolumeURL: selectedVolumeURL,
            librarySort: librarySort,
            searchText: searchText,
            ignoredDirectoryCount: ignoredLibraryDirectories.count,
            recordsHash: recordsHash
        )
        return catalogMemo.filtered(signature: signature) {
            let base: [LibraryRecord]
            switch libraryFilter {
            case .waiting:
                base = selectedVolumeURL == nil ? waitingLibraries : waitingLibraries.filter { $0.volumeURL == selectedVolumeURL }
            case .scanning: base = scanningLibraries
            case .skipped: base = skippedLibraries
            case .ignored:
                base = selectedVolumeURL == nil ? ignoredLibraries : ignoredLibraries.filter { $0.volumeURL == selectedVolumeURL }
            }

            var result = base.filter(matchesInactivity)
            if !searchText.isEmpty {
                result = result.filter { $0.displayName.localizedStandardContains(searchText) }
            }
            switch librarySort {
            case .sizeDescending:
                result.sort { knownCleanableSize(for: $0) > knownCleanableSize(for: $1) }
            case .name:
                result.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            case .recentActivity:
                result.sort { ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast) }
            }
            return result
        }
    }

    var batchCleanableLibraries: [LibraryRecord] {
        filteredLibraries.filter {
            $0.scanResult != nil && $0.cleanableDisplaySize >= Self.minimumCleanableSize && !$0.isScanning
        }
    }

    var countsByFilter: [LibraryFilter: Int] {
        let recordsHash = CatalogFilterMemo.recordsHash(
            libraries,
            ignoredDirectories: ignoredLibraryDirectories,
            cleanableSize: { knownCleanableSize(for: $0) }
        )
        let signature = CatalogFilterMemo.CountsSignature(
            inactivityFilter: inactivityFilter,
            ignoredDirectoryCount: ignoredLibraryDirectories.count,
            recordsHash: recordsHash
        )
        return catalogMemo.counts(signature: signature) {
            var counts: [LibraryFilter: Int] = [
                .waiting: 0,
                .scanning: 0,
                .skipped: 0,
                .ignored: 0,
            ]
            for record in libraries {
                guard matchesInactivity(record) else { continue }
                if record.isScanning || record.isQueued {
                    counts[.scanning, default: 0] += 1
                } else if isLibraryIgnored(record) {
                    counts[.ignored, default: 0] += 1
                } else if knownCleanableSize(for: record) >= Self.minimumCleanableSize {
                    counts[.waiting, default: 0] += 1
                } else {
                    counts[.skipped, default: 0] += 1
                }
            }
            return counts
        }
    }

    func count(for filter: LibraryFilter) -> Int {
        countsByFilter[filter] ?? 0
    }

    func setInactivityFilter(_ filter: InactivityFilter) {
        inactivityFilter = filter
        batchSelectedIDs.removeAll()
        selectedID = filteredLibraries.first?.id
    }

    func setFilter(_ filter: LibraryFilter) {
        libraryFilter = filter
        if filter != .waiting { selectedVolumeURL = nil }
        selectedID = filteredLibraries.first?.id
        showsDashboard = false
    }

    func selectVolume(_ volumeURL: URL) {
        libraryFilter = .waiting
        selectedVolumeURL = selectedVolumeURL == volumeURL ? nil : volumeURL
        batchSelectedIDs.removeAll()
        selectedID = filteredLibraries.first?.id
        drainScanQueue()
    }

    func select(_ record: LibraryRecord) {
        if !matchesInactivity(record) { inactivityFilter = .all }
        libraryFilter = filter(for: record)
        selectedID = record.id
        showsDashboard = false
        drainScanQueue()
    }

    func moveSelection(by step: Int) {
        let grouped = Dictionary(grouping: filteredLibraries, by: \.volumeURL)

        let visible = grouped.sorted { lhs, rhs in
            let lhsTotal = lhs.value.reduce(0) { $0 + $1.cleanableDisplaySize }

            let rhsTotal = rhs.value.reduce(0) { $0 + $1.cleanableDisplaySize }
            if lhsTotal != rhsTotal { return lhsTotal > rhsTotal }
            return lhs.key.path < rhs.key.path
        }.flatMap(\.value)
        guard !visible.isEmpty else { return }

        let index = visible.firstIndex { $0.id == selectedID }

        let next = index.map { min(max($0 + step, 0), visible.count - 1) } ?? (step < 0 ? visible.count - 1 : 0)
        select(visible[next])
        lastKeyboardSelectionID = visible[next].id
    }

    var areAllCleanableLibrariesSelected: Bool {
        let cleanableIDs = Set(batchCleanableLibraries.map(\.id))
        return !cleanableIDs.isEmpty && cleanableIDs.isSubset(of: batchSelectedIDs)
    }

    var selectedBatchSpace: Int64 {
        batchCleanableLibraries
            .filter { batchSelectedIDs.contains($0.id) }
            .reduce(0) { $0 + $1.cleanableDisplaySize }
    }

    func toggleBatchSelection(_ record: LibraryRecord) {
        guard record.scanResult != nil,
            record.cleanableDisplaySize >= Self.minimumCleanableSize,
            !record.isScanning
        else { return }
        if batchSelectedIDs.contains(record.id) {
            batchSelectedIDs.remove(record.id)
        } else {
            batchSelectedIDs.insert(record.id)
        }
    }

    func toggleSelectAllCleanableLibraries() {
        let cleanableIDs = Set(batchCleanableLibraries.map(\.id))
        if !cleanableIDs.isEmpty && cleanableIDs.isSubset(of: batchSelectedIDs) {
            batchSelectedIDs.subtract(cleanableIDs)
        } else {
            batchSelectedIDs.formUnion(cleanableIDs)
        }
    }

    /// 按筛选档缓存的截止时刻（以 computedAt 为基点缓存 60 秒）。
    private func inactivityCutoff() -> Date? {
        catalogMemo.inactivityCutoff(for: inactivityFilter)
    }

    func matchesInactivity(_ record: LibraryRecord) -> Bool {
        guard let cutoff = inactivityCutoff() else { return true }
        guard let lastActivity = record.lastActivity else { return true }
        return lastActivity <= cutoff
    }

    private func filter(for record: LibraryRecord) -> LibraryFilter {
        if record.isScanning || record.isQueued { return .scanning }
        if isLibraryIgnored(record) { return .ignored }
        return knownCleanableSize(for: record) >= Self.minimumCleanableSize ? .waiting : .skipped
    }
}
