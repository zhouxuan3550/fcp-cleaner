// [INPUT]: CleanupPlan/CleanupSummary 与确认弹窗状态。
// [OUTPUT]: 对应弹窗与预检流程视图。
// [POS]: 自 ViewsConfirmationSheets.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import SwiftUI
import FCPLibraryCleanerCore

struct CleanupPreviewEntry: Identifiable {

    let entry: CleanupPlanEntry

    let locationLabel: String

    let pathDetail: String

    var id: URL { entry.item.url }

}

enum CleanupPreview {

    static func groups(from plan: CleanupPlan) -> [(category: CacheCategory, total: Int64, entries: [CleanupPreviewEntry])] {

        CacheCategory.cleanableCases.compactMap { category in

            let entries = plan.entries.filter { $0.item.category == category }

            guard !entries.isEmpty else { return nil }

            let preview = entries.map { entry -> CleanupPreviewEntry in

                let location = FCPStructureRules.candidateLocation(for: entry.item.url, ruleID: entry.item.ruleID)

                let label = location?.eventName ?? String(localized: "共享")

                let detail = location?.categoryPath ?? entry.item.url.lastPathComponent

                return CleanupPreviewEntry(entry: entry, locationLabel: label, pathDetail: detail)

            }

            return (category, entries.reduce(0) { $0 + $1.item.allocatedSize }, preview)

        }

    }

}

struct SecurityPreflightFlowView: View {

    var body: some View {

        HStack(spacing: 5) {

                Image(systemName: "checkmark.shield.fill")

                    .font(AppFont.small(.semibold))

                    .foregroundStyle(AppColor.success)

                Text("安全预检与保护机制")

                    .font(AppFont.small(.semibold))

                    .foregroundStyle(AppColor.primaryText)

                Spacer()

                Text("预检通过")

                    .font(AppFont.caption(.medium))

                    .foregroundStyle(AppColor.success)

        }

        .padding(10)

        .background(AppColor.control.opacity(0.5))

        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

        .accessibilityElement(children: .ignore)

        .accessibilityLabel("安全预检通过：已检查 Final Cut Pro 占用及磁盘状态，清理前会逐项复核文件指纹，并移入废纸篓。")

        .help("安全预检通过：已检查 Final Cut Pro 占用及磁盘状态，清理前会逐项复核文件指纹，并移入废纸篓。")

    }

}
