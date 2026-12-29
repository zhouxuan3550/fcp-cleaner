// [INPUT]: CleanupHistoryStore 与 LibraryStore 设置状态。
// [OUTPUT]: 清理历史弹窗视图。
// [POS]: 自 ViewsSettingsAndHistory.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

struct CleanupHistoryView: View {
    let store: CleanupHistoryStore
    var libraryStore: LibraryStore?
    @State private var restoreMessage: String?
    @State private var isRestoring = false
    @State private var entryToPurge: CleanupHistoryEntry?
    @State private var pendingVaultRelease: [CleanupHistoryEntry] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("清理记录")
                    .font(AppFont.title(.semibold, design: .rounded))
                Spacer()
                if !store.entries.isEmpty {
                    Menu {
                        Button("导出 CSV") { Task { await store.presentExportPanel(as: .csv) } }
                        Button("导出 JSON") { Task { await store.presentExportPanel(as: .json) } }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(AppFont.callout(.medium))
                    }
                    .accessibilityLabel("导出清理记录")
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    Button("清空") { store.clear() }
                        .buttonStyle(.borderless)
                        .disabled(isRestoring || store.isBusy || libraryStore?.isCleaning == true)
                }
            }
            if let monthly = monthlySummary {
                Label(
                    String(
                        format: String(localized: "本月已清理 %@ 次 · 移入废纸篓 %@"), String(monthly.count),
                        String(FormatHelpers.bytes(monthly.freed))), systemImage: "calendar.badge.checkmark"
                )
                .font(AppFont.small(.semibold))
                .foregroundStyle(AppColor.accent)
                .help("按清理记录所在月份统计（当地时间）")
            }
            if !store.entries.isEmpty {
                insightsSection
            }
            if let libraryStore {
                orphanedVaultBanner(libraryStore)
                interruptedCleanupBanners(libraryStore)
            }
            if store.entries.isEmpty {
                if !store.canPersist {
                    Text("清理历史无法读取，已暂停清理。请检查档案和访问权限。")
                        .foregroundStyle(AppColor.warning)
                } else if store.isLoaded {
                    Text("暂无记录")
                        .font(AppFont.callout(.medium))
                        .foregroundStyle(AppColor.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 90)
                } else {
                    // 历史在后台加载（通常一帧内完成）：先不闪现「暂无记录」。
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 90)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(store.entries) { entry in
                            HStack(spacing: 10) {
                                CleanupOutcomeIcon(cancelled: entry.wasCancelled == true, hasErrors: !entry.errorMessages.isEmpty)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.libraryName)
                                        .font(AppFont.callout(.semibold))
                                        .lineLimit(1)
                                    Text(
                                        String(
                                            format: String(localized: "%@ · 移入废纸篓 %@"),
                                            String(entry.date.formatted(date: .abbreviated, time: .shortened)),
                                            String(FormatHelpers.bytes(entry.freedSize)))
                                    )
                                    .font(AppFont.small(.medium))
                                    .foregroundStyle(AppColor.secondaryText)
                                    if let delta = entry.availableSpaceChange {
                                        Text(
                                            String(format: String(localized: "卷可用空间变化 %@"),
                                                (delta < 0 ? "−" : "+") + FormatHelpers.bytes(Int64(clamping: delta.magnitude)))
                                        )
                                        .font(AppFont.small(.medium))
                                        .foregroundStyle(AppColor.secondaryText)
                                        .help("此值包含操作期间磁盘上其他活动造成的变化")
                                    }
                                }
                                Spacer()
                                if !entry.trashedItems.isEmpty {
                                    if entry.volumes?[entry.libraryURL.path] != nil
                                        && entry.trashedItems.contains(where: {
                                            $0.snapshot != nil && entry.volumes?[$0.originalURL.path] != nil
                                        })
                                    {
                                        Button("恢复") {
                                            guard !isRestoring else { return }
                                            isRestoring = true
                                            Task {
                                                restoreMessage = await store.restore(entry)
                                                isRestoring = false
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(isRestoring || store.isBusy || libraryStore?.isCleaning == true)
                                    }
                                    if entry.vaultID != nil {
                                        Button("原位还原") {
                                            guard !isRestoring else { return }
                                            isRestoring = true
                                            Task {
                                                restoreMessage = await store.restoreFromVault(entry)
                                                isRestoring = false
                                            }
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(isRestoring || store.isBusy || libraryStore?.isCleaning == true)
                                    }
                                    Button("废纸篓") { Task { await store.showInTrash(entry) } }
                                        .buttonStyle(.borderless)
                                        .disabled(isRestoring || store.isBusy || libraryStore?.isCleaning == true)
                                    if entry.trashedItems.contains(where: { $0.snapshot != nil }) {
                                        Button("清空本次") { entryToPurge = entry }
                                            .buttonStyle(.borderless)
                                            .disabled(isRestoring || store.isBusy || libraryStore?.isCleaning == true)
                                    }
                                }
                            }
                            .padding(10)
                            .background(AppColor.control)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .frame(minHeight: 260, maxHeight: .infinity)
            }
            if let restoreMessage {
                Text(restoreMessage)
                    .font(AppFont.small(.medium))
                    .foregroundStyle(AppColor.secondaryText)
            }
        }
        .padding(24)
        .frame(minWidth: 620, minHeight: 460, alignment: .topLeading)
        .alert(
            String(localized: "释放这些隔离舱副本？"),
            isPresented: Binding(
                get: { !pendingVaultRelease.isEmpty }, set: { if !$0 { pendingVaultRelease = [] } }
            ), presenting: pendingVaultRelease
        ) { selected in
            Button("释放", role: .destructive) {
                Task { await libraryStore?.releaseOrphanedVaults(selected) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将永久删除已核实的隔离舱副本，删除后无法原位还原。")
        }
        .alert(
            String(localized: "永久删除本次清理的项目？"),
            isPresented: Binding(
                get: { entryToPurge != nil },
                set: { if !$0 { entryToPurge = nil } }
            ), presenting: entryToPurge
        ) { entry in
            Button("永久删除", role: .destructive) {
                isRestoring = true
                Task {
                    restoreMessage = await store.purge(entry.id)
                    isRestoring = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("仅清空本次记录中可验证的废纸篓项目，删除后无法恢复。")
        }
    }

    /// 本月（当地时区）清理汇总：数据全部来自既有历史，无额外持久化。
    /// 历史洞察：按卷合计、按类目合计与平均耗时，全部由内存态条目聚合。
    @ViewBuilder
    private var insightsSection: some View {
        let volumeTotals = Dictionary(grouping: store.entries, by: { $0.volumeName ?? String(localized: "未知卷") })
            .mapValues { entries in entries.reduce(Int64(0)) { $0 + $1.freedSize } }
            .sorted { $0.value > $1.value }
        let recentCutoff = Date().addingTimeInterval(-30 * 86_400)

        let categoryRecent = Dictionary(grouping: store.entries.filter { $0.date >= recentCutoff }.flatMap { $0.categories }, by: { $0 })
            .mapValues { $0.count }
        let categoryTotals = Dictionary(grouping: store.entries.flatMap { $0.categories }, by: { $0 })
            .mapValues { $0.count }
            .sorted { $0.value > $1.value }
        let durations = store.entries.compactMap(\.elapsedSeconds)
        VStack(alignment: .leading, spacing: 6) {
            Text("洞察")
                .font(AppFont.caption(.semibold))
                .foregroundStyle(AppColor.tertiaryText)
            if !volumeTotals.isEmpty {
                let top = volumeTotals.prefix(3)
                Text("按卷：\(top.map { "\($0.key) \(FormatHelpers.bytes($0.value))" }.joined(separator: " · "))")
                    .font(AppFont.small(.medium))
                    .foregroundStyle(AppColor.secondaryText)
            }
            if !categoryTotals.isEmpty {
                let lines = categoryTotals.map { key, total -> String in
                    let recent = categoryRecent[key] ?? 0
                    return String(format: String(localized: "%@ 近30天 %@ · 累计 %@"), String(key.chineseName), String(recent), String(total))
                }
                Text("按类目：\(lines.joined(separator: " · "))")
                    .font(AppFont.small(.medium))
                    .foregroundStyle(AppColor.secondaryText)
            }
            if durations.count >= 2 {
                let average = durations.reduce(0.0, +) / Double(durations.count)
                Text(
                    String(
                        format: String(localized: "平均执行耗时：%@（%@ 次有记录）"), String(FormatHelpers.duration(average)), String(durations.count))
                )
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.secondaryText)
            }
        }
        .padding(.top, 2)
    }

    private var monthlySummary: (freed: Int64, count: Int)? {
        let calendar = Calendar.current
        let monthEntries = store.entries.filter {
            calendar.isDate($0.date, equalTo: Date(), toGranularity: .month)
        }
        guard !monthEntries.isEmpty else { return nil }
        return (monthEntries.reduce(0) { $0 + $1.freedSize }, monthEntries.count)
    }

    /// 废纸篓孤儿隔离舱条：用户已在 Finder 清空废纸篓，克隆仍持有块引用。
    /// 一行克制说明 + 「立即释放」；释放走用户显式确认后的批量删除。
    @ViewBuilder
    private func orphanedVaultBanner(_ libraryStore: LibraryStore) -> some View {
        if !libraryStore.orphanedVaultEntries.isEmpty {
            let total = libraryStore.orphanedVaultEntries.reduce(Int64(0)) { sum, entry in
                let result = sum.addingReportingOverflow(store.orphanCloneSizes[entry.id] ?? 0)
                return result.overflow ? .max : result.partialValue
            }
            HStack(spacing: 10) {
                Image(systemName: "shippingbox.and.arrow.backward.fill")
                    .foregroundStyle(AppColor.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text("废纸篓已清空，隔离舱仍持有块引用")
                        .font(AppFont.callout(.semibold))
                    Text(
                        String(
                            format: String(localized: "%@ 个批次的克隆仍在占用约 %@ 空间；删除后这些清理将无法原位还原。"),
                            String(libraryStore.orphanedVaultEntries.count), String(FormatHelpers.bytes(total))
                        )
                    )
                    .font(AppFont.caption(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                }
                Spacer(minLength: 8)
                Button(String(localized: "立即释放")) {
                    pendingVaultRelease = libraryStore.orphanedVaultEntries
                }
                .buttonStyle(.bordered)
                .disabled(store.isBusy || libraryStore.isCleaning)
                .controlSize(.small)
                .help(String(localized: "删除这些批次的隔离舱克隆，真正回收磁盘空间"))
            }
            .padding(10)
            .background(AppColor.control.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }

    /// 上次清理中断的待清计划入口：重建走普通确认流程，绝不自动清理。
    @ViewBuilder
    private func interruptedCleanupBanners(_ libraryStore: LibraryStore) -> some View {
        if !libraryStore.interruptedCleanups.isEmpty {
            VStack(spacing: 8) {
                ForEach(libraryStore.interruptedCleanups) { item in
                    HStack(spacing: 9) {
                        Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                            .foregroundStyle(AppColor.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(format: String(localized: "上次清理中断：%@"), String(item.libraryName)))
                                .font(AppFont.callout(.semibold))
                                .lineLimit(1)
                            if !item.isAvailable {
                                Text("请连接原磁盘并检查访问权限。无法核实的旧任务请重新扫描。")
                                    .font(AppFont.small(.medium))
                                    .foregroundStyle(AppColor.warning)
                            }
                            Text(
                                String(
                                    format: String(localized: "%@ 项未完成 · %@"), String(item.pendingCount),
                                    String(FormatHelpers.bytes(item.pendingSize)))
                            )
                            .font(AppFont.small(.medium))
                            .foregroundStyle(AppColor.secondaryText)
                        }
                        Spacer(minLength: 6)
                        Button("重建待清计划") { libraryStore.rebuildInterruptedCleanup(item) }
                            .disabled(!item.isAvailable || libraryStore.isCleaning || libraryStore.isPreflighting)
                            .buttonStyle(.borderless)
                            .foregroundStyle(AppColor.accent)
                        Button("忽略") { libraryStore.discardInterruptedCleanup(item) }
                            .disabled(libraryStore.isCleaning)
                            .buttonStyle(.borderless)
                            .foregroundStyle(AppColor.secondaryText)
                    }
                    .padding(10)
                    .background(AppColor.control)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }
}
