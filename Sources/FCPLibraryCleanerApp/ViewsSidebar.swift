// [INPUT]: LibraryStore 的筛选、选择、扫描与批量清理状态。
// [OUTPUT]: 主工作区、资源库侧栏、扫描进度与独立于列表的批量操作入口。
// [POS]: App 导航层；侧栏选择决定详情内容，不执行文件清理。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

struct MainWorkspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: LibraryStore
    let isDropTargeted: Bool
    var searchFocused: FocusState<Bool>.Binding
    /// 存档恢复在后台进行：短暂宽限期内列表为空属正常，不闪现「还没有资源库」；
    /// 宽限期后仍未恢复（如磁盘休眠唤醒慢）则照常显示拖放区，不把用户锁在空白界面。
    @State private var restoreGraceElapsed = false
    var body: some View {
        let showsBatchBar = store.showsBatchActionBar && !store.showsDashboard
        workspace
            .overlay(alignment: .bottomTrailing) {
                if showsBatchBar {
                    BatchActionBar(store: store)
                        .padding(.trailing, LayoutMetrics.batchBarTrailingInset)
                        .padding(.bottom, LayoutMetrics.batchBarBottomInset)
                        .transition(
                            .asymmetric(
                                insertion: .opacity.combined(with: .offset(y: 16)),
                                removal: .opacity.combined(with: .offset(y: 8))
                            )
                        )
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: showsBatchBar)
    }

    @ViewBuilder
    private var workspace: some View {
        if store.libraries.isEmpty && !store.showsDashboard {
            if store.hasRestoredPersistedState || restoreGraceElapsed {
                EmptyDropZone(store: store, isDropTargeted: isDropTargeted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        try? await Task.sleep(for: .milliseconds(400))
                        restoreGraceElapsed = true
                    }
            }
        } else if store.showsDashboard {
            DashboardView(store: store)
        } else {
            HStack(alignment: .top, spacing: 12) {
                LibrarySidebar(store: store, searchFocused: searchFocused)
                    .frame(width: LayoutMetrics.sidebarWidth)
                Group {
                    if store.batchSelectedIDs.count > 1 && !store.showsBatchDetail {
                        BatchChecklist(store: store)
                    } else if let library = store.selectedLibrary {
                        LibraryPanel(library: library, store: store)
                    } else {
                        NoCleanupView(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct LibrarySidebar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isListFocused: Bool
    @Bindable var store: LibraryStore
    var searchFocused: FocusState<Bool>.Binding
    var body: some View {
        let fastestGrowingID = store.fastestGrowingLibraryID
        VStack(spacing: 0) {
            controls
            Divider().overlay(AppColor.border)
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3, pinnedViews: .sectionHeaders) {
                        ForEach(sections) { section in
                            Section {
                                ForEach(section.libraries) { library in
                                    LibraryRow(
                                        library: library, store: store, searchFocused: searchFocused,
                                        listFocused: $isListFocused,
                                        isFastestGrowing: library.id == fastestGrowingID
                                    )
                                    .id(library.id)
                                }
                            } header: {
                                SidebarDiskHeader(section: section, store: store)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 10)
                }
                .scrollIndicators(.hidden)
                .focusable()
                .focusEffectDisabled()
                .focused($isListFocused)
                .onMoveCommand { direction in
                    guard !searchFocused.wrappedValue else { return }
                    switch direction {
                    case .up: store.moveSelection(by: -1)

                    case .down: store.moveSelection(by: 1)
                    default: break
                    }
                }
                .onChange(of: store.lastKeyboardSelectionID) { _, id in
                    guard let id else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        scrollProxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            Divider().overlay(AppColor.border)
            scanHealthFooter
        }
        .frame(maxHeight: .infinity)
        .compatibleGlassEffect(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            fallbackColor: AppColor.workspace
        )
    }

    private var scanHealthFooter: some View {
        let health = store.scanHealthSummary
        return HStack(spacing: 6) {
            if health.failed.isEmpty && health.neverScanned == 0 {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AppColor.success)
                Text("全部扫描完成")
                    .foregroundStyle(AppColor.secondaryText)
            } else {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(AppColor.danger)
                Text(
                    health.failed.isEmpty
                        ? String(format: String(localized: "待扫描 %@ 个"), String(health.neverScanned))
                        : String(format: String(localized: "扫描失败 %@ 个"), String(health.failed.count))
                )
                .foregroundStyle(AppColor.secondaryText)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(String(format: String(localized: "资源库 %@ 个"), String(health.total)))
                .foregroundStyle(AppColor.tertiaryText)
        }
        .font(AppFont.small(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var controls: some View {
        let counts = store.countsByFilter
        return VStack(spacing: 8) {
            // 原生胶囊分段条：整体底槽 + 均分自适应，保证紧凑与原生整洁感
            HStack(spacing: 0) {
                ForEach(LibraryFilter.allCases) { filter in
                    let count = counts[filter] ?? 0
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            store.setFilter(filter)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(filter.title)
                                .font(AppFont.small(.medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                            Text(count.formatted())
                                .monospacedDigit()
                                .font(AppFont.caption(.semibold))
                                .foregroundStyle(filter == store.libraryFilter ? AppColor.onAccent.opacity(0.9) : AppColor.tertiaryText)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if filter == store.libraryFilter {
                                Capsule()
                                    .fill(AppColor.accent)
                                    .shadow(color: AppColor.accent.opacity(0.25), radius: 3, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(filter == store.libraryFilter ? AppColor.onAccent : AppColor.secondaryText)
                    .accessibilityLabel(String(format: String(localized: "%@，%@ 个资源库"), String(filter.title), String(count)))
                    .accessibilityAddTraits(filter == store.libraryFilter ? [.isButton, .isSelected] : .isButton)
                }
            }
            .padding(3)
            .background(AppColor.control)
            .clipShape(Capsule())
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(AppFont.small(.semibold))
                        .foregroundStyle(AppColor.tertiaryText)
                    TextField("搜索资源库", text: $store.searchText)
                        .textFieldStyle(.plain)
                        .font(AppFont.callout(.medium))
                        .focused(searchFocused)
                        .onSubmit {
                            // 回车选中首个搜索结果并退出搜索，形成 ⌘F → 输入 → 回车 的键盘流。
                            if let first = store.filteredLibraries.first {
                                store.select(first)
                            }
                            searchFocused.wrappedValue = false
                        }
                    if !store.searchText.isEmpty {
                        Button {
                            store.searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(AppFont.callout())
                                .foregroundStyle(AppColor.tertiaryText)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清除搜索")
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(AppColor.control)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Menu {
                    ForEach(LibrarySort.allCases) { sort in
                        Button {
                            store.librarySort = sort
                        } label: {
                            if sort == store.librarySort {
                                Label(sort.title, systemImage: "checkmark")
                            } else {
                                Text(sort.title)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(AppFont.small(.semibold))
                        .foregroundStyle(AppColor.secondaryText)
                        .frame(width: 28, height: 28)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .accessibilityLabel(String(format: String(localized: "排序：%@"), String(store.librarySort.title)))
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(format: String(localized: "排序：%@"), String(store.librarySort.title)))
                Menu {
                    ForEach(InactivityFilter.allCases) { filter in
                        Button {
                            store.setInactivityFilter(filter)
                        } label: {
                            if filter == store.inactivityFilter {
                                Label(filter.title, systemImage: "checkmark")
                            } else {
                                Text(filter.title)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "clock")
                        .font(AppFont.callout(.semibold))
                        .foregroundStyle(AppColor.secondaryText)
                        .frame(width: 28, height: 28)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .accessibilityLabel(String(format: String(localized: "筛选：%@"), String(store.inactivityFilter.title)))
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(store.inactivityFilter.title)
                if store.libraryFilter == .waiting {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            store.toggleSelectAllCleanableLibraries()
                        }
                    } label: {
                        Image(systemName: store.areAllCleanableLibrariesSelected ? "checkmark.circle.fill" : "checkmark.circle")
                            .font(AppFont.small(.semibold))
                            .foregroundStyle(store.areAllCleanableLibrariesSelected ? AppColor.accent : AppColor.secondaryText)
                            .frame(width: 28, height: 28)
                            .background(AppColor.control)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.hasSelectableBatchCandidates)
                    .accessibilityLabel(store.areAllCleanableLibrariesSelected ? String(localized: "取消全选") : String(localized: "全选"))
                    .help(store.areAllCleanableLibrariesSelected ? String(localized: "取消全选") : String(localized: "全选"))
                }
            }
        }
        .padding(12)
    }

    private var sections: [SidebarSection] {
        let grouped = Dictionary(grouping: store.filteredLibraries, by: \.volumeURL)
        return
            grouped
            .map { volumeURL, records in
                SidebarSection(
                    volumeURL: volumeURL,
                    name: records.first?.volumeName ?? volumeURL.lastPathComponent,
                    libraries: records,
                    totalCleanable: records.filter { store.canCleanRecord($0) }.reduce(0) { total, record in
                        total + (record.scanResult?.cacheItems.filter {
                            record.isPermitted($0) && (record.inventory.items[$0.url]?.volume ?? record.volumeURL) == volumeURL
                        }.reduce(0) { $0 + $1.allocatedSize } ?? 0)
                    }
                )
            }
            .sorted {
                if $0.totalCleanable != $1.totalCleanable { return $0.totalCleanable > $1.totalCleanable }
                return $0.volumeURL.path < $1.volumeURL.path
            }
    }
}

/// v5.0 5.1：批量清理迷你检视卡——多库合并存储构成 + 就地取消个别库。
struct NoCleanupView: View {
    let store: LibraryStore
    @ScaledMetric(relativeTo: .title2) private var emptyIconSize: CGFloat = 36
    @ScaledMetric(relativeTo: .title2) private var emptyTitleSize: CGFloat = 19
    var body: some View {
        VStack(spacing: 13) {
            Image(systemName: emptyIcon)
                .font(.system(size: emptyIconSize, weight: .light))
                .foregroundStyle(store.libraryFilter == .waiting ? AppColor.success : AppColor.secondaryText)
            Text(emptyTitle)
                .font(.system(size: emptyTitleSize, weight: .semibold, design: .rounded))
            Text(emptySubtitle)
                .font(AppFont.callout(.medium))
                .foregroundStyle(AppColor.secondaryText)
            Button("重新扫描") { store.discoverLibraries() }
                .buttonStyle(HeaderButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .compatibleGlassEffect(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            fallbackColor: AppColor.workspace
        )
    }

    private var emptyIcon: String {
        switch store.libraryFilter {
        case .waiting: "checkmark.circle.fill"
        case .scanning: "clock"
        case .skipped: "line.3.horizontal.decrease.circle"
        case .ignored: "bell.slash"
        }
    }

    private var emptyTitle: String {
        switch store.libraryFilter {
        case .waiting: String(localized: "暂无需要清理的资源库")

        case .scanning: String(localized: "没有扫描任务")

        case .skipped: String(localized: "没有已跳过的资源库")

        case .ignored: String(localized: "没有已忽略的资源库")
        }
    }

    private var emptySubtitle: String {
        switch store.libraryFilter {
        case .waiting:
            String(format: String(localized: "可清理空间低于 %@ 的项目会自动跳过"), String(FormatHelpers.bytes(LibraryStore.minimumCleanableSize)))

        case .scanning: String(localized: "扫描任务最多同时运行 3 个")

        case .skipped: String(format: String(localized: "低于 %@ 的资源库会显示在这里"), String(FormatHelpers.bytes(LibraryStore.minimumCleanableSize)))

        case .ignored: String(localized: "右键资源库可选择「7 天内不再提醒」")
        }
    }
}

struct EmptyDropZone: View {
    let store: LibraryStore
    let isDropTargeted: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var dropIconSize: CGFloat = 39
    @ScaledMetric(relativeTo: .title2) private var dropTitleSize: CGFloat = 20
    var body: some View {
        VStack(spacing: 14) {
            if store.isDiscovering {
                ProgressView()
                    .controlSize(.large)
                    .tint(AppColor.accent)
            } else {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: dropIconSize, weight: .light))
                    .foregroundStyle(AppColor.secondaryText)
            }
            Text(store.isDiscovering ? String(localized: "正在查找 FCP 资源库") : String(localized: "拖入 .fcpbundle 资源库"))
                .font(.system(size: dropTitleSize, weight: .semibold, design: .rounded))
            Text(store.isDiscovering ? String(localized: "发现后将自动扫描") : String(localized: "双击此处选择"))
                .font(AppFont.body(.medium))
                .foregroundStyle(AppColor.secondaryText)
            if let error = store.discoveryError {
                Text(error)
                    .font(AppFont.caption())
                    .foregroundStyle(AppColor.danger)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .compatibleGlassEffect(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            tint: isDropTargeted ? AppColor.accent : nil,
            fallbackColor: isDropTargeted ? AppColor.accent.opacity(0.12) : AppColor.workspace
        )
        .overlay {
            // 保留虚线拖放落点指示
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(
                    isDropTargeted ? AppColor.accent : AppColor.dashedBorder,
                    style: StrokeStyle(lineWidth: 2, dash: [11, 9])
                )
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: store.openLibraryPanel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(store.isDiscovering ? String(localized: "正在查找 FCP 资源库") : String(localized: "拖入 .fcpbundle 资源库，或双击选择"))
        .accessibilityAddTraits(.isButton)
    }
}
