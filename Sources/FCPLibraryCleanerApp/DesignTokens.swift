import SwiftUI
import Synchronization

/// 语义字体令牌：全部界面文字经这些档位取字体，跟随系统
/// 「辅助功能 → 显示 → 文字大小」设置缩放（Dynamic Type）。
/// 默认档位与原硬编码字号逐档对齐（实测 macOS preferredFont）：
/// caption2=10, subheadline=11, callout=12, body=13, title3=15, title2=17。
enum AppFont {
    /// 徽标、计数、极小注记（原 9/10pt）。
    static func caption(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.caption2, design: design).weight(weight)
    }

    /// 侧栏路径、次级标签（原 11pt）。
    static func small(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.subheadline, design: design).weight(weight)
    }

    /// 表格内容、按钮辅助文字（原 12pt）。
    static func callout(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.callout, design: design).weight(weight)
    }

    /// 正文、主要按钮（原 13pt）。
    static func body(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.body, design: design).weight(weight)
    }

    /// 区块标题（原 14/15pt）。
    static func heading(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.title3, design: design).weight(weight)
    }

    /// 卡片标题、资源库名（原 16/17/18pt）。
    static func title(_ weight: Font.Weight = .regular, design: Font.Design = .default) -> Font {
        .system(.title2, design: design).weight(weight)
    }
}

private func dynamicColor(light: String, dark: String) -> Color {
    Color(
        nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            let value = UInt64(hex, radix: 16) ?? 0
            return NSColor(
                srgbRed: Double((value >> 16) & 0xFF) / 255,
                green: Double((value >> 8) & 0xFF) / 255,
                blue: Double(value & 0xFF) / 255,
                alpha: 1
            )
        })
}

enum AppColor {
    static let brand = Color(hex: "634CD9")

    static let workspace = dynamicColor(light: "FFFFFF", dark: "202020")

    static let panel = dynamicColor(light: "F0F0F2", dark: "2A2A2A")

    static let control = dynamicColor(light: "E8E8EA", dark: "303030")

    static let primaryText = dynamicColor(light: "1C1C1E", dark: "E7E7E7")

    static let secondaryText = dynamicColor(light: "555558", dark: "A8A8AC")

    static let tertiaryText = dynamicColor(light: "5C5C63", dark: "A1A1AA")

    static let border = dynamicColor(light: "D1D1D6", dark: "3C3C3C")

    static let dashedBorder = dynamicColor(light: "8E8E93", dark: "747474")

    static let accent = dynamicColor(light: "634CD9", dark: "634CD9")

    /// 设置页的小图标、文字和选中标记，深色面板上使用高亮版本。
    static let settingsHighlight = dynamicColor(light: "5941C8", dark: "B2A1FF")

    static let settingsDestructive = dynamicColor(light: "AC2121", dark: "FF938B")

    /// accent/brand 实心填充之上的文字与图标色。
    static let onAccent = Color.white

    /// 浮层投影基色（使用时按需 .opacity）。
    static let shadow = Color.black
    static let success = dynamicColor(light: "248A3D", dark: "35B85A")

    /// 状态警示（未到 danger 的程度）：周增长徽标、空间预警等。
    static let warning = dynamicColor(light: "B25000", dark: "FF9F0A")

    static let danger = dynamicColor(light: "D70015", dark: "D45C57")

    /// 占用细分图例的分类色板（条形图与图例共用）：渲染=accent，代理/优化如下。
    static let chartProxyMedia = Color.teal
    static let chartOptimizedMedia = Color.orange
}

struct CompatibleGlassEffect<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?
    let fallbackColor: Color
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if interactive {
                if let tint {
                    content.glassEffect(.regular.interactive().tint(tint), in: shape)
                } else {
                    content.glassEffect(.regular.interactive(), in: shape)
                }
            } else if let tint {
                content.glassEffect(.regular.tint(tint), in: shape)
            } else {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            content
                .background(fallbackColor, in: shape)
                .overlay(shape.stroke(AppColor.border.opacity(0.55), lineWidth: 1))
        }
    }
}

extension View {
    func compatibleGlassEffect<S: Shape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil,
        fallbackColor: Color = AppColor.workspace
    ) -> some View {
        modifier(
            CompatibleGlassEffect(
                shape: shape,
                interactive: interactive,
                tint: tint,
                fallbackColor: fallbackColor
            ))
    }
}

extension Color {
    init(hex: String) {
        let value = UInt64(hex, radix: 16) ?? 0
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}

enum LayoutMetrics {
    /// 340 = 四个筛选 chip（紧凑样式、三位数计数）的最小宽 + 余量。
    /// 侧栏内容最小宽一旦超过此值，整列会溢出框架压到详情面板上（P4-2 教训）。
    static let sidebarWidth: CGFloat = 340
    static let cleanupActionCardWidth: CGFloat = 270
    static let singleConfirmSheetWidth: CGFloat = 400
    static let batchConfirmSheetWidth: CGFloat = 440
    static let noticeWidth: CGFloat = 390
    static let menuBarPanelWidth: CGFloat = 280
    static let headerHeight: CGFloat = 42
    static let controlHeight: CGFloat = 30
    static let sheetButtonHeight: CGFloat = 38
    static let primaryButtonHeight: CGFloat = 44
    static let windowMinWidth: CGFloat = 940
    static let windowMinHeight: CGFloat = 660
    static let windowDefaultWidth: CGFloat = 1_080
    static let windowDefaultHeight: CGFloat = 760
    static let contentHorizontalPadding: CGFloat = 18
    static let contentBottomPadding: CGFloat = 16
    static let headerHorizontalPadding: CGFloat = 18
    static let headerTopPadding: CGFloat = 16
    static let headerBottomPadding: CGFloat = 14

    /// 批量操作条悬浮详情右下角；详情 ScrollView 以其 bottom inset 让位，
    /// 保证滚动到底时最后一行不被胶囊遮挡。
    static let batchBarTrailingInset: CGFloat = 22
    static let batchBarBottomInset: CGFloat = 20
}

enum FormatHelpers {
    private struct ByteCacheState: @unchecked Sendable {
        let formatter: ByteCountFormatter
        var cache: [Int64: String] = [:]

        init() {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            self.formatter = formatter
        }
    }

    /// ByteCountFormatter 的类方法每次调用都会新建 formatter 实例，而侧栏行、
    /// 徽标、菜单栏面板每次渲染都会取字节串——共享实例 + 字节串缓存，
    /// 让重复渲染从「每次微秒级格式化」变成字典命中。
    private static let byteCache = Mutex(ByteCacheState())

    /// 系统 locale 变化（区域格式切换）时清空字节串缓存；
    /// App 语言切换需重启进程，缓存随进程天然失效。
    private nonisolated(unsafe) static let localeObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
    ) { _ in
        byteCache.withLock { $0.cache.removeAll() }
    }

    static func bytes(_ bytes: Int64) -> String {
        _ = localeObserver
        // ByteCountFormatter 无 locale 入口且跟随系统语言：系统英文 + App 中文时
        // 0 会输出英文 "Zero KB"。0 值走本地化文案，与界面语言保持一致。
        if bytes == 0 { return String(localized: "0 字节") }
        return byteCache.withLock { state in
            if let cached = state.cache[bytes] {
                return cached
            }

            let string = state.formatter.string(fromByteCount: bytes)
            // 缓存有界：扫描期间字节数单调递增会产生大量一次性值，超限直接重置。
            if state.cache.count >= 512 {
                state.cache.removeAll(keepingCapacity: true)
            }
            state.cache[bytes] = string
            return string
        }
    }

    static func estimatedTime(_ seconds: Double) -> String {
        if seconds < 60 { return String(localized: "1 分钟以内") }

        let minutes = Int(seconds / 60)
        if minutes < 60 { return String(format: String(localized: "约 %@ 分钟"), String(minutes)) }

        let hours = minutes / 60
        let remaining = minutes % 60
        return String(format: String(localized: "约 %@ 小时 %@ 分钟"), String(hours), String(remaining))
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 1 { return String(localized: "不到 1 秒") }
        if seconds < 60 { return String(format: String(localized: "%@ 秒"), String(Int(seconds))) }

        let totalSeconds = Int(seconds)

        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        if mins < 60 {
            return secs == 0
                ? String(format: String(localized: "%@ 分钟"), String(mins))
                : String(format: String(localized: "%@ 分 %@ 秒"), String(mins), String(secs))
        }

        let hours = mins / 60
        let remainingMins = mins % 60
        return remainingMins == 0
            ? String(format: String(localized: "%@ 小时"), String(hours))
            : String(format: String(localized: "%@ 小时 %@ 分"), String(hours), String(remainingMins))
    }
}
