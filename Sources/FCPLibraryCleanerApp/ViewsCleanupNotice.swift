// [INPUT]: CleanupPlan/CleanupSummary 与确认弹窗状态。
// [OUTPUT]: 对应弹窗与预检流程视图。
// [POS]: 自 ViewsConfirmationSheets.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import SwiftUI

/// 取消可以没有错误，不能仅凭错误数把它显示成成功。
struct CleanupOutcomeIcon: View {
    let cancelled: Bool
    let hasErrors: Bool

    var body: some View {
        Image(systemName: cancelled ? "pause.circle.fill" : (hasErrors ? "exclamationmark.circle.fill" : "checkmark.circle.fill"))
            .foregroundStyle(cancelled ? AppColor.warning : (hasErrors ? AppColor.danger : AppColor.success))
            .accessibilityLabel(cancelled ? String(localized: "清理已取消") : (hasErrors ? String(localized: "未完成") : String(localized: "已完成")))
    }
}

struct CleanupNoticeView: View {
    let notice: CleanupNotice
    let dismiss: () -> Void

    /// WP-1：单库清理成功且产生隔离舱批次时的「原位还原」快捷入口。
    var restore: ((UUID) -> Void)? = nil
    var restoreBusy = false

    /// 悬停时暂停自动消失计时，保住「原位还原」的黄金撤销窗口。
    var onHover: ((Bool) -> Void)? = nil
    @ScaledMetric(relativeTo: .title2) private var noticeIconSize: CGFloat = 22
    var body: some View {
        HStack(spacing: 13) {
            CleanupOutcomeIcon(cancelled: notice.wasCancelled, hasErrors: notice.errorCount > 0)
                .font(.system(size: noticeIconSize, weight: .semibold))
            VStack(alignment: .leading, spacing: 4) {
                Text(notice.title)
                    .font(AppFont.body(.semibold))
                    .lineLimit(1)
                if !summary.isEmpty {
                    Text(summary)
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                        .lineLimit(1)
                }
                if let errorMessage = notice.errorMessage {
                    Text(errorMessage)
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.danger)
                        .lineLimit(2)
                } else if !categorySummary.isEmpty, notice.errorCount > 0 || notice.freedSize == 0 {
                    // 类目明细只在异常/空结果时补充说明；成功通知保持两行紧凑。
                    Text(categorySummary)
                        .font(AppFont.small(.medium))
                        .foregroundStyle(AppColor.tertiaryText)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let entryID = notice.undoHistoryEntryID, let restore {
                Button(String(localized: "原位还原")) {
                    restore(entryID)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(restoreBusy)
                .help(String(localized: "把本次清理的文件从隔离舱按原路径移回"))
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(AppFont.caption(.bold))
                    .frame(width: 24, height: 24)
                    .background(AppColor.control)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.secondaryText)
            .accessibilityLabel("关闭通知")
        }
        .padding(14)
        .frame(width: LayoutMetrics.noticeWidth, alignment: .leading)
        // 浮层通知压在主面板之上：不得使用 .glassEffect，否则在 macOS 26
        // GlassEffectContainer 内会与底层面板玻璃融并且近乎全透，导致底层按钮透字。
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.ultraThickMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(AppColor.panel.opacity(0.94))
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(
                    notice.errorCount > 0
                        ? AppColor.danger.opacity(0.45)
                        : AppColor.border.opacity(0.85),
                    lineWidth: 1
                )
        )
        .shadow(color: AppColor.shadow.opacity(0.45), radius: 22, y: 10)
        .onHover { hovering in
            onHover?(hovering)
        }
    }

    private var summary: String {
        if let customSummary = notice.customSummary { return customSummary }
        // 预检拦截或未实际移入废纸篓的失败通知：不显示「移入废纸篓 0 KB · 0 项」噪音行。
        if notice.errorCount > 0 && notice.cleanedItemCount == 0 && notice.freedSize == 0 {
            return ""
        }

        var parts = [
            String(format: String(localized: "移入废纸篓 %@"), String(FormatHelpers.bytes(notice.freedSize))),
            String(format: String(localized: "%@ 项"), String(notice.cleanedItemCount)),
        ]
        if notice.libraryCount > 1 { parts.append(String(format: String(localized: "%@ 个资源库"), String(notice.libraryCount))) }
        if notice.errorCount > 0 { parts.append(String(format: String(localized: "%@ 项失败"), String(notice.errorCount))) }
        return parts.joined(separator: " · ")
    }

    private var categorySummary: String {
        CacheCategory.displayCases(in: Array(notice.categories))
            .filter { notice.categories.contains($0) }
            .map(\.chineseName)
            .joined(separator: " · ")
    }
}
