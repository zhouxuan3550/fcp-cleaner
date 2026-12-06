// [INPUT]: LibraryScanResult、LibraryRecord 与设计令牌。
// [OUTPUT]: 详情面板的图表、清理状态和预检失败处理入口。
// [POS]: 自 ViewsLibraryDetail.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Charts
import FCPLibraryCleanerCore
import SwiftUI

struct MetricCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let value: String
    let icon: String
    var emphasized = false
    @ScaledMetric(relativeTo: .title2) private var valueSize: CGFloat = 20
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(AppFont.title(.semibold))
                .foregroundStyle(emphasized ? AppColor.onAccent : AppColor.secondaryText)
                .frame(width: 38, height: 38)
                .background(emphasized ? AppColor.accent : AppColor.control)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(AppFont.small(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                Text(value)
                    .font(.system(size: valueSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(AppColor.panel)
        .overlay {
            if emphasized {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AppColor.accent.opacity(0.25), lineWidth: 1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(reduceMotion ? nil : .snappy, value: value)
    }
}

struct CleanupList: View {
    let result: LibraryScanResult
    let scannedAt: Date?
    let categorySummary: [CacheCategory: (count: Int, size: Int64)]
    private let itemsByCategory: [CacheCategory: [CacheItem]]
    @State private var expandedCategory: CacheCategory?
    @State private var showsAllItems = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let previewLimit = 10
    init(result: LibraryScanResult, scannedAt: Date?) {
        self.result = result
        self.scannedAt = scannedAt
        var summary: [CacheCategory: (count: Int, size: Int64)] = [:]
        var items: [CacheCategory: [CacheItem]] = [:]
        for item in result.cacheItems {
            let current = summary[item.category] ?? (0, 0)
            summary[item.category] = (current.count + 1, current.size + item.allocatedSize)
            items[item.category, default: []].append(item)
        }
        self.categorySummary = summary
        self.itemsByCategory = items.mapValues { candidates in
            candidates.sorted {
                if $0.allocatedSize != $1.allocatedSize { return $0.allocatedSize > $1.allocatedSize }
                return $0.url.path < $1.url.path
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("最大安全清理")
                .font(AppFont.title(.semibold, design: .rounded))
                .padding(.bottom, 2)
            if let scannedAt {
                Text(
                    String(format: String(localized: "以下判定基于 %@ 的扫描指纹"), String(scannedAt.formatted(date: .abbreviated, time: .shortened)))
                )
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
                .padding(.bottom, 8)
            }
            ForEach(CacheCategory.displayCases(for: result), id: \.self) { category in
                let info = categorySummary[category] ?? (0, 0)

                let isEmpty = info.count == 0
                let isExpanded = expandedCategory == category && !isEmpty
                HStack(spacing: 12) {
                    Image(systemName: category.iconName)
                        .foregroundStyle(isEmpty ? AppColor.tertiaryText : AppColor.accent)
                        .frame(width: 30, height: 30)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text(category.chineseName)
                        .font(AppFont.body(.medium))
                        .foregroundStyle(isEmpty ? AppColor.secondaryText : AppColor.primaryText)
                    Spacer()
                    if isEmpty {
                        Text("—")
                            .font(AppFont.callout(design: .monospaced))
                            .foregroundStyle(AppColor.secondaryText)
                    } else {
                        Text(FormatHelpers.bytes(info.size))
                            .font(AppFont.callout(design: .monospaced))
                            .foregroundStyle(AppColor.secondaryText)
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(AppFont.caption(.semibold))
                            .foregroundStyle(AppColor.tertiaryText)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if !isEmpty {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                            expandedCategory = isExpanded ? nil : category
                            showsAllItems = false
                        }
                    }
                }
                .accessibilityAddTraits(isEmpty ? [] : .isButton)
                .accessibilityLabel(
                    isEmpty
                        ? String(format: String(localized: "%@：无候选"), String(category.chineseName))
                        : String(format: String(localized: "%@：展开查看明细"), String(category.chineseName))
                )
                .padding(.vertical, 10)
                if isExpanded, let items = itemsByCategory[category] {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(showsAllItems ? items : Array(items.prefix(previewLimit))) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.url.path)
                                    .font(AppFont.caption(design: .monospaced))
                                    .foregroundStyle(AppColor.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                HStack(spacing: 10) {
                                    Label(item.ruleID, systemImage: "checkmark.seal")
                                        .font(AppFont.caption(.medium))
                                        .foregroundStyle(AppColor.accent)
                                    Text(
                                        item.confidence == .confirmed
                                            ? String(localized: "已验证")
                                            : (item.confidence == .likely ? String(localized: "疑似") : String(localized: "未验证"))
                                    )
                                    .font(AppFont.caption(.medium))
                                    .foregroundStyle(AppColor.secondaryText)
                                    Text(FormatHelpers.bytes(item.allocatedSize))
                                        .font(AppFont.caption(.medium, design: .monospaced))
                                        .foregroundStyle(AppColor.secondaryText)
                                    Text(
                                        item.fingerprint.entryCount == 1
                                            ? String(localized: "1 项")
                                            : String(format: String(localized: "%@ 项"), String(item.fingerprint.entryCount))
                                    )
                                    .font(AppFont.caption(.medium, design: .monospaced))
                                    .foregroundStyle(AppColor.tertiaryText)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppColor.control.opacity(0.5))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        if items.count > previewLimit {
                            Button(
                                showsAllItems
                                    ? String(localized: "收起明细") : String(format: String(localized: "展开全部 %@ 项"), String(items.count))
                            ) {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                                    showsAllItems.toggle()
                                }
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(AppColor.accent)
                        }
                    }
                    .padding(.bottom, 10)
                }
                if category != CacheCategory.cleanableCases.last {
                    Divider().overlay(AppColor.border)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct CleanupActionBar: View {
    let library: LibraryRecord
    let result: LibraryScanResult
    let store: LibraryStore
    private var protectedAnalysisSize: Int64 {
        result.observedCacheItems.reduce(0) { $0 + $1.allocatedSize }
    }

    private var isBelowThreshold: Bool {
        library.cleanableDisplaySize < LibraryStore.minimumCleanableSize
    }

    /// 本库正在单库清理中：按钮切换为「取消清理」，进度移到左侧文案区。
    private var isCleaningThisLibrary: Bool {
        store.isCleaning && !store.isBatchCleaning && store.cleaningLibraryID == library.id
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("可清理空间")
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                    Text(FormatHelpers.bytes(library.cleanableDisplaySize))
                        .font(AppFont.heading(.bold, design: .rounded))
                        .monospacedDigit()
                }
                if isCleaningThisLibrary {
                    Text(actionTitle)
                        .font(AppFont.caption(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                        .lineLimit(1)
                } else if library.pendingFreedSize == 0, let estimate = result.reclaimableEstimate {
                    Text(reclaimEstimateText(estimate))
                        .font(AppFont.caption(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                        .lineLimit(1)
                        .help(reclaimEstimateText(estimate))
                }
            }
            Spacer(minLength: 0)
            if isCleaningThisLibrary {
                Button(String(localized: "取消清理")) {
                    store.cancelCleanup()
                }
                .buttonStyle(QueueActionButtonStyle(enabled: true))
                .frame(width: LayoutMetrics.cleanupActionCardWidth)
                .help(String(localized: "在当前条目完成后停止，已清理部分保留"))
                .accessibilityLabel(String(localized: "取消清理"))
            } else {
                Button(actionTitle) {
                    store.requestClean(library)
                }
                .buttonStyle(PrimaryActionButtonStyle(enabled: !isBelowThreshold && !store.isPreflighting && !store.isCleaning))
                .frame(width: LayoutMetrics.cleanupActionCardWidth)
                .disabled(isBelowThreshold || store.isPreflighting || store.isCleaning)
                .help(actionHelp)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(AppColor.workspace)
        .overlay(alignment: .top) { Divider().overlay(AppColor.border) }
        .help(
            protectedAnalysisSize > 0
                ? String(format: String(localized: "已保护分析文件 %@"), String(FormatHelpers.bytes(protectedAnalysisSize))) : "")
    }

    /// min==max 时显示单值，避免「2.46 GB–2.46 GB」这类同值范围。
    private func reclaimEstimateText(_ estimate: ReclaimableSpaceEstimate) -> String {
        let minText = FormatHelpers.bytes(estimate.minimumBytes)

        let maxText = FormatHelpers.bytes(estimate.maximumBytes)
        return minText == maxText
            ? String(format: String(localized: "彻底删除后预计可释放 %@"), String(minText))
            : String(format: String(localized: "彻底删除后预计 %@–%@"), String(minText), String(maxText))
    }

    private var actionTitle: String {
        if store.isPreflighting {
            return String(
                format: String(localized: "正在检查 %@/%@"), String(store.cleanupPreparationCompleted), String(store.cleanupPreparationTotal))
        }
        if store.isBatchCleaning {
            return String(format: String(localized: "正在清理 %@/%@"), String(store.batchCleanupCompleted), String(store.batchCleanupTotal))
        }
        if store.isCleaning && store.cleaningLibraryID == library.id {
            return String(format: String(localized: "正在清理 %@/%@"), String(store.singleCleanupCompleted), String(store.singleCleanupTotal))
        }
        if isBelowThreshold {
            return String(format: String(localized: "低于 %@"), String(FormatHelpers.bytes(LibraryStore.minimumCleanableSize)))
        }
        return String(localized: "开始清理")
    }

    private var actionHelp: String {
        if isBelowThreshold {
            return String(format: String(localized: "可清理空间低于 %@，已自动跳过"), String(FormatHelpers.bytes(LibraryStore.minimumCleanableSize)))
        }
        if let seconds = store.estimatedCleanupDuration(forBytes: library.cleanableDisplaySize, volumeID: library.volumeID) {
            return String(format: String(localized: "预计耗时 %@"), String(FormatHelpers.estimatedTime(seconds)))
        }
        return String(localized: "将生成文件移入废纸篓")
    }
}

/// WP-3：库外链接原片的只读提示。仅在存在库外软链接时显示一行，
/// 不进入清理计划，也不改变任何删除决策。
struct ExternalOriginalMediaHint: View {
    let summary: ExternalOriginalMediaSummary
    var body: some View {
        if summary.externalSymlinkCount > 0 {
            Label(hintText, systemImage: "link")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.warning)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .help(hintText)
        }
    }

    private var hintText: String {
        if summary.brokenSymlinkCount > 0 {
            return String(
                format: String(localized: "含 %@ 个库外链接原片（%@ 个目标离线），归档前请先核对媒体"),
                String(summary.externalSymlinkCount), String(summary.brokenSymlinkCount))
        }
        return String(
            format: String(localized: "含 %@ 个库外链接原片，归档移盘前建议先在 FCP 中合并媒体"),
            String(summary.externalSymlinkCount))
    }
}

struct CleanupStatus: View {
    let library: LibraryRecord
    let store: LibraryStore
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Group {
                if let error = library.cleanupError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(AppColor.danger)
                        Text(error)
                            .foregroundStyle(AppColor.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                } else if let cleanup = library.lastCleanup {
                    HStack(spacing: 8) {
                        Image(systemName: cleanup.errors.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(cleanup.errors.isEmpty ? AppColor.success : AppColor.danger)
                        Text(String(format: String(localized: "移入废纸篓 %@"), String(FormatHelpers.bytes(cleanup.freedAllocatedSize))))
                        if let before = library.cleanupBeforeSize, let after = library.cleanupAfterSize {
                            Text("\(FormatHelpers.bytes(before)) → \(FormatHelpers.bytes(after))")
                                .foregroundStyle(AppColor.secondaryText)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(AppFont.callout(.medium))
            if library.cleanupError != nil {
                Text(recoveryAdvice)
                    .font(AppFont.small(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                if let failure = library.preflightFailure {
                    Button(requiresRescan(failure) ? String(localized: "重新扫描") : String(localized: "重新检查")) {
                        if requiresRescan(failure) {
                            store.scan(library, force: true)
                        } else if library.failedCleanupPlan != nil {
                            store.requestRetry(library)
                        } else {
                            store.requestClean(library)
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(AppColor.accent)
                    .disabled(store.isPreflighting || store.isCleaning || library.isScanning || library.isQueued)
                }
            }
            if library.cleanupError == nil, let snapshotDate = library.lastCleanup?.snapshotDate {
                Label(
                    String(
                        format: String(localized: "已创建本地快照 %@，系统可按需自动回收"), String(snapshotDate.formatted(date: .omitted, time: .shortened))),
                    systemImage: "camera.on.rectangle"
                )
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.tertiaryText)
            }
            if library.preflightFailure == nil, let retryPlan = library.failedCleanupPlan {
                Button(String(format: String(localized: "重试失败项 %@"), String(retryPlan.entries.count))) {
                    store.requestRetry(library)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(AppColor.accent)
                .disabled(store.isPreflighting || store.isCleaning)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(library.cleanupError != nil ? AppColor.danger.opacity(0.10) : AppColor.panel)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(library.cleanupError != nil ? AppColor.danger.opacity(0.28) : AppColor.border.opacity(0.6), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func requiresRescan(_ failure: PreflightFailure) -> Bool {
        switch failure {
        case .unknown, .known(.volumeOffline), .known(.invalidLibrary), .known(.unknownStructure),
            .known(.fileChanged), .known(.scanIncomplete):
            true
        case .known(.libraryInUse), .known(.readOnlyVolume), .known(.permissionDenied), .known(.trashFailed):
            false
        }
    }

    private var recoveryAdvice: String {
        guard case .some(.known(let error)) = library.preflightFailure else {
            return String(localized: "检查资源库和磁盘状态，仍失败时请重新扫描。")
        }
        switch error {
        case .libraryInUse:
            return String(localized: "在 Final Cut Pro 中关闭此资源库；若仍受阻，退出 FCP 后重新检查。")
        case .volumeOffline:
            return String(localized: "连接原磁盘并确认已挂载，然后重新扫描。")
        case .readOnlyVolume:
            return String(localized: "检查磁盘只读状态和缓存目录的写入权限，再重新检查。")
        case .permissionDenied:
            return String(localized: "在 Finder 中检查资源库和缓存目录的访问权限，再重新检查。")
        case .invalidLibrary, .unknownStructure, .fileChanged, .scanIncomplete:
            return String(localized: "资源库或缓存已变化，请重新扫描后再清理。")
        case .trashFailed:
            return String(localized: "检查磁盘空间和废纸篓权限，再重新检查。")
        }
    }
}
