// [INPUT]: LibraryScanResult、LibraryRecord 与设计令牌。
// [OUTPUT]: 详情面板的对应区块视图。
// [POS]: 自 ViewsLibraryDetail.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Charts
import FCPLibraryCleanerCore
import SwiftUI

struct LibraryHistoryPanel: View {
    @Environment(\.openWindow) private var openWindow
    let library: LibraryRecord
    let store: LibraryStore

    private var entries: [CleanupHistoryEntry] {
        let libraryPath = library.url.standardizedFileURL.resolvingSymlinksInPath().path
        return store.cleanupHistory.entries.filter {
            $0.libraryURL.standardizedFileURL.resolvingSymlinksInPath().path == libraryPath
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("清理记录")
                    .font(AppFont.title(.semibold, design: .rounded))
                Spacer()
                Button("打开完整记录") { openWindow(id: AuxiliaryWindowID.history) }
                    .buttonStyle(.borderless)
            }

            if entries.isEmpty {
                Text("暂无记录")
                    .foregroundStyle(AppColor.secondaryText)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(entries) { entry in
                        HStack(spacing: 10) {
                            CleanupOutcomeIcon(cancelled: entry.wasCancelled == true, hasErrors: !entry.errorMessages.isEmpty)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(AppFont.callout(.semibold))
                                Text(String(format: String(localized: "移入废纸篓 %@"), String(FormatHelpers.bytes(entry.freedSize))))
                                    .font(AppFont.small(.medium))
                                    .foregroundStyle(AppColor.secondaryText)
                                if let delta = entry.availableSpaceChange {
                                    Text(String(format: String(localized: "卷可用空间变化 %@"),
                                        (delta < 0 ? "−" : "+") + FormatHelpers.bytes(Int64(clamping: delta.magnitude))))
                                        .font(.caption).foregroundStyle(AppColor.secondaryText)
                                }
                                if let error = entry.errorMessages.first {
                                    Text(error)
                                        .font(AppFont.small(.medium))
                                        .foregroundStyle(AppColor.danger)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                            Text(String(format: String(localized: "%@ 项"), String(entry.itemCount)))
                                .font(AppFont.small(.medium))
                                .foregroundStyle(AppColor.tertiaryText)
                        }
                        .padding(12)
                        .background(AppColor.panel)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }

        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
