// [INPUT]: LibraryStore 的筛选、批量选择与扫描状态。
// [OUTPUT]: 侧栏磁盘分组与资源库行，按清理条件和流程状态启用勾选。
// [POS]: 自 ViewsSidebar.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import SwiftUI

struct SidebarSection: Identifiable {
    let volumeURL: URL
    let name: String
    let libraries: [LibraryRecord]
    let totalCleanable: Int64
    var id: URL { volumeURL }
}

struct SidebarDiskHeader: View {
    let section: SidebarSection
    let store: LibraryStore
    private var isSelected: Bool { store.selectedVolumeURL == section.volumeURL }

    private var isLowSpace: Bool { store.lowSpaceWarnings.contains { $0.volumeURL == section.volumeURL } }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: isLowSpace ? "externaldrive.badge.exclamationmark" : "externaldrive.fill")
                .font(AppFont.small(.semibold))
                .foregroundStyle(isSelected ? AppColor.accent : (isLowSpace ? AppColor.danger : AppColor.tertiaryText))
            Text(section.name)
                .font(AppFont.small(.semibold))
                .foregroundStyle(isSelected ? AppColor.primaryText : AppColor.secondaryText)
                .lineLimit(1)
            Text(FormatHelpers.bytes(section.totalCleanable))
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.secondaryText)
                .monospacedDigit()
            Spacer(minLength: 4)
            Text(String(format: String(localized: "%@ 个"), String(section.libraries.count)))
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.tertiaryText)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard store.libraryFilter == .waiting else { return }
            store.selectVolume(section.volumeURL)
        }
        .allowsHitTesting(store.libraryFilter == .waiting)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            String(
                format: String(localized: "%@，%@ 个资源库，可清理 %@"), String(section.name), String(section.libraries.count),
                String(FormatHelpers.bytes(section.totalCleanable)))
        )
        .accessibilityHint(store.libraryFilter == .waiting ? String(localized: "点按只显示此磁盘的资源库") : "")
        .accessibilityAddTraits(store.libraryFilter == .waiting ? .isButton : [])
        .help(store.libraryFilter == .waiting ? (isSelected ? String(localized: "显示全部磁盘") : String(localized: "只显示此磁盘")) : section.name)
    }
}

struct LibraryRow: View {
    let library: LibraryRecord
    let store: LibraryStore
    var searchFocused: FocusState<Bool>.Binding
    var listFocused: FocusState<Bool>.Binding
    var isFastestGrowing = false
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isSelected: Bool { library.id == store.selectedID }

    private var isBatchSelected: Bool { store.batchSelectedIDs.contains(library.id) && store.canCleanRecord(library) }

    var body: some View {
        HStack(spacing: 9) {
            leadingMark
            Button {
                store.showsBatchDetail = true
                store.selectedID = library.id
                store.showsDashboard = false
                searchFocused.wrappedValue = false
                listFocused.wrappedValue = true
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(library.displayName)
                                .font(AppFont.body(.medium))
                                .foregroundStyle(AppColor.primaryText)
                                .lineLimit(1)
                            if library.editingLock {
                                Image(systemName: "lock.fill").foregroundStyle(AppColor.warning).accessibilityLabel("剪辑中")
                            } else if isFastestGrowing {
                                Label("增长最快", systemImage: "arrow.up.forward")
                                    .font(AppFont.caption(.bold))
                                    .foregroundStyle(AppColor.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(AppColor.accent.opacity(0.14))
                                    .clipShape(Capsule())
                                    .help("该资源库一周内体积增长最快")
                            }
                        }
                        Text(subtitle)
                            .font(AppFont.small(.medium))
                            .foregroundStyle(
                                library.scanError != nil || library.cleanupError != nil ? AppColor.danger : AppColor.tertiaryText
                            )
                            .lineLimit(1)
                            .help(library.cleanupError ?? "")
                        if library.isScanning {
                            let partial = library.scanPartialResults
                            GeometryReader { geometry in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(AppColor.control)
                                    if let partial, partial.totalDirectories > 0 {
                                        Capsule()
                                            .fill(AppColor.accent)
                                            .frame(
                                                width: geometry.size.width
                                                    * min(1, Double(partial.completedDirectories) / Double(partial.totalDirectories)))
                                    }
                                }
                            }
                            .frame(height: 2)
                            .accessibilityLabel("扫描进度")
                            .accessibilityValue(
                                partial.map { "\($0.completedDirectories)/\($0.totalDirectories)" } ?? String(localized: "准备中"))
                        }
                    }
                    Spacer(minLength: 6)
                    trailingDetail
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(isSelected ? AppColor.control : (isHovered ? AppColor.control.opacity(0.55) : Color.clear))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
        .contextMenu {
            if store.isLibraryIgnored(library) {
                Button("取消忽略") { store.resumeLibrary(library) }
                if let until = library.ignoredUntil, until > Date() {
                    Text(String(format: String(localized: "已忽略至 %@"), String(until.formatted(date: .abbreviated, time: .shortened))))
                        .font(AppFont.caption())
                }
            } else {
                Button("7 天内不再提醒") { store.snoozeLibrary(library) }
                Button("忽略所在目录的全部资源库") { store.ignoreDirectory(library.url.deletingLastPathComponent()) }
            }
        }
    }

    @ViewBuilder
    private var leadingMark: some View {
        if store.libraryFilter == .waiting {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    store.toggleBatchSelection(library)
                }
            } label: {
                Image(systemName: isBatchSelected ? "checkmark.circle.fill" : "circle")
                    .font(AppFont.heading(.medium))
                    .foregroundStyle(isBatchSelected ? AppColor.accent : AppColor.tertiaryText)
            }
            .buttonStyle(.plain)
            .disabled(store.isBatchSelectionLocked || !store.canCleanRecord(library))
            .help(isBatchSelected ? String(localized: "取消勾选") : String(localized: "加入批量清理"))
            .accessibilityLabel(isBatchSelected ? String(localized: "取消勾选") : String(localized: "加入批量清理"))
            .accessibilityAddTraits(isBatchSelected ? .isSelected : [])
        } else {
            Image(
                systemName: store.libraryFilter == .scanning
                    ? "hourglass" : (store.libraryFilter == .ignored ? "bell.slash" : "minus.circle")
            )
            .font(AppFont.heading(.medium))
            .foregroundStyle(AppColor.tertiaryText)
        }
    }

    @ViewBuilder
    private var trailingDetail: some View {
        if library.isScanning || library.isQueued {
            ProgressView()
                .controlSize(.mini)
                .tint(AppColor.accent)
        } else {
            let isEstimate = library.scanResult == nil && library.lastKnownCleanableSize != nil
            Text((isEstimate ? "≈ " : "") + FormatHelpers.bytes(library.cleanableDisplaySize))
                .font(AppFont.small(.medium))
                .foregroundStyle(isEstimate ? AppColor.tertiaryText : AppColor.secondaryText)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)
                .help(isEstimate ? String(localized: "上次扫描估算，待重扫") : "")
        }
    }

    private var subtitle: String {
        var status: String
        if library.isScanning {
            status = library.usedCachedScan ? String(localized: "缓存") : String(localized: "扫描中")
        } else if library.isQueued {
            status = String(localized: "等待扫描")
        } else if store.isLibraryIgnored(library) {
            status = String(localized: "已忽略")
            if let until = library.ignoredUntil, until > Date() {
                let days = max(1, Int(ceil(until.timeIntervalSinceNow / 86_400)))
                status += String(format: String(localized: " · %@ 天后恢复"), String(days))
            }
        } else if library.accessReport?.mounted == false {
            status = String(localized: "磁盘已断开")
        } else if library.scanError != nil {
            status = String(localized: "扫描失败")
        } else if library.cleanupError != nil {
            status = String(localized: "清理受阻")
        } else if library.usedCachedScan && store.libraryFilter != .skipped {
            status = String(localized: "增量复用")
        } else if store.libraryFilter == .skipped {
            // 在"已跳过"分组里，被跳过的原因是体积低于门槛——"已就绪"在这里是误导
            status = String(localized: "低于门槛")
        } else {
            status = String(localized: "已就绪")
        }
        if let tag = library.discoverySource?.title {
            status += " · \(tag)"
        }
        return status
    }
}
