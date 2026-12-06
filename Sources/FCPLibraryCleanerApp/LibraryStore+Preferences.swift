// [INPUT]: 偏好设置持久化值与扫描模式开关。
// [OUTPUT]: 外观模式、计划类别与低价值缓存模式切换的即时重扫。
// [POS]: 自 LibraryStore.swift 拆分的偏好设置扩展。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

enum AppearanceMode: Int, CaseIterable, Identifiable {
    case system = 0
    case dark = 1
    case light = 2

    var id: Self { self }

    var title: String {
        switch self {
        case .system: String(localized: "跟随系统")

        case .dark: String(localized: "暗色")

        case .light: String(localized: "亮色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)

        case .light: NSAppearance(named: .aqua)
        }
    }

    @MainActor
    func applyToApplication() {
        NSApplication.shared.appearance = nsAppearance
    }
}

extension LibraryStore {
    /// requestClean 的计划类别：低价值重构开启时把波形/缩略图纳入可清理集。
    var planCategories: Set<CacheCategory> {
        var categories = Set(CacheCategory.cleanableCases)
        if lowValueCacheSplitEnabled {
            categories.formUnion([.waveform, .thumbnails])
        }
        return categories
    }

    /// 低价值缓存模式运行期切换：旧模式勾选集合失效，已扫描库按新模式重扫。
    /// ScanResultCache 按 lowValueCacheEnabled 隔离——旧模式缓存自动未命中；
    /// 若新模式缓存仍有效则直接复用。init 阶段不触发（didSet 不在初始化时调用）。
    func lowValueCacheModeDidChange(from oldValue: Bool) {
        guard oldValue != lowValueCacheSplitEnabled, !isCleaning, !isPreflighting else { return }
        batchSelectedIDs.removeAll()
        for record in libraries where record.scanResult != nil && !isLibraryIgnored(record) {
            scan(record, preserveLastCleanup: false, force: false)
        }
    }
}
