// [INPUT]: LibraryStore 状态、系统窗口打开入口与 Finder。
// [OUTPUT]: 主窗口标题栏及历史、设置、扫描操作。
// [POS]: App 全局导航；历史和设置在独立窗口展示。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

struct AppHeader: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: LibraryStore
    @ScaledMetric(relativeTo: .largeTitle) private var appNameSize: CGFloat = 25
    var body: some View {
        HStack(spacing: 18) {
            CleanerVectorMark()
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text("FCP Cleaner")
                    .font(.system(size: appNameSize, weight: .bold, design: .rounded))
                Text("自动扫描 · 安全清理")
                    .font(AppFont.body(.medium))
                    .foregroundStyle(AppColor.secondaryText)
            }
            Spacer(minLength: 18)
            Button {
                if let library = store.selectedLibrary {
                    NSWorkspace.shared.activateFileViewerSelecting([library.url])
                }
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(HeaderButtonStyle())
            .disabled(store.showsDashboard || store.selectedLibrary == nil)
            .accessibilityLabel("在 Finder 中显示")
            .help("在 Finder 中显示当前资源库")
            Button {
                store.showsDashboard.toggle()
            } label: {
                Image(systemName: "chart.bar.doc.horizontal")
            }
            .buttonStyle(HeaderButtonStyle())
            .accessibilityLabel("总览").accessibilityValue(store.showsDashboard ? String(localized: "按盘腾空间") : String(localized: "资源库"))
            .help("总览：合计、各卷压力与推荐")
            Button {
                openWindow(id: AuxiliaryWindowID.history)
            } label: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .buttonStyle(HeaderButtonStyle())
            .accessibilityLabel("记录")
            Button {
                openSettings()
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .buttonStyle(HeaderButtonStyle())
            .accessibilityLabel("设置")
            Button {
                store.discoverLibraries()
            } label: {
                Label(
                    store.isDiscovering ? String(localized: "扫描中") : String(localized: "自动扫描"),
                    systemImage: store.isDiscovering ? "hourglass" : "arrow.clockwise"
                )
                .symbolEffect(.pulse, isActive: store.isDiscovering && !reduceMotion)
            }
            .buttonStyle(HeaderButtonStyle())
            .disabled(store.isDiscovering)
            .accessibilityLabel(store.isDiscovering ? String(localized: "正在扫描资源库") : String(localized: "自动扫描资源库"))
            .help("自动扫描资源库 (空格键)")
            Button(action: store.openLibraryPanel) {
                Label("添加资源库", systemImage: "plus")
            }
            .buttonStyle(HeaderButtonStyle())
        }
        .padding(.horizontal, LayoutMetrics.headerHorizontalPadding)
        .padding(.top, LayoutMetrics.headerTopPadding)
        .padding(.bottom, LayoutMetrics.headerBottomPadding)
        .background(Color.clear)
    }
}

struct CleanerVectorMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(AppColor.brand)
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    star
                    star
                }
                HStack(spacing: 6) {
                    star
                    star
                }
            }
        }
        .frame(width: 48, height: 48)
        .shadow(color: AppColor.brand.opacity(0.35), radius: 10, y: 4)
        .accessibilityHidden(true)
    }

    private var star: some View {
        Image(systemName: "star.fill")
            .font(AppFont.small(.semibold))
            .foregroundStyle(AppColor.onAccent.opacity(0.88))
    }
}
