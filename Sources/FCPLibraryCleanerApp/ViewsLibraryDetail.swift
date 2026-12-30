// [INPUT]: SwiftUI 状态、资源库扫描结果与 LibraryStore 的清理预检入口。
// [OUTPUT]: 分段资源库详情、扫描结果、原片核对、候选目录与固定清理操作栏。
// [POS]: App 详情界面；只展示扫描数据，清理决策交给 LibraryStore。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Charts
import FCPLibraryCleanerCore
import SwiftUI

struct LibraryPanel: View {
    @Bindable var library: LibraryRecord
    let store: LibraryStore
    @ScaledMetric(relativeTo: .body) private var headerIconSize: CGFloat = 20
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: headerIconSize))
                    .foregroundStyle(AppColor.accent)
                    .frame(width: 42, height: 42)
                    .background(AppColor.control)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(library.displayName)
                        .font(AppFont.title(.semibold, design: .rounded))
                    Text(shortPath(library.url))
                        .font(AppFont.small(design: .monospaced))
                        .foregroundStyle(AppColor.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(library.url.path)
                }
                Spacer()
                if store.batchSelectedIDs.count > 1 {
                    Button("已选清单") { store.showsBatchDetail = false }.buttonStyle(.borderless)
                }
                ProtectionButton(store: store, record: library)
                LibraryStatusBadge(library: library)
                Button {
                    store.scan(library, force: false)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(AppColor.control)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .disabled(library.isScanning || library.isQueued)
                .accessibilityLabel("重新扫描")
                .help("重新扫描（⌘R）")
                .contextMenu {
                    Button("完整重新扫描") { store.scan(library, force: true) }
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([library.url])
                    }
                    Button("拷贝资源库路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(library.url.path, forType: .string)
                    }
                }
                Menu {
                    Button {
                        store.inspect(library)
                    } label: {
                        Label("生成扫描目录树", systemImage: "list.bullet.indent")
                    }
                    .disabled(library.scanResult == nil || library.isInspecting)
                    if let report = library.inspectorReport {
                        Text(String(format: String(localized: "已检查 %@ 项"), String(report.entries.count.formatted())))
                    }
                    Button {
                        store.scan(library, force: true)
                    } label: {
                        Label("完整重新扫描", systemImage: "arrow.clockwise")
                    }
                    .disabled(library.isScanning || library.isQueued)
                    Divider()
                    if store.isLibraryIgnored(library) {
                        Button("取消忽略") { store.resumeLibrary(library) }
                    } else {
                        Button("7 天内不再提醒") { store.snoozeLibrary(library) }
                        Button("忽略所在目录的全部资源库") {
                            store.ignoreDirectory(library.url.deletingLastPathComponent())
                        }
                    }
                    Divider()
                    Button {
                        store.diagnoseVolumeAccess(library)
                    } label: {
                        Label(
                            library.isDiagnosingVolume ? String(localized: "外置盘诊断中…") : String(localized: "外置盘诊断"),
                            systemImage: "stethoscope")
                    }
                    .disabled(library.isDiagnosingVolume)
                    Button("重新授权访问") { store.reauthorizeLibraryAccess(library) }
                    if let report = library.accessReport {
                        Text(
                            report.mounted
                                ? (report.writable ? String(localized: "磁盘在线 · 可写") : String(localized: "磁盘在线 · 只读"))
                                : String(localized: "磁盘已断开或未挂载"))
                    }
                    if let at = library.lastAccessibleAt {
                        Text(String(format: String(localized: "上次可访问 %@"), String(at.formatted(date: .abbreviated, time: .shortened))))
                    }
                    Divider()
                    Button("在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([library.url])
                    }
                    Button("拷贝资源库路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(library.url.path, forType: .string)
                    }
                    Divider()
                    Button("从列表移除", role: .destructive) { store.remove([library]) }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(AppFont.body(.semibold))
                        .foregroundStyle(AppColor.secondaryText)
                        .frame(width: 32, height: 32)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .background(AppColor.control)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityLabel("资源库操作")
                .help("更多操作")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 19)
            Divider().overlay(AppColor.border)
            Group {
                if (library.isQueued || library.isScanning || library.eventRefreshPending), let previous = library.displaySnapshot {
                    UpdatingLibrary(store: store, record: library, previous: previous)
                } else if library.isQueued {
                    QueuedScanView(library: library, store: store)
                } else if library.isScanning {
                    ScanningView(library: library, store: store)
                } else if let result = library.scanResult {
                    ScanResultsView(library: library, result: result, store: store)
                } else {
                    ScanErrorView(library: library, store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .compatibleGlassEffect(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            fallbackColor: AppColor.workspace
        )
    }
}

struct ScanResultsView: View {
    private enum Section: CaseIterable {
        case overview, details, records
        var title: String {
            switch self {
            case .overview: String(localized: "概览")

            case .details: String(localized: "明细")

            case .records: String(localized: "记录")
            }
        }
    }

    @State private var section: Section = .overview
    @Bindable var library: LibraryRecord
    let result: LibraryScanResult
    let store: LibraryStore
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("资源库内容", selection: $section) {
                    ForEach(Section.allCases, id: \.self) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .tint(AppColor.accent)
                .accessibilityLabel("资源库内容")
                Spacer()
                if section == .details {
                    MediaReviewButton(store: store, only: library.id)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 16)
            .padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 16) {
                    if library.lastCleanup != nil || library.cleanupError != nil || library.failedCleanupPlan != nil {
                        CleanupStatus(library: library, store: store)
                    }
                    switch section {
                    case .overview:
                        HStack(spacing: 14) {
                            MetricCard(
                                label: String(localized: "资源库大小"), value: FormatHelpers.bytes(result.totalAllocatedSize),
                                icon: "internaldrive")
                            MetricCard(
                                label: String(localized: "可安全清理"), value: FormatHelpers.bytes(library.cleanableDisplaySize),
                                icon: "sparkles", emphasized: true)
                            MetricCard(
                                label: String(localized: "清理项目"), value: result.cacheItems.filter { library.isPermitted($0) }.count.formatted(), icon: "folder.badge.minus")
                        }
                        if library.editingLock {
                            Label("剪辑中 · 已保护", systemImage: "lock.fill").foregroundStyle(AppColor.warning)
                        }
                        let reasons = Set(result.cacheItems.compactMap { library.exclusion($0) })
                        if !library.editingLock && !reasons.isEmpty {
                            Text(reasons.sorted().joined(separator: " · ")).font(.callout).foregroundStyle(AppColor.warning)
                        }
                        GrowthRows(library: library, store: store)
                        StorageBreakdownBar(result: result)
                        EventBreakdownCard(library: library, result: result, store: store)
                    case .details:
                        if result.externalCleanableSize > 0 {
                            HStack(spacing: 10) {
                                Label(
                                    String(
                                        format: String(localized: "包含外置缓存 %@"), String(FormatHelpers.bytes(result.externalCleanableSize))),
                                    systemImage: "externaldrive.fill"
                                )
                                .font(AppFont.small(.medium))
                                .foregroundStyle(AppColor.accent)
                                Spacer(minLength: 0)
                                Button(String(localized: "在 Finder 中定位")) {
                                    locateExternalCacheRoot(for: library.url)
                                }
                                .buttonStyle(.borderless)
                                .font(AppFont.small(.medium))
                                .help(String(localized: "在 Finder 中显示外置缓存目录"))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let summary = result.externalOriginalMedia, summary.externalSymlinkCount > 0 {
                            ArchiveReadinessCard(libraryName: library.displayName, summary: summary)
                        }
                        CleanupList(result: result, scannedAt: library.lastScanned, excluding: Set(result.cacheItems.filter { !library.isPermitted($0) }.map(\.url)))
                        if !result.observedCacheItems.isEmpty {
                            ProtectedAnalysisSummaryRow(observedItems: result.observedCacheItems)
                        }
                    case .records:
                        SizeTrendCard(libraryURL: library.url)
                        GrowthRows(library: library, store: store, expanded: true)
                        LibraryHistoryPanel(library: library, store: store)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(22)
            }
            .scrollIndicators(.hidden)
            // 批量操作条悬浮右下角时为其预留底部空间，滚动到底不被遮挡。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !store.batchSelectedIDs.isEmpty {
                    Color.clear
                        .frame(height: LayoutMetrics.batchBarBottomInset + LayoutMetrics.controlHeight + 16)
                }
            }
        }
        .onChange(of: library.id) { _, _ in section = .overview }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.batchSelectedIDs.isEmpty && section != .records {
                CleanupActionBar(library: library, result: result, store: store)
            }
        }
    }

    /// WP-4：外置缓存根目录解析（lstat 软链接）在后台执行，主线程只做 Finder 跳转。
    private func locateExternalCacheRoot(for libraryURL: URL) {
        Task {
            let root = await Task.detached(priority: .userInitiated) {
                FCPStructureRules.externalCacheRoot(for: libraryURL)
            }.value
            if let root {
                NSWorkspace.shared.activateFileViewerSelecting([root])
            }
        }
    }
}

/// 库体积历史曲线（数据来自 LibrarySizeTrend 的每日扫描采样，最多 90 天）。
/// 采样不足两条时整体隐藏——没有趋势就不画趋势。
/// 按 Event 拆分的缓存分布：数据与确认弹窗的 Event 勾选完全同源，
/// 让用户在确认前就知道每个 Event 各占多少。
/// 「为什么可清理」透明化：每个类目可展开为逐目录明细——
/// 实际路径、命中的规则 ID、置信度与体积，全部来自扫描缓存的原始数据。
