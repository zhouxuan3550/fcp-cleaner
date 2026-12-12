// [INPUT]: LibraryStore 设置状态、CleanupHistoryStore 历史与恢复入口。
// [OUTPUT]: 独立设置窗口和全局历史窗口内容。
// [POS]: 全局辅助窗口；历史中的恢复和永久清空沿用既有确认流程。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

struct AppSettings: View {
    @Bindable var store: LibraryStore
    @State private var vaultSummary: VaultSummary?
    @State private var backupsSummary: FinalCutBackupsSummary?
    @State private var copiedCLIInstallCommand = false
    @State private var showsPurgeAllConfirmation = false
    @State private var isPurgingAllVaults = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置")
                .font(AppFont.title(.semibold, design: .rounded))
            sectionHeader(String(localized: "扫描"))
            HStack {
                Text("工作目录")
                    .font(AppFont.body(.semibold))
                Spacer()
                Button("添加") { store.openWorkDirectoryPanel() }
                    .buttonStyle(.borderless)
            }
            if store.workDirectories.isEmpty {
                Text("未设置")
                    .font(AppFont.caption())
                    .foregroundStyle(AppColor.secondaryText)
            } else {
                VStack(spacing: 8) {
                    ForEach(store.workDirectories, id: \.self) { url in
                        HStack(spacing: 9) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(AppColor.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(url.lastPathComponent)
                                    .font(AppFont.callout(.medium))
                                    .lineLimit(1)
                                Text(url.path)
                                    .font(AppFont.caption(design: .monospaced))
                                    .foregroundStyle(AppColor.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let status = store.workDirectoryStatuses[url] {
                                    Text(workDirectoryStatusText(status))
                                        .font(AppFont.caption(.medium))
                                        .foregroundStyle(status.failed ? AppColor.danger : AppColor.tertiaryText)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            Button {
                                store.removeWorkDirectory(url)
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(AppColor.secondaryText)
                            .accessibilityLabel(String(format: String(localized: "移除 %@"), String(url.lastPathComponent)))
                        }
                        .padding(9)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
            if !store.possibleOrphanCaches.isEmpty {
                DisclosureGroup(String(format: String(localized: "疑似孤立缓存（%@）"), String(store.possibleOrphanCaches.count))) {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(store.possibleOrphanCaches) { cache in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cache.url.lastPathComponent).lineLimit(1)
                                        Text(
                                            cache.allocatedBytes.map {
                                                String(format: String(localized: "识别缓存 %@"), String(FormatHelpers.bytes($0)))
                                            } ?? String(localized: "大小不可用")
                                        )
                                        .font(AppFont.caption())
                                        .foregroundStyle(AppColor.secondaryText)
                                    }
                                    Spacer()
                                    Button("显示") { NSWorkspace.shared.activateFileViewerSelecting([cache.url]) }
                                        .buttonStyle(.borderless)
                                }
                                .help(cache.url.path)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                    .padding(.top, 4)
                }
                .font(AppFont.callout(.medium))
                .help("仅识别工作目录中的疑似缓存文件夹，无法确认其是否被其他资源库使用。")
            }
            if !store.ignoredLibraryDirectories.isEmpty {
                sectionHeader(String(localized: "已忽略目录（自动发现不再扫描）"))
                VStack(spacing: 8) {
                    ForEach(store.ignoredLibraryDirectories, id: \.self) { path in
                        HStack(spacing: 9) {
                            Image(systemName: "bell.slash.fill")
                                .foregroundStyle(AppColor.tertiaryText)
                            Text(path)
                                .font(AppFont.caption(design: .monospaced))
                                .foregroundStyle(AppColor.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("恢复") { store.resumeDirectory(path) }
                                .buttonStyle(.borderless)
                                .font(AppFont.small(.medium))
                        }
                        .padding(9)
                        .background(AppColor.control)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
            Picker("定时检查", selection: $store.scheduledCheckFrequency) {
                ForEach(ScheduledCheckFrequency.allCases) { frequency in
                    Text(frequency.title).tag(frequency)
                }
            }
            .pickerStyle(.segmented)
            Text("到点自动发现并增量扫描，完成后仅发送通知，绝不自动清理")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
            Stepper(
                String(format: String(localized: "磁盘预警：%@ GB"), String(store.lowSpaceWarningGB)), value: $store.lowSpaceWarningGB,
                in: 10...500, step: 10
            )
            .font(AppFont.callout(.medium))
            Divider()
            sectionHeader(String(localized: "清理安全"))
            Toggle("清理前创建 APFS 快照", isOn: $store.cleanupSnapshotsEnabled)
                .toggleStyle(.switch)
            Toggle("重构低价值缓存（波形/缩略图）", isOn: $store.lowValueCacheSplitEnabled)
                .toggleStyle(.switch)
            Text("开启后，波形与缩略图从渲染文件中拆分为独立候选（两者 FCP 秒级重生），高代价渲染文件随之保留，可单独清理。切换后首次扫描会全量重扫。")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            Picker("隔离舱保留期", selection: $store.vaultRetentionDays) {
                Text("不保留").tag(0)
                Text("1 天").tag(1)
                Text("3 天").tag(3)
                Text("7 天").tag(7)
            }
            .pickerStyle(.segmented)
            Text("清理前对候选目录做同卷 APFS 克隆（零额外占用），支持一键原位还原；到期自动清退。外置卷库的舱位在该卷根目录。")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let vaultSummary {
                HStack(spacing: 10) {
                    Text(
                        vaultSummary.batchCount > 0
                            ? String(
                                format: String(localized: "当前隔离舱：%@ 个批次 · 约 %@"), String(vaultSummary.batchCount),
                                String(FormatHelpers.bytes(vaultSummary.estimatedBytes)))
                            : String(localized: "当前隔离舱：空")
                    )
                    .font(AppFont.callout(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                    Spacer(minLength: 0)
                    if vaultSummary.batchCount > 0 {
                        Button(isPurgingAllVaults ? String(localized: "正在释放…") : String(localized: "立即释放全部隔离舱")) {
                            showsPurgeAllConfirmation = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isPurgingAllVaults)
                    }
                }
            }
            Text("内置卷清理前自动创建本地快照，误删可整体回滚；快照由系统按需自动回收。外置卷的系统机制不可用，仍以废纸篓为回滚保障。")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text("空间说明：废纸篓里的项目与隔离舱克隆共享同一份数据块——在 Finder 清空废纸篓之前，空间不会真正释放；清空后克隆仍会占用到保留期结束或手动释放。")
                .font(AppFont.caption(.medium))
                .foregroundStyle(AppColor.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let backupsSummary, backupsSummary.totalBackupCount > 0 {
                HStack(spacing: 10) {
                    Text(
                        backupsSummary.staleCountOver30Days > 0
                            ? String(
                                format: String(localized: "Final Cut 自动备份：%@ 个（共 %@，超 30 天 %@）"),
                                String(backupsSummary.totalBackupCount),
                                String(FormatHelpers.bytes(backupsSummary.totalAllocatedSize)),
                                String(FormatHelpers.bytes(backupsSummary.staleBytesOver30Days))
                            )
                            : String(
                                format: String(localized: "Final Cut 自动备份：%@ 个（共 %@）"),
                                String(backupsSummary.totalBackupCount),
                                String(FormatHelpers.bytes(backupsSummary.totalAllocatedSize))
                            )
                    )
                    .font(AppFont.callout(.medium))
                    .foregroundStyle(AppColor.secondaryText)
                    Spacer(minLength: 0)
                    Button(String(localized: "在 Finder 中打开")) {
                        NSWorkspace.shared.open(backupsSummary.backupsRoot)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Divider()
            sectionHeader(String(localized: "通知与外观"))
            Toggle("完成与空间通知", isOn: $store.notificationsEnabled)
                .toggleStyle(.switch)
            Picker("外观", selection: $store.appearanceMode) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("命令行工具（fcp-cleaner）")
                        .font(AppFont.callout(.medium))
                    Text("支持脚本定时只读巡检、--event / --low-value-only 与 JSON 报告输出")
                        .font(AppFont.caption())
                        .foregroundStyle(AppColor.tertiaryText)
                }
                Spacer(minLength: 0)
                Button(copiedCLIInstallCommand ? String(localized: "已复制命令") : String(localized: "复制安装命令")) {
                    let helperPath =
                        Bundle.main.bundleURL
                        .appendingPathComponent("Contents/Helpers/fcp-cleaner")
                        .path
                    let cmd = "sudo ln -sf \"\(helperPath)\" /usr/local/bin/fcp-cleaner"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cmd, forType: .string)
                    copiedCLIInstallCommand = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Divider()
            sectionHeader(String(localized: "关于"))
            BrandLinksView(
                repositoryURL: URL(string: "https://github.com/zhouxuan3550/fcp-cleaner"),
                repositoryName: "FCP Cleaner"
            )
            Button("检查更新") {
                UpdateController.shared.checkForUpdates()
            }
            .disabled(!UpdateController.shared.isConfigured)
        }
        .padding(24)
        .frame(maxWidth: 680, alignment: .leading)
        .frame(maxWidth: .infinity)
        .task {
            await refreshVaultSummary()
            backupsSummary = await FinalCutBackupsAudit.audit()
        }
        .alert(String(localized: "释放全部隔离舱？"), isPresented: $showsPurgeAllConfirmation) {
            Button(String(localized: "释放"), role: .destructive) {
                Task { await purgeAllVaults() }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: {
            Text("将永久删除所有隔离舱克隆，清理历史保留但不再支持原位还原。此操作不可撤销。")
        }
    }

    /// 舱位解析（resourceValues）与目录汇总全部后台执行（G3）。
    private func refreshVaultSummary() async {
        let libraryURLs = store.libraries.map(\.url)

        let roots = await Task.detached(priority: .utility) {
            VaultManager.allVaultRoots(for: libraryURLs)
        }.value
        vaultSummary = await VaultManager.summary(in: roots)
    }

    private func purgeAllVaults() async {
        isPurgingAllVaults = true
        defer { isPurgingAllVaults = false }

        let libraryURLs = store.libraries.map(\.url)

        let roots = await Task.detached(priority: .utility) {
            VaultManager.allVaultRoots(for: libraryURLs)
        }.value
        _ = await VaultManager.purgeAllSnapshots(in: roots)
        store.cleanupHistory.clearAllVaultAssociations()
        await refreshVaultSummary()
    }

    private func workDirectoryStatusText(_ status: WorkDirectoryStatus) -> String {
        if status.failed { return String(localized: "无法访问（检查磁盘连接与权限）") }
        if status.discoveredCount == 0 { return String(localized: "此目录内未发现 .fcpbundle") }

        let time = status.updatedAt.formatted(date: .omitted, time: .shortened)
        return String(format: String(localized: "发现 %@ 个资源库 · %@"), String(status.discoveredCount), String(time))
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(AppFont.small(.semibold))
            .foregroundStyle(AppColor.tertiaryText)
            .textCase(.uppercase)
    }
}
