// [INPUT]: LibraryStore 的全局界面状态及系统拖放、焦点事件。
// [OUTPUT]: 主窗口布局、确认弹层与清理通知。
// [POS]: App 根视图；连接侧栏、详情和全局浮层。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import AppKit

import SwiftUI

import UniformTypeIdentifiers

import FCPLibraryCleanerCore

struct ContentView: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var store = LibraryStore.shared

    @State private var isDropTargeted = false

    @FocusState private var isSearchFocused: Bool

    @ViewBuilder

    var body: some View {

        Group {

            if #available(macOS 26.0, *) {

                GlassEffectContainer { appContent }
                    .safeAreaInset(edge: .top, spacing: 0) { noticeInset }

            } else {

                appContent
                    .safeAreaInset(edge: .top, spacing: 0) { noticeInset }

            }

        }

        .frame(minWidth: LayoutMetrics.windowMinWidth, minHeight: LayoutMetrics.windowMinHeight)

        .preferredColorScheme(store.appearanceMode.colorScheme)

        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: store.cleanupNotice?.id)

    }

    /// 通知以 safeAreaInset 参与布局：出现时把内容整体下推而非悬浮遮挡，
    /// 详情头部控件始终可达；inset 内容在 GlassEffectContainer 之外，避免玻璃融合。
    @ViewBuilder
    private var noticeInset: some View {

        if let notice = store.cleanupNotice {

            CleanupNoticeView(
                notice: notice,
                dismiss: {
                    store.dismissCleanupNotice()
                },
                restore: { entryID in
                    store.restoreVaultFromNotice(entryID: entryID)
                },
                restoreBusy: store.cleanupHistory.isBusy,
                onHover: { hovering in
                    store.setCleanupNoticeHoverPaused(hovering)
                }
            )

            .frame(maxWidth: .infinity, alignment: .trailing)

            .padding(.trailing, LayoutMetrics.contentHorizontalPadding + 12)

            .padding(.top, 8)

            .transition(.move(edge: .top).combined(with: .opacity))

        }

    }

    private var appContent: some View {

        VStack(spacing: 0) {

            AppHeader(store: store)

            MainWorkspace(store: store, isDropTargeted: isDropTargeted, searchFocused: $isSearchFocused)

                .padding(.horizontal, LayoutMetrics.contentHorizontalPadding)

                .padding(.bottom, LayoutMetrics.contentBottomPadding)

        }

        .frame(minWidth: LayoutMetrics.windowMinWidth, minHeight: LayoutMetrics.windowMinHeight)

        .background(Color.clear.ignoresSafeArea())

        .onKeyPress(.space) {

            guard !isSearchFocused, !store.isDiscovering else { return .ignored }

            // 空格是 macOS 滚动视图的标准翻页键：焦点已落在滚动内容上时让位给系统滚动，

            // 只在无滚动焦点的空闲场景才触发自动扫描。

            if let responder = NSApp.keyWindow?.firstResponder,

               responder is NSScrollView || responder is NSClipView {

                return .ignored

            }

            store.discoverLibraries()

            return .handled

        }

        .task { store.beginAutomaticDiscovery() }

        .onReceive(NotificationCenter.default.publisher(for: .focusLibrarySearch)) { _ in

            isSearchFocused = true

        }

        .onChange(of: store.appearanceMode) { _, mode in

            mode.applyToApplication()

        }

        // 筛选结果变化（清理落账/扫描完成）使选中项失效时，把回退选择写回
        // selectedID，避免详情面板与侧栏高亮脱节。
        .onChange(of: store.filteredLibraries.map(\.id)) { _, _ in

            store.reconcileFilteredLibraries()

        }

        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in

            for provider in providers {

                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in

                    guard let data = item as? Data,

                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }

                    Task { @MainActor in store.add(libraryURLs: [url]) }

                }

            }

            return !providers.isEmpty

        }

        .sheet(item: $store.cleanConfirmation) { confirmation in

            SingleCleanConfirmationSheet(confirmation: confirmation, store: store)

        }

        .sheet(item: $store.batchCleanConfirmation) { confirmation in

            BatchCleanConfirmationSheet(confirmation: confirmation, store: store)

        }

        .sheet(item: $store.cleanupSummary) { summary in

            CleanupSummarySheet(summary: summary)

        }

    }

}

func shortPath(_ url: URL, maxComponents: Int = 3) -> String {

    let components = url.pathComponents.filter { $0 != "/" }

    if components.count <= maxComponents { return url.path }

    return ".../" + components.suffix(maxComponents).joined(separator: "/")

}

extension CacheCategory {
    /// 界面展示的类目集：标准三类 + 扫描结果中实际出现的低价值类目。
    static func displayCases(for result: LibraryScanResult?) -> [CacheCategory] {
        displayCases(in: result?.cacheItems.map(\.category) ?? [])
    }

    static func displayCases(in present: [CacheCategory]) -> [CacheCategory] {
        var categories = CacheCategory.cleanableCases
        let presentSet = Set(present)
        categories.append(contentsOf: presentSet.subtracting(categories).sorted { $0.rawValue < $1.rawValue })
        return categories
    }

    var chineseName: String {

        switch self {

        case .renderFiles: String(localized: "渲染文件")

        case .proxyMedia: String(localized: "代理媒体")

        case .optimizedMedia: String(localized: "优化媒体")

        case .analysisFiles: String(localized: "分析文件")

        case .opticalFlow: String(localized: "光流分析")

        case .stabilization: String(localized: "稳定分析")

        case .thumbnails: String(localized: "缩略图缓存")

        case .waveform: String(localized: "波形缓存")

        case .otherCache: String(localized: "其他缓存")

        }

    }

    var iconName: String {

        switch self {

        case .renderFiles: "film"

        case .proxyMedia: "rectangle.stack"

        case .optimizedMedia: "bolt.horizontal"

        default: "folder"

        }

    }

}
