// [INPUT]: ExternalOriginalMediaSummary 与当前资源库名称。
// [OUTPUT]: 详情页「明细」Tab 可折叠的只读归档外链体检卡（按位置分组、断链摘要、Finder 定位与限量报告导出）。
// [POS]: App 只读归档辅助视图；绝不参与任何删除或修改操作。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI
import UniformTypeIdentifiers

struct ArchiveReadinessCard: View {
    let libraryName: String
    let summary: ExternalOriginalMediaSummary
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(AppFont.caption(.semibold))
                            .foregroundStyle(AppColor.tertiaryText)
                        ExternalOriginalMediaHint(summary: summary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    Menu {
                        Button(String(localized: "导出 Markdown 报告")) {
                            exportReport(format: .markdown)
                        }
                        Button(String(localized: "导出 CSV 清单")) {
                            exportReport(format: .csv)
                        }
                    } label: {
                        Label(String(localized: "导出摘要"), systemImage: "square.and.arrow.up")
                            .font(AppFont.caption(.medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            if isExpanded {
                if !summary.locationGroups.isEmpty {
                    Divider().overlay(AppColor.border)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("外链位置分布")
                            .font(AppFont.caption(.semibold))
                            .foregroundStyle(AppColor.secondaryText)
                        ForEach(summary.locationGroups.prefix(8)) { group in
                            HStack(spacing: 8) {
                                Image(systemName: group.rootPath.hasPrefix("/Volumes/") ? "externaldrive" : "folder")
                                    .font(AppFont.caption())
                                    .foregroundStyle(AppColor.secondaryText)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(group.displayName)
                                        .font(AppFont.small(.medium))
                                        .lineLimit(1)
                                    Text(group.rootPath)
                                        .font(AppFont.caption(design: .monospaced))
                                        .foregroundStyle(AppColor.tertiaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 4)
                                Text(
                                    group.brokenCount > 0
                                        ? String(
                                            format: String(localized: "%@ 个（%@ 断链）"),
                                            String(group.count), String(group.brokenCount)
                                        )
                                        : String(format: String(localized: "%@ 个"), String(group.count))
                                )
                                .font(AppFont.caption(.medium, design: .monospaced))
                                .foregroundStyle(group.brokenCount > 0 ? AppColor.danger : AppColor.secondaryText)
                                Button {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: group.rootPath)
                                } label: {
                                    Image(systemName: "arrow.up.forward.square")
                                        .font(AppFont.caption())
                                }
                                .buttonStyle(.borderless)
                                .help(String(localized: "在 Finder 中定位"))
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }

                if !summary.brokenLinks.isEmpty {
                    Divider().overlay(AppColor.border)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("断链（离线）原片")
                            .font(AppFont.caption(.semibold))
                            .foregroundStyle(AppColor.danger)
                        ForEach(summary.brokenLinks.prefix(10)) { link in
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(link.eventName) / \(link.fileName)")
                                    .font(AppFont.caption(.medium))
                                    .lineLimit(1)
                                Text(link.targetPath)
                                    .font(AppFont.caption(design: .monospaced))
                                    .foregroundStyle(AppColor.tertiaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                        }
                        if summary.brokenSymlinkCount > 10 {
                            Text(
                                String(
                                    format: String(localized: "另有 %@ 条断链，请点「核对原片」查看"),
                                    String(summary.brokenSymlinkCount - 10)
                                )
                            )
                            .font(AppFont.caption())
                            .foregroundStyle(AppColor.tertiaryText)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private enum ExportFormat {
        case markdown
        case csv
    }

    private func exportReport(format: ExportFormat) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let safeName = libraryName.replacingOccurrences(of: "/", with: "_")
        switch format {
        case .markdown:
            panel.nameFieldStringValue = "\(safeName)-归档外链体检.md"
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .csv:
            panel.nameFieldStringValue = "\(safeName)-归档外链清单.csv"
            panel.allowedContentTypes = [.commaSeparatedText]
        }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let content =
            format == .markdown
            ? summary.markdownReport(libraryName: libraryName)
            : summary.csvReport()
        try? Data(content.utf8).write(to: destination, options: .atomic)
    }
}

/// 详情页「明细」Tab 只读受保护分析构成条（FCP 10/11 Optical Flow / Magnetic Mask 等）。
struct ProtectedAnalysisSummaryRow: View {
    let observedItems: [ObservedCacheItem]
    @State private var features: [ObservedAnalysisFeature] = []

    private var totalBytes: Int64 {
        observedItems.reduce(0) { $0 + $1.allocatedSize }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(AppFont.small(.semibold))
                    .foregroundStyle(AppColor.secondaryText)
                Text(String(format: String(localized: "受保护分析文件 %@"), String(FormatHelpers.bytes(totalBytes))))
                    .font(AppFont.small(.semibold))
                    .foregroundStyle(AppColor.secondaryText)
                Spacer(minLength: 0)
                Text("仅统计·不清理")
                    .font(AppFont.caption(.medium))
                    .foregroundStyle(AppColor.tertiaryText)
            }
            if !features.isEmpty {
                let summary = features.prefix(5).map { "\($0.name) \(FormatHelpers.bytes($0.allocatedSize))" }.joined(separator: " · ")
                Text(summary)
                    .font(AppFont.caption(design: .monospaced))
                    .foregroundStyle(AppColor.tertiaryText)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: observedItems.map(\.url)) {
            let items = observedItems
            features = await Task.detached(priority: .utility) {
                ObservedAnalysisBreakdown.inspect(observedItems: items)
            }.value
        }
    }
}
