// [INPUT]: CleanupPlan/CleanupSummary 与确认弹窗状态。
// [OUTPUT]: 对应弹窗与预检流程视图。
// [POS]: 自 ViewsConfirmationSheets.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import SwiftUI

struct CleanupPreviewEntry: Identifiable {
    let entry: CleanupPlanEntry
    let locationLabel: String
    let pathDetail: String
    var id: URL { entry.item.url }
}

enum EventAgePreset: Int, CaseIterable, Identifiable {
    case all = 0
    case olderThan7Days = 7
    case olderThan30Days = 30

    var id: Self { self }

    var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .olderThan7Days: String(localized: ">7 天未改")
        case .olderThan30Days: String(localized: ">30 天未改")
        }
    }

    var batchTitle: String {
        switch self {
        case .all: String(localized: "全部")
        case .olderThan7Days: String(localized: "跳过近 7 天活跃 Event")
        case .olderThan30Days: String(localized: "跳过近 30 天活跃 Event")
        }
    }
}

enum CleanupPreview {
    /// 按 Event 活跃时间计算应预选的计划条目（只缩减计划范围，绝不扩大白名单）。
    /// 当选择 `>7 天未改` / `>30 天未改` 时，排除近 N 天内修改过的 Event 及库级共享缓存，
    /// 避免打断正在剪辑的时间线。
    static func includedURLs(
        for plan: CleanupPlan,
        eventModifiedDates: [String: Date],
        preset: EventAgePreset,
        now: Date = Date()
    ) -> Set<URL> {
        let allURLs = Set(plan.entries.map(\.item.url))
        guard preset != .all else { return allURLs }
        let cutoff = now.addingTimeInterval(-TimeInterval(preset.rawValue) * 86_400)
        return Set(
            plan.entries.compactMap { entry in
                guard let location = FCPStructureRules.candidateLocation(for: entry.item.url, ruleID: entry.item.ruleID),
                    let eventName = location.eventName
                else {
                    // 共享缓存可能被当前活跃项目引用，按活跃期过滤时保守跳过（用户可手动勾回）。
                    return nil
                }
                if let modified = eventModifiedDates[eventName], modified > cutoff {
                    return nil
                }
                return entry.item.url
            }
        )
    }

    static func groups(from plan: CleanupPlan) -> [(category: CacheCategory, total: Int64, entries: [CleanupPreviewEntry])] {
        CacheCategory.cleanableCases.compactMap { category in
            let entries = plan.entries.filter { $0.item.category == category }
            guard !entries.isEmpty else { return nil }

            let preview = entries.map { entry -> CleanupPreviewEntry in
                let location = FCPStructureRules.candidateLocation(for: entry.item.url, ruleID: entry.item.ruleID)

                let label = location?.eventName ?? String(localized: "共享")

                let detail = location?.categoryPath ?? entry.item.url.lastPathComponent
                return CleanupPreviewEntry(entry: entry, locationLabel: label, pathDetail: detail)
            }
            return (category, entries.reduce(0) { $0 + $1.item.allocatedSize }, preview)
        }
    }
}

struct SecurityPreflightFlowView: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "checkmark.shield.fill")
                .font(AppFont.small(.semibold))
                .foregroundStyle(AppColor.success)
            Text("安全预检与保护机制")
                .font(AppFont.small(.semibold))
                .foregroundStyle(AppColor.primaryText)
            Spacer()
            Text("预检通过")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.success)
        }
        .padding(10)
        .background(AppColor.control.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("安全预检通过：已检查 Final Cut Pro 占用及磁盘状态，清理前会逐项复核文件指纹，并移入废纸篓。")
        .help("安全预检通过：已检查 Final Cut Pro 占用及磁盘状态，清理前会逐项复核文件指纹，并移入废纸篓。")
    }
}
