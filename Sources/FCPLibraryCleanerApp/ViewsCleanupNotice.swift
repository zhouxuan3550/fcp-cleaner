// [INPUT]: CleanupPlan/CleanupSummary 与确认弹窗状态。
// [OUTPUT]: 对应弹窗与预检流程视图。
// [POS]: 自 ViewsConfirmationSheets.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import SwiftUI
import FCPLibraryCleanerCore

struct CleanupNoticeView: View {

    let notice: CleanupNotice

    let dismiss: () -> Void

    /// WP-1：单库清理成功且产生隔离舱批次时的「原位还原」快捷入口。
    var restore: ((UUID) -> Void)? = nil

    var restoreBusy = false

    @ScaledMetric(relativeTo: .title2) private var noticeIconSize: CGFloat = 22

    var body: some View {

        HStack(spacing: 13) {

            Image(systemName: notice.errorCount == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")

                .font(.system(size: noticeIconSize, weight: .semibold))

                .foregroundStyle(notice.errorCount == 0 ? AppColor.success : AppColor.danger)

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

        .compatibleGlassEffect(

            in: RoundedRectangle(cornerRadius: 14, style: .continuous),

            fallbackColor: AppColor.panel

        )

        .shadow(color: .black.opacity(0.28), radius: 18, y: 8)

    }

    private var summary: String {

        if let customSummary = notice.customSummary { return customSummary }

        var parts = [String(format: String(localized: "移入废纸篓 %@"), String(FormatHelpers.bytes(notice.freedSize))), String(format: String(localized: "%@ 项"), String(notice.cleanedItemCount))]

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
