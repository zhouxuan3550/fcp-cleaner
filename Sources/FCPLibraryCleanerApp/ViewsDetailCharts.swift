// [INPUT]: LibraryScanResult、LibraryRecord、Store 清理条件与设计令牌。
// [OUTPUT]: 详情面板的对应区块视图。
// [POS]: 自 ViewsLibraryDetail.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Charts
import FCPLibraryCleanerCore
import SwiftUI

struct SizeTrendCard: View {
    let samples: [LibrarySizeTrend.Sample]
    init(libraryURL: URL) {
        self.samples = LibrarySizeTrend.samples(for: libraryURL)
    }

    var body: some View {
        if samples.count >= 2 {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "chart.line.uptrend.xyaxis")
                        .font(AppFont.small(.semibold))
                        .foregroundStyle(AppColor.secondaryText)
                    Text("体积趋势")
                        .font(AppFont.body(.semibold, design: .rounded))
                    Spacer(minLength: 0)
                    // 周增长与趋势曲线同源（同一份采样），收进卡片头部替代独立的漂浮标签
                    if let growth = LibrarySizeTrend.weeklyGrowth(samples: samples), growth > 0 {
                        Label(
                            String(format: String(localized: "本周 +%@"), String(FormatHelpers.bytes(growth))),
                            systemImage: "arrow.up.forward"
                        )
                        .font(AppFont.small(.semibold))
                        .foregroundStyle(AppColor.warning)
                        .help("与约一周前的扫描采样相比，资源库总体积的增长量")
                    }
                    Text(String(format: String(localized: "近 %@ 次采样"), String(samples.count)))
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                }
                Chart(samples, id: \.day) { sample in
                    AreaMark(
                        x: .value(String(localized: "日期"), sample.day),
                        y: .value(String(localized: "总体积"), sample.totalAllocatedSize)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [AppColor.accent.opacity(0.18), AppColor.accent.opacity(0.02)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .interpolationMethod(.catmullRom)
                    LineMark(
                        x: .value(String(localized: "日期"), sample.day),
                        y: .value(String(localized: "总体积"), sample.totalAllocatedSize)
                    )
                    .foregroundStyle(AppColor.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                    .symbol(.circle)
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine().foregroundStyle(AppColor.border.opacity(0.4))
                        AxisValueLabel {
                            if let date = value.as(Date.self) {
                                Text(date, format: .dateTime.month().day())
                                    .font(AppFont.caption(.medium))
                                    .foregroundStyle(AppColor.tertiaryText)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine().foregroundStyle(AppColor.border.opacity(0.4))
                        AxisValueLabel {
                            if let bytes = value.as(Int64.self) {
                                Text(FormatHelpers.bytes(bytes))
                                    .font(AppFont.caption(.medium))
                                    .foregroundStyle(AppColor.tertiaryText)
                            }
                        }
                    }
                }
                .frame(height: 110)
            }
            .padding(16)
            .background(AppColor.panel)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                String(
                    format: String(localized: "体积趋势：共 %@ 次扫描采样，最新 %@"), String(samples.count),
                    String(FormatHelpers.bytes(samples.last?.totalAllocatedSize ?? 0))))
        }
    }
}

struct StorageBreakdownBar: View {
    let result: LibraryScanResult
    private struct Legend: Identifiable {
        let id: String
        let color: Color
        let bytes: Int64
    }

    let renderSize: Int64
    let proxySize: Int64
    let optimizedSize: Int64
    let protectedAnalysisSize: Int64
    let otherOrMediaSize: Int64
    private var legends: [Legend] {
        var values: [Legend] = []
        if renderSize > 0 { values.append(Legend(id: String(localized: "渲染"), color: AppColor.accent, bytes: renderSize)) }
        if proxySize > 0 { values.append(Legend(id: String(localized: "代理"), color: AppColor.chartProxyMedia, bytes: proxySize)) }
        if optimizedSize > 0 {
            values.append(Legend(id: String(localized: "优化"), color: AppColor.chartOptimizedMedia, bytes: optimizedSize))
        }
        if protectedAnalysisSize > 0 {
            values.append(Legend(id: String(localized: "分析(受保护)"), color: AppColor.tertiaryText.opacity(0.8), bytes: protectedAnalysisSize))
        }
        values.append(Legend(id: String(localized: "原始媒体/工程"), color: AppColor.tertiaryText, bytes: otherOrMediaSize))
        return values
    }

    init(result: LibraryScanResult) {
        self.result = result
        var render: Int64 = 0
        var proxy: Int64 = 0
        var opt: Int64 = 0
        var lowValue: Int64 = 0
        for item in result.cacheItems {
            switch item.category {
            case .renderFiles: render += item.allocatedSize
            case .proxyMedia: proxy += item.allocatedSize
            case .optimizedMedia: opt += item.allocatedSize
            case .waveform, .thumbnails: lowValue += item.allocatedSize
            default: break
            }
        }
        // 低价值拆分开启时，波形/缩略图归入渲染段显示（图例另列说明）。
        self.renderSize = render + lowValue
        self.proxySize = proxy
        self.optimizedSize = opt
        let protected = result.observedCacheItems.reduce(0) { $0 + $1.allocatedSize }
        self.protectedAnalysisSize = protected
        let cleanable = result.confirmedCleanableSize
        self.otherOrMediaSize = max(0, result.totalAllocatedSize - cleanable - protected)
    }

    var body: some View {
        let total = max(1, result.totalAllocatedSize)
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                let w = proxy.size.width
                HStack(spacing: 2) {
                    if renderSize > 0 {
                        segment(color: AppColor.accent, width: max(4, w * CGFloat(renderSize) / CGFloat(total)))
                            .help(String(format: String(localized: "渲染文件: %@"), String(FormatHelpers.bytes(renderSize))))
                    }
                    if proxySize > 0 {
                        segment(color: AppColor.chartProxyMedia, width: max(4, w * CGFloat(proxySize) / CGFloat(total)))
                            .help(String(format: String(localized: "代理媒体: %@"), String(FormatHelpers.bytes(proxySize))))
                    }
                    if optimizedSize > 0 {
                        segment(color: AppColor.chartOptimizedMedia, width: max(4, w * CGFloat(optimizedSize) / CGFloat(total)))
                            .help(String(format: String(localized: "优化媒体: %@"), String(FormatHelpers.bytes(optimizedSize))))
                    }
                    if protectedAnalysisSize > 0 {
                        segment(
                            color: AppColor.tertiaryText.opacity(0.8), width: max(4, w * CGFloat(protectedAnalysisSize) / CGFloat(total))
                        )
                        .help(String(format: String(localized: "分析文件(受保护): %@"), String(FormatHelpers.bytes(protectedAnalysisSize))))
                    }
                    if otherOrMediaSize > 0 {
                        segment(color: AppColor.control, width: max(4, w * CGFloat(otherOrMediaSize) / CGFloat(total)))
                            .help(String(format: String(localized: "原始媒体与工程数据: %@"), String(FormatHelpers.bytes(otherOrMediaSize))))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .frame(height: 7)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    ForEach(legends) { legend in legendItem(legend) }
                    Spacer(minLength: 0)
                }
                .fixedSize(horizontal: true, vertical: false)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    ForEach(legends) { legend in legendItem(legend) }
                }
            }
            .font(AppFont.small(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            String(
                format: String(localized: "资源库占用细分：总计 %@。其中渲染文件 %@，代理媒体 %@，优化媒体 %@，受保护分析文件 %@，原始工程素材 %@"),
                String(FormatHelpers.bytes(result.totalAllocatedSize)), String(FormatHelpers.bytes(renderSize)),
                String(FormatHelpers.bytes(proxySize)), String(FormatHelpers.bytes(optimizedSize)),
                String(FormatHelpers.bytes(protectedAnalysisSize)), String(FormatHelpers.bytes(otherOrMediaSize))))
    }

    private func segment(color: Color, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(color)
            .frame(width: width, height: 7)
    }

    private func legendItem(_ legend: Legend) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(legend.color)
                .frame(width: 6, height: 6)
            Text(legend.id)
                .foregroundStyle(AppColor.secondaryText)
            Text(FormatHelpers.bytes(legend.bytes))
                .monospacedDigit()
                .foregroundStyle(AppColor.primaryText)
        }
        .help(String(format: String(localized: "精确大小：%@ 字节"), String(legend.bytes.formatted())))
    }
}

struct EventBreakdownCard: View {
    let library: LibraryRecord
    let result: LibraryScanResult
    let store: LibraryStore
    private struct Slice: Identifiable {
        let id: String
        let title: String
        let size: Int64
        let eventName: String?
    }

    @State private var expandedEvents = false
    private var slices: [Slice] {
        var totals: [String?: Int64] = [:]
        for item in result.cacheItems {
            let event = FCPStructureRules.candidateLocation(for: item.url, ruleID: item.ruleID)?.eventName
            totals[event, default: 0] += item.allocatedSize
        }

        let sorted = totals.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return ($0.key ?? "") < ($1.key ?? "")
        }

        func slice(_ event: String?, size: Int64) -> Slice {
            Slice(id: event.map { "event:\($0)" } ?? "shared", title: event ?? String(localized: "库级共享"), size: size, eventName: event)
        }
        guard sorted.count > 8 && !expandedEvents else { return sorted.map { slice($0.key, size: $0.value) } }

        let head = sorted.prefix(7).map { slice($0.key, size: $0.value) }

        let rest = sorted.dropFirst(7)

        let tail = rest.reduce(Int64(0)) { $0 + $1.value }
        return head + [
            Slice(id: "other", title: String(format: String(localized: "其他 %@ 个 Event"), String(rest.count)), size: tail, eventName: nil)
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("按 Event 拆分")
                .font(AppFont.title(.semibold, design: .rounded))
            if slices.isEmpty {
                Text("本次扫描没有候选目录")
                    .font(AppFont.callout(.medium))
                    .foregroundStyle(AppColor.tertiaryText)
            } else {
                // 自定义行布局（与仪表盘卷压力条同构）：Charts 的分类轴标签
                // 会压进绘图区与条形重叠，行式布局从结构上消除该问题。
                let maxSlice = slices.first?.size ?? 0
                ForEach(slices) { slice in
                    if let eventName = slice.eventName {
                        HStack(spacing: 8) {
                            Button {
                                store.requestClean(library, selectedEventName: eventName)
                            } label: {
                                sliceRow(slice, maximum: maxSlice, modified: result.eventModifiedDates?[eventName])
                            }
                            .buttonStyle(.plain)
                            .disabled(store.isBatchSelectionLocked || !store.canCleanRecord(library)
                                || !result.cacheItems.contains { $0.eventName == eventName && library.isPermitted($0) })
                            .help("选择此 Event 清理")
                            ProtectionButton(store: store, record: library, event: eventName)
                        }
                    } else if slice.id == "other" {
                        Button { expandedEvents = true } label: {
                            Label(slice.title + " · " + FormatHelpers.bytes(slice.size), systemImage: "chevron.down")
                        }.buttonStyle(.borderless).help("展开全部 Event")
                    } else {
                        sliceRow(slice, maximum: maxSlice)
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func sliceRow(_ slice: Slice, maximum: Int64, modified: Date? = nil) -> some View {
        HStack(spacing: 8) {
            Text(slice.title)
                .font(AppFont.callout(.medium))
                .foregroundStyle(AppColor.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 80, idealWidth: 132, maxWidth: 180, alignment: .leading)
                .help(slice.title)
            if let modified, Date().timeIntervalSince(modified) < 86_400 {
                Text("近期更新")
                    .font(AppFont.caption(.semibold))
                    .foregroundStyle(AppColor.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(AppColor.warning.opacity(0.14))
                    .clipShape(Capsule())
                    .help("该 Event 目录 24 小时内有修改，渲染缓存可能正在生成——建议保留")
            }
            GeometryReader { proxy in
                let fraction = maximum > 0 ? Double(slice.size) / Double(maximum) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(AppColor.control)
                    Capsule()
                        .fill(AppColor.accent.gradient)
                        .frame(width: max(4, proxy.size.width * fraction))
                }
            }
            .frame(height: 10)
            Text(FormatHelpers.bytes(slice.size))
                .font(AppFont.caption(.medium, design: .monospaced))
                .foregroundStyle(AppColor.secondaryText)
                .fixedSize(horizontal: true, vertical: false)
                .monospacedDigit()
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(format: String(localized: "%@：可清理 %@"), String(slice.title), String(FormatHelpers.bytes(slice.size))))
    }
}
