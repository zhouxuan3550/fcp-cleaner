// [INPUT]: 清理计划、预检结果、LibraryStore 的确认与执行入口。
// [OUTPUT]: 单库和批量确认、清理结果及通知视图。
// [POS]: App 破坏性操作的最终确认界面。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

struct SingleCleanConfirmationSheet: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let confirmation: CleanConfirmation
    let store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var collapsed: Set<CacheCategory> = []

    /// 用户取消勾选的条目（Event/共享目录级）。默认全选，只允许缩小清理范围。
    @State private var excluded: Set<URL>
    @State private var activeAgePreset: EventAgePreset = .all
    init(confirmation: CleanConfirmation, store: LibraryStore) {
        self.confirmation = confirmation
        self.store = store
        let allURLs = Set(confirmation.plan.entries.map(\.item.url))
        _excluded = State(initialValue: allURLs.subtracting(confirmation.initiallyIncludedURLs ?? allURLs))
    }

    private var eventModifiedDates: [String: Date] {
        confirmation.record.scanResult?.eventModifiedDates ?? [:]
    }

    private var includedURLs: Set<URL> {
        Set(confirmation.plan.entries.map(\.item.url)).subtracting(excluded)
    }

    /// 勾选裁剪后的实际执行计划；每一条仍走完整预检与指纹复核。
    /// 计划条目是目录级（数十量级），filtering 是 O(条目) 的轻量过滤，
    /// 每次 body 求值重算的成本在微秒级——实测不值得引入状态缓存。
    private var selectedPlan: CleanupPlan {
        confirmation.plan.filtering(keeping: includedURLs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "trash.fill")
                    .font(AppFont.title(.semibold))
                    .foregroundStyle(AppColor.onAccent)
                    .frame(width: 40, height: 40)
                    .background(AppColor.danger)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(confirmation.isRetry ? String(localized: "重试失败项目？") : String(localized: "将已选生成文件移入废纸篓？"))
                        .font(AppFont.title(.semibold, design: .rounded))
                    Text(confirmation.record.displayName)
                        .font(AppFont.callout(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                        .lineLimit(1)
                }
            }
            Text("可按 Event 或共享目录取消勾选；确认后仅清理所选条目，全部仍逐项复核指纹")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
            if !eventModifiedDates.isEmpty {
                HStack(spacing: 8) {
                    Text("按活跃期预选")
                        .font(AppFont.caption(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                    Picker("按活跃期预选", selection: $activeAgePreset) {
                        ForEach(EventAgePreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: activeAgePreset) { _, newValue in
                        let allURLs = Set(confirmation.plan.entries.map(\.item.url))
                        let keep = CleanupPreview.includedURLs(
                            for: confirmation.plan,
                            eventModifiedDates: eventModifiedDates,
                            preset: newValue
                        )
                        excluded = allURLs.subtracting(keep)
                    }
                    Spacer(minLength: 0)
                }
            }
            if let summary = confirmation.record.scanResult?.externalOriginalMedia {
                ExternalOriginalMediaHint(summary: summary)
            }
            ScrollView {
                VStack(spacing: 0) {
                    let groups = CleanupPreview.groups(from: confirmation.plan)
                    ForEach(groups, id: \.category) { group in
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { !collapsed.contains(group.category) },
                                set: { expanded in
                                    if expanded { collapsed.remove(group.category) } else { collapsed.insert(group.category) }
                                }
                            )
                        ) {
                            ForEach(group.entries) { item in
                                HStack(spacing: 8) {
                                    entryCheckbox(item.id)
                                    VStack(alignment: .leading, spacing: 1) {
                                        HStack(spacing: 5) {
                                            Text(item.locationLabel)
                                                .font(AppFont.callout(.medium))
                                                .lineLimit(1)
                                            if item.entry.item.storage == .external {
                                                Text("外置")
                                                    .font(AppFont.caption(.semibold))
                                                    .foregroundStyle(AppColor.accent)
                                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                                    .background(AppColor.accent.opacity(0.16))
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        Text(item.pathDetail)
                                            .font(AppFont.caption(design: .monospaced))
                                            .foregroundStyle(AppColor.tertiaryText)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 6)
                                    Text(
                                        item.entry.item.fingerprint.entryCount == 1
                                            ? String(localized: "1 个文件")
                                            : String(format: String(localized: "%@ 个文件"), String(item.entry.item.fingerprint.entryCount))
                                    )
                                    .font(AppFont.small(.medium))
                                    .foregroundStyle(AppColor.secondaryText)
                                    Text(FormatHelpers.bytes(item.entry.item.allocatedSize))
                                        .font(AppFont.callout(design: .monospaced))
                                        .foregroundStyle(AppColor.secondaryText)
                                }
                                .padding(.vertical, 5)
                                .padding(.leading, 6)
                            }
                        } label: {
                            categoryHeader(group)
                        }
                        .tint(AppColor.secondaryText)
                        if group.category != groups.last?.category {
                            Divider().overlay(AppColor.border)
                        }
                    }
                    Divider().overlay(AppColor.border)
                    HStack {
                        Text("合计")
                            .font(AppFont.callout(.semibold))
                        Text(
                            String(
                                format: String(localized: "已选 %@/%@ 项"), String(includedURLs.count), String(confirmation.plan.entries.count)
                            )
                        )
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                        Spacer()
                        Text(FormatHelpers.bytes(selectedPlan.spaceToFree))
                            .font(AppFont.body(.bold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selectedPlan.spaceToFree)
                    }
                    .padding(.top, 10)
                    if let seconds = store.estimatedCleanupDuration(
                        forBytes: selectedPlan.spaceToFree, volumeID: confirmation.record.volumeID)
                    {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                            Text(String(format: String(localized: "预计耗时 %@"), String(FormatHelpers.estimatedTime(seconds))))
                        }
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                        .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(maxHeight: 280)
            .background(AppColor.panel)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            SecurityPreflightFlowView()
            HStack(spacing: 10) {
                Button("取消") { dismiss() }
                    .buttonStyle(SheetSecondaryButtonStyle())
                Button {
                    store.performConfirmedCleanup(
                        CleanConfirmation(
                            record: confirmation.record,
                            plan: selectedPlan,
                            isRetry: confirmation.isRetry, resuming: confirmation.resuming
                        ))
                    dismiss()
                } label: {
                    Text("移入废纸篓")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SheetDestructiveButtonStyle())
                .disabled(includedURLs.isEmpty || store.cleanupHistory.isBusy)
                .opacity(includedURLs.isEmpty ? 0.4 : 1)
                .help(includedURLs.isEmpty ? String(localized: "请至少勾选一个条目") : "")
            }
        }
        .padding(22)
        .frame(width: LayoutMetrics.singleConfirmSheetWidth)
    }

    /// 条目级勾选框：默认全选（实心），取消后变空心灰。
    private func entryCheckbox(_ url: URL) -> some View {
        let isExcluded = excluded.contains(url)
        return Button {
            if isExcluded { excluded.remove(url) } else { excluded.insert(url) }
        } label: {
            Image(systemName: isExcluded ? "circle" : "checkmark.circle.fill")
                .font(AppFont.heading(.medium))
                .foregroundStyle(isExcluded ? AppColor.tertiaryText : AppColor.accent)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExcluded ? String(localized: "重新包含此项") : String(localized: "跳过此项"))
    }

    /// 类别级勾选：全选实心、全不选空心、部分选中半选；点击在"全选本类"与"全不选本类"间切换。
    private func categoryHeader(_ group: (category: CacheCategory, total: Int64, entries: [CleanupPreviewEntry])) -> some View {
        let included = group.entries.filter { !excluded.contains($0.id) }

        let allIncluded = included.count == group.entries.count
        let noneIncluded = included.isEmpty
        let includedTotal = included.reduce(Int64(0)) { $0 + $1.entry.item.allocatedSize }
        return HStack(spacing: 10) {
            Button {
                let categoryURLs = Set(group.entries.map(\.id))
                if allIncluded {
                    excluded.formUnion(categoryURLs)
                } else {
                    excluded.subtract(categoryURLs)
                }
            } label: {
                Image(systemName: noneIncluded ? "circle" : (allIncluded ? "checkmark.circle.fill" : "circle.lefthalf.filled"))
                    .font(AppFont.heading(.medium))
                    .foregroundStyle(noneIncluded ? AppColor.tertiaryText : AppColor.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                allIncluded
                    ? String(format: String(localized: "取消选择全部%@"), String(group.category.chineseName))
                    : String(format: String(localized: "选择全部%@"), String(group.category.chineseName)))
            Image(systemName: group.category.iconName)
                .font(AppFont.callout(.semibold))
                .foregroundStyle(AppColor.accent)
                .frame(width: 24)
            Text(group.category.chineseName)
                .font(AppFont.callout(.medium))
            Text(String(format: String(localized: "已选 %@/%@ 项"), String(included.count), String(group.entries.count)))
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.tertiaryText)
            Spacer()
            Text(FormatHelpers.bytes(includedTotal))
                .font(AppFont.callout(design: .monospaced))
                .foregroundStyle(AppColor.secondaryText)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: includedTotal)
        }
        .padding(.vertical, 8)
    }
}

struct BatchCleanConfirmationSheet: View {
    let confirmation: BatchCleanConfirmation
    let store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var expandedLibraryIDs: Set<UUID> = []
    @State private var agePreset: EventAgePreset = .all

    private var filteredEntries: [BatchCleanupEntry] {
        guard agePreset != .all else { return confirmation.entries }
        return confirmation.entries.compactMap { entry in
            let dates = entry.record.scanResult?.eventModifiedDates ?? [:]
            let keep = CleanupPreview.includedURLs(for: entry.plan, eventModifiedDates: dates, preset: agePreset)
            let filtered = entry.plan.filtering(keeping: keep)
            guard !filtered.entries.isEmpty else { return nil }
            return BatchCleanupEntry(record: entry.record, plan: filtered)
        }
    }

    private var filteredConfirmation: BatchCleanConfirmation {
        BatchCleanConfirmation(entries: filteredEntries, scope: confirmation.scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "trash.fill")
                    .font(AppFont.title(.semibold))
                    .foregroundStyle(AppColor.onAccent)
                    .frame(width: 40, height: 40)
                    .background(AppColor.danger)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        confirmation.entries.isEmpty
                            ? String(localized: "没有通过预检的资源库")
                            : String(format: String(localized: "批量清理 %@ 个资源库？"), String(filteredEntries.count))
                    )
                    .font(AppFont.title(.semibold, design: .rounded))
                    Text(String(format: String(localized: "共 %@"), String(FormatHelpers.bytes(filteredConfirmation.totalSpaceToFree))))
                        .font(AppFont.callout(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                    if let gap = confirmation.goalGap, !filteredEntries.isEmpty {
                        let range = SpaceRange(filteredEntries.flatMap { $0.plan.entries.map(\.item) })
                        if let lower = range.minimum, let upper = range.maximum {
                            Text(String(format: String(localized: "清空后预计回收 %@–%@"),
                                FormatHelpers.bytes(lower), FormatHelpers.bytes(upper))).font(.caption)
                            if upper < gap {
                                Text(String(format: String(localized: "仍差至少 %@"), FormatHelpers.bytes(gap - upper)))
                                    .font(.caption).foregroundStyle(AppColor.warning)
                            } else if lower < gap {
                                Text("可能不足").font(.caption).foregroundStyle(AppColor.warning)
                            }
                        } else {
                            Text("仅显示候选体积，实际回收量未知").font(.caption)
                        }
                    }
                    if let seconds = store.estimatedBatchCleanupDuration(
                        entries: filteredEntries.map { (bytes: $0.plan.spaceToFree, volumeID: $0.record.volumeID) }
                    ) {
                        Text(String(format: String(localized: "预计耗时 %@"), String(FormatHelpers.estimatedTime(seconds))))
                            .font(AppFont.small(.medium))
                            .foregroundStyle(AppColor.tertiaryText)
                    }
                }
            }
            if !confirmation.blocked.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label("以下资源库已跳过", systemImage: "exclamationmark.triangle")
                        .font(AppFont.callout(.semibold))
                        .foregroundStyle(AppColor.warning)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(confirmation.blocked) { item in
                                HStack {
                                    Text(verbatim: item.name + " · " + item.reason)
                                    .font(AppFont.small(.medium))
                                    .foregroundStyle(AppColor.secondaryText)
                                    .textSelection(.enabled)
                                    Spacer()
                                    if let record = store.libraries.first(where: { $0.id == item.id }) {
                                        PreflightRecovery(store: store, record: record, dismissSheet: { dismiss() })
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: min(132, CGFloat(confirmation.blocked.count) * 60))
                }
            }
            if !confirmation.entries.isEmpty {
                Picker("按活跃期过滤", selection: $agePreset) {
                    ForEach(EventAgePreset.allCases) { preset in
                        Text(preset.batchTitle).tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                ScrollView {
                    VStack(spacing: 0) {
                        if filteredEntries.isEmpty {
                            Text("所选活跃期内没有可清理的旧 Event")
                                .font(AppFont.small(.medium))
                                .foregroundStyle(AppColor.tertiaryText)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                        }
                        ForEach(filteredEntries, id: \.record.id) { entry in
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { expandedLibraryIDs.contains(entry.record.id) },
                                    set: { expanded in
                                        if expanded {
                                            expandedLibraryIDs.insert(entry.record.id)
                                        } else {
                                            expandedLibraryIDs.remove(entry.record.id)
                                        }
                                    }
                                )
                            ) {
                                VStack(spacing: 0) {
                                    ForEach(CacheCategory.displayCases(in: entry.plan.entries.map(\.item.category)), id: \.self) {
                                        category in
                                        let size = entry.plan.entries
                                            .filter { $0.item.category == category }
                                            .reduce(Int64(0)) { $0 + $1.item.allocatedSize }
                                        if size > 0 {
                                            HStack(spacing: 10) {
                                                Image(systemName: category.iconName)
                                                    .font(AppFont.small(.semibold))
                                                    .foregroundStyle(AppColor.accent)
                                                    .frame(width: 20)
                                                Text(category.chineseName)
                                                    .font(AppFont.small(.medium))
                                                Spacer()
                                                Text(FormatHelpers.bytes(size))
                                                    .font(AppFont.small(design: .monospaced))
                                                    .foregroundStyle(AppColor.secondaryText)
                                            }
                                            .padding(.vertical, 4)
                                            .padding(.leading, 22)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "square.stack.3d.up.fill")
                                        .font(AppFont.small(.semibold))
                                        .foregroundStyle(AppColor.accent)
                                    Text(entry.record.displayName)
                                        .font(AppFont.callout(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    Text(FormatHelpers.bytes(entry.plan.spaceToFree))
                                        .font(AppFont.callout(design: .monospaced))
                                        .foregroundStyle(AppColor.secondaryText)
                                }
                                .padding(.vertical, 7)
                            }
                            .tint(AppColor.secondaryText)
                            if entry.record.id != filteredEntries.last?.record.id {
                                Divider().overlay(AppColor.border)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(maxHeight: 280)
                .background(AppColor.panel)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                SecurityPreflightFlowView()
            }
            HStack(spacing: 10) {
                Button(confirmation.entries.isEmpty ? String(localized: "关闭") : String(localized: "取消")) { dismiss() }
                    .buttonStyle(SheetSecondaryButtonStyle())
                if !confirmation.entries.isEmpty {
                    Button {
                        store.performConfirmedBatchCleanup(filteredConfirmation)
                        dismiss()
                    } label: {
                        Text(confirmation.blocked.isEmpty ? String(localized: "全部移入废纸篓") : String(format: String(localized: "仅处理通过的 %@ 个库"), String(filteredEntries.count)))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SheetDestructiveButtonStyle())
                    .disabled(filteredEntries.isEmpty || store.cleanupHistory.isBusy)
                    .opacity(filteredEntries.isEmpty ? 0.4 : 1)
                }
            }
        }
        .padding(22)
        .frame(width: LayoutMetrics.batchConfirmSheetWidth)
    }
}

struct CleanupSummarySheet: View {
    let summary: CleanupSummary
    @Environment(\.dismiss) private var dismiss
    @ScaledMetric(relativeTo: .title2) private var summaryIconSize: CGFloat = 23
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                CleanupOutcomeIcon(cancelled: summary.wasCancelled, hasErrors: summary.errorCount > 0)
                    .font(.system(size: summaryIconSize, weight: .semibold))
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary.title)
                        .font(AppFont.title(.semibold, design: .rounded))
                    Text(
                        String(
                            format: String(localized: "移入废纸篓 %@ · %@ 项 · %@"), String(FormatHelpers.bytes(summary.totalFreedSize)),
                            String(summary.totalItemCount), String(FormatHelpers.duration(summary.elapsedSeconds)))
                    )
                    .font(AppFont.callout(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                }
            }
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(summary.libraries) { library in
                        HStack(spacing: 10) {
                            CleanupOutcomeIcon(cancelled: library.cancelled, hasErrors: !library.succeeded)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(library.name)
                                    .font(AppFont.body(.semibold))
                                    .lineLimit(1)
                                if let errorMessage = library.errorMessage {
                                    Text(errorMessage)
                                        .font(AppFont.caption(.medium))
                                        .foregroundStyle(library.cancelled ? AppColor.warning : AppColor.danger)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(
                                String(
                                    format: String(localized: "%@ · %@ 项"), String(FormatHelpers.bytes(library.freedSize)),
                                    String(library.itemCount))
                            )
                            .font(AppFont.small(.medium, design: .monospaced))
                            .foregroundStyle(AppColor.secondaryText)
                        }
                        .padding(11)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 280)
            Button("完成") { dismiss() }
                .buttonStyle(HeaderButtonStyle(emphasized: true))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(22)
        .frame(width: LayoutMetrics.batchConfirmSheetWidth)
    }
}
