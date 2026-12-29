// [INPUT]: LibraryStore 的有效勾选、清理进度与选择锁定状态。
// [OUTPUT]: 批量操作条、执行取消入口与勾选构成检视卡。
// [POS]: 自 ViewsSidebar.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import SwiftUI

struct BatchActionBar: View {
    @State private var showsInspector = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: LibraryStore
    var body: some View {
        let selectedCount = store.selectedBatchRecords.count
        let canStart = selectedCount > 0 && store.canRequestCleanupForSelection
        let isExecuting = store.isCleaning || store.isBatchCleaning
        let canCancel = isExecuting || !store.isPreflighting
        let actionTitle = batchActionTitle(selectedCount: selectedCount)
        HStack(spacing: 12) {
            if selectedCount > 0 {
                selectionSummary(count: selectedCount)
                Divider()
                    .frame(height: 14)
                    .overlay(AppColor.border)
            }
            Button(isExecuting ? String(localized: "取消清理") : String(localized: "取消")) {
                if isExecuting {
                    store.cancelCleanup()
                } else {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        store.clearBatchSelection()
                    }
                }
            }
            .buttonStyle(QueueActionButtonStyle(enabled: canCancel))
            .disabled(!canCancel)
            .accessibilityLabel(cancelLabel)
            Button {
                store.requestBatchClean()
            } label: {
                Label(actionTitle, systemImage: store.isPreflighting ? "hourglass" : "trash")
            }
            .buttonStyle(QueueActionButtonStyle(emphasized: true, enabled: canStart))
            .disabled(!canStart)
            .accessibilityLabel(actionTitle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .fixedSize()
        .compatibleGlassEffect(in: Capsule(), interactive: true, fallbackColor: AppColor.panel)
        .shadow(color: AppColor.shadow.opacity(0.28), radius: 16, y: 6)
    }

    private func selectionSummary(count: Int) -> some View {
        // v5.0 5.1 P1-3：热区覆盖「对勾+数量+体积胶囊」整组。
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(AppFont.heading(.semibold))
                    .foregroundStyle(AppColor.accent)
                Text(String(format: String(localized: "已选 %@ 个资源库"), String(count)))
                    .font(AppFont.callout(.semibold))
            }
            Text(FormatHelpers.bytes(store.selectedBatchSpace))
                .font(AppFont.small(.semibold))
                .foregroundStyle(AppColor.accent)
                .monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(AppColor.accent.opacity(0.12))
                .clipShape(Capsule())
        }
        .contentShape(Rectangle())
        .onTapGesture { showsInspector = true }
        .popover(isPresented: $showsInspector, arrowEdge: .bottom) {
            BatchInspectorPopover(store: store)
                .frame(width: 300)
        }
    }

    private var cancelLabel: String {
        if store.isBatchCleaning { return String(localized: "取消批量清理") }
        return store.isCleaning ? String(localized: "取消清理") : String(localized: "取消批量选择")
    }

    private func batchActionTitle(selectedCount: Int) -> String {
        if store.isPreflighting {
            return String(
                format: String(localized: "正在检查 %@/%@"), String(store.cleanupPreparationCompleted), String(store.cleanupPreparationTotal))
        }
        if store.isBatchCleaning {
            return String(format: String(localized: "正在清理 %@/%@"), String(store.batchCleanupCompleted), String(store.batchCleanupTotal))
        }
        if store.isCleaning {
            return String(format: String(localized: "正在清理 %@/%@"), String(store.singleCleanupCompleted), String(store.singleCleanupTotal))
        }
        return String(format: String(localized: "清理所选 %@"), String(selectedCount))
    }
}

struct BatchInspectorPopover: View {
    let store: LibraryStore

    private func mergedByCategory(_ records: [LibraryRecord]) -> [(CacheCategory, Int64)] {
        var totals: [CacheCategory: Int64] = [:]
        for record in records {
            guard let result = record.scanResult else { continue }
            for item in result.cacheItems where record.isPermitted(item) {
                totals[item.category, default: 0] += item.allocatedSize
            }
        }
        return totals.sorted { $0.value > $1.value }
    }

    var body: some View {
        let selectedRecords = store.selectedBatchRecords
        let categories = mergedByCategory(selectedRecords)
        VStack(alignment: .leading, spacing: 10) {
            Text("批量清理构成")
                .font(AppFont.title(.semibold, design: .rounded))
            ScrollView {
                if categories.isEmpty {
                    Text("所选资源库暂无候选")
                        .font(AppFont.callout(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                } else {
                    ForEach(categories, id: \.0) { category, size in
                        HStack {
                            Image(systemName: category.iconName)
                                .font(AppFont.small(.medium))
                                .foregroundStyle(AppColor.accent)
                                .frame(width: 18)
                            Text(category.chineseName)
                                .font(AppFont.callout(.medium))
                            Spacer()
                            Text(FormatHelpers.bytes(size))
                                .font(AppFont.small(.semibold, design: .monospaced))
                                .foregroundStyle(AppColor.secondaryText)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .frame(maxHeight: 180)
            Divider().overlay(AppColor.border)
            ScrollView {
                ForEach(selectedRecords) { record in
                    HStack {
                        Text(record.displayName)
                            .font(AppFont.small(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text(FormatHelpers.bytes(record.cleanableDisplaySize))
                            .font(AppFont.caption(.medium, design: .monospaced))
                            .foregroundStyle(AppColor.secondaryText)
                        Button("移除") {
                            store.toggleBatchSelection(record)
                        }
                        .buttonStyle(.borderless)
                        .disabled(store.isBatchSelectionLocked)
                        .font(AppFont.caption(.medium))
                        .foregroundStyle(AppColor.danger)
                    }
                }
            }
            .frame(maxHeight: 240)
        }
        .padding(14)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
