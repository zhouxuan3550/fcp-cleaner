// [INPUT]: LibraryStore 偏好与目录、CleanupHistoryStore、VaultManager、更新及品牌入口。
// [OUTPUT]: 设置窗口的扫描与提醒、清理与恢复、通用三页。
// [POS]: App 的独立设置场景。通过 Store 修改偏好，隔离舱清空须单独确认。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI

private enum SettingsPage: Int, CaseIterable {
    case scanning, cleanup, general

    var title: String {
        switch self {
        case .scanning: String(localized: "扫描与提醒")
        case .cleanup: String(localized: "清理与恢复")
        case .general: String(localized: "通用")
        }
    }

    var symbol: String {
        switch self {
        case .scanning: "viewfinder"
        case .cleanup: "shield.lefthalf.filled"
        case .general: "slider.horizontal.3"
        }
    }
}

struct AppSettings: View {
    @Bindable var store: LibraryStore
    @State private var page: SettingsPage = .scanning
    @FocusState private var focusedPage: SettingsPage?

    var body: some View {
        VStack(spacing: 0) {
            navigation
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch page {
                    case .scanning: ScanSettings(store: store)
                    case .cleanup: CleanupSettings(store: store)
                    case .general: GeneralSettings(store: store)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(page)
        }
        .frame(minWidth: 540, idealWidth: 600, maxWidth: 700, minHeight: 362, idealHeight: 368, maxHeight: 600)
        .font(AppFont.body())
        .foregroundStyle(AppColor.primaryText)
        .background(AppColor.workspace)
    }

    private var navigation: some View {
        HStack(spacing: 4) {
            ForEach(SettingsPage.allCases, id: \.self) { item in
                let selected = item == page
                let pendingFocus = focusedPage == item && !selected
                Button {
                    page = item
                    focusedPage = item
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: item.symbol)
                            .font(AppFont.heading(.medium))
                            .foregroundStyle(selected ? AppColor.settingsHighlight : AppColor.secondaryText)
                            .accessibilityHidden(true)
                        Text(item.title)
                            .font(AppFont.body(selected ? .semibold : .medium))
                            .lineLimit(1)
                            .foregroundStyle(selected || pendingFocus ? AppColor.primaryText : AppColor.secondaryText)
                    }
                    .background {
                        if pendingFocus {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(AppColor.settingsHighlight.opacity(0.16))
                                .padding(.horizontal, -8)
                                .padding(.vertical, -4)
                        }
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(true, interactions: .edit)
                .focusEffectDisabled()
                .focused($focusedPage, equals: item)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("settings.tab.\(item)")
                .onKeyPress(keys: [.space, .return], phases: .down) { key in
                    guard key.modifiers.isEmpty else { return .ignored }
                    page = item
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                    let index = item.rawValue + (key.key == .rightArrow ? 1 : -1)
                    guard let next = SettingsPage(rawValue: index) else { return .ignored }
                    page = next
                    focusedPage = next
                    return .handled
                }
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule().fill(AppColor.settingsHighlight).frame(height: 2)
                            .padding(.horizontal, 14)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .background(alignment: .bottom) { Divider() }
    }
}

// MARK: - 扫描与提醒

private struct ScanSettings: View {
    @Bindable var store: LibraryStore
    @State private var showsIgnored = false

    var body: some View {
        SettingsGroup(title: String(localized: "工作目录")) {
            Button {
                store.openWorkDirectoryPanel()
            } label: {
                Label("添加目录", systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(AppColor.settingsHighlight)
            .font(AppFont.callout(.semibold))
            .disabled(!store.hasRestoredPersistedState)
        } rows: {
            if !store.hasRestoredPersistedState {
                SettingsRow {
                    ProgressView().controlSize(.small)
                    Text("正在载入目录…").foregroundStyle(AppColor.secondaryText)
                    Spacer()
                }
            } else if store.workDirectories.isEmpty {
                SettingsRow {
                    Image(systemName: "folder")
                    Text("未指定目录，自动发现本机资源库")
                    Spacer()
                }
                .foregroundStyle(AppColor.secondaryText)
            } else {
                ForEach(store.workDirectories, id: \.self) { url in
                    if url != store.workDirectories.first { Divider() }
                    folder(url)
                }
            }
            if !store.ignoredLibraryDirectories.isEmpty {
                Divider()
                DisclosureGroup(isExpanded: $showsIgnored) {
                    ForEach(store.ignoredLibraryDirectories, id: \.self) { path in
                        HStack {
                            Text(verbatim: path)
                                .lineLimit(1).truncationMode(.middle).help(path)
                            Spacer(minLength: 6)
                            Button("恢复扫描") { store.resumeDirectory(path) }
                                .tint(AppColor.settingsHighlight)
                                .accessibilityLabel(String(format: String(localized: "恢复扫描 %@"), path))
                        }
                        .padding(.vertical, 5)
                    }
                } label: {
                    Text(String(format: String(localized: "已忽略目录（%@）"), String(store.ignoredLibraryDirectories.count)))
                }
                .padding(.vertical, 10)
            }
        }

        SettingsGroup(title: String(localized: "自动检查")) {
            SettingsRow {
                Text("定时扫描").accessibilityHidden(true)
                Spacer()
                Picker("定时扫描", selection: $store.scheduledCheckFrequency) {
                    ForEach(ScheduledCheckFrequency.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .tint(AppColor.accent)
                .fixedSize()
                .help("只扫描并提醒，不会自动清理。")
            }
            Divider()
            SettingsRow {
                Text("低空间预警").accessibilityHidden(true)
                Spacer()
                Text(verbatim: "\(store.lowSpaceWarningGB) GB").monospacedDigit().accessibilityHidden(true)
                Stepper("磁盘空间预警", value: $store.lowSpaceWarningGB, in: 10...500, step: 10)
                    .labelsHidden()
                    .accessibilityValue(Text(verbatim: "\(store.lowSpaceWarningGB) GB"))
            }
            Divider()
            SettingsSwitch(title: String(localized: "系统通知"), value: $store.notificationsEnabled)
                .help("定时扫描、清理完成或空间不足时通知我。")
        }
    }

    private func folder(_ url: URL) -> some View {
        SettingsRow {
            Image(systemName: "folder.fill")
                .font(AppFont.title())
                .foregroundStyle(AppColor.settingsHighlight)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: url.lastPathComponent)
                    .font(AppFont.body(.medium))
                Text(verbatim: (url.path as NSString).abbreviatingWithTildeInPath)
                    .font(AppFont.small())
                    .foregroundStyle(AppColor.secondaryText)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .help(url.path)
            Spacer(minLength: 0)
            if store.isDiscovering {
                ProgressView().controlSize(.small).accessibilityLabel("扫描中")
            } else if let status = store.workDirectoryStatuses[url] {
                if status.failed {
                    Label("检查磁盘或权限", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppColor.warning)
                        .fixedSize()
                } else {
                    Text(String(format: String(localized: "%@ 个资源库"), String(status.discoveredCount)))
                        .foregroundStyle(AppColor.secondaryText)
                        .monospacedDigit()
                        .fixedSize()
                        .help(String(format: String(localized: "上次扫描 %@"), status.updatedAt.formatted(date: .abbreviated, time: .shortened)))
                }
            }
            Button {
                store.removeWorkDirectory(url)
            } label: {
                Image(systemName: "minus.circle")
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.secondaryText)
            .help("移除工作目录，不删除磁盘文件")
            .accessibilityLabel(String(format: String(localized: "移除 %@"), url.lastPathComponent))
        }
        .padding(.vertical, 7)
    }
}

// MARK: - 清理与恢复

private struct CleanupSettings: View {
    @Bindable var store: LibraryStore
    @State private var summary: VaultSummary?
    @State private var showsConfirmation = false
    @State private var isPurging = false

    private var busy: Bool {
        store.isBatchSelectionLocked || store.cleanupHistory.isBusy || !store.cleanupHistory.isLoaded
    }

    var body: some View {
        SettingsGroup(title: String(localized: "清理选项")) {
            SettingsHelp(
                title: String(localized: "清理选项"),
                detail: String(localized: "单独列出波形和缩略图后，可保留其他渲染文件。切换会清除批量勾选并重新扫描。\n\nAPFS 本地快照仅适用于内置卷，由系统管理。")
            )
        } rows: {
            SettingsSwitch(title: String(localized: "单独列出波形和缩略图"), value: $store.lowValueCacheSplitEnabled)
                .disabled(store.isBatchSelectionLocked)
                .help("切换会清除批量勾选并重新扫描。")
                .accessibilityHint("切换会清除批量勾选并重新扫描。")
            Divider()
            SettingsSwitch(title: String(localized: "清理前创建 APFS 快照"), value: $store.cleanupSnapshotsEnabled)
        }

        SettingsGroup(title: String(localized: "隔离舱")) {
            SettingsHelp(
                title: String(localized: "隔离舱"),
                detail: String(localized: "在同一块 APFS 磁盘上保留可还原的副本，到期自动清退。即使清空废纸篓，副本也可能继续占用空间。")
            )
        } rows: {
            SettingsRow {
                Text("副本保留期").accessibilityHidden(true)
                Spacer()
                Picker("副本保留期", selection: $store.vaultRetentionDays) {
                    Text("不保留").tag(0)
                    Text("1 天").tag(1)
                    Text("3 天").tag(3)
                    Text("7 天").tag(7)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .tint(AppColor.accent)
                .fixedSize()
            }
            Divider()
            SettingsRow {
                if let summary, summary.batchCount > 0 {
                    Text(String(format: String(localized: "%@ 个批次 · 约 %@"), String(summary.batchCount), FormatHelpers.bytes(summary.estimatedBytes)))
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    Button(isPurging ? String(localized: "正在释放…") : String(localized: "清空隔离舱…")) {
                        showsConfirmation = true
                    }
                    .tint(AppColor.settingsDestructive)
                    .disabled(isPurging || busy || !store.cleanupHistory.canPersist)
                } else {
                    Text("当前副本")
                    Spacer()
                    if summary == nil {
                        ProgressView().controlSize(.small).accessibilityLabel("正在统计隔离舱")
                    } else {
                        Text("无").foregroundStyle(AppColor.secondaryText)
                    }
                }
            }
            if !store.cleanupHistory.canPersist {
                Divider()
                SettingsRow {
                    Text("清理记录不可用，暂不能清空隔离舱。")
                        .foregroundStyle(AppColor.warning)
                }
            }
        }
        .task(id: busy) {
            if !busy { await refreshSummary() }
        }
        .alert("清空隔离舱？", isPresented: $showsConfirmation) {
            Button("清空隔离舱", role: .destructive) {
                Task { await purgeAllVaults() }
            }
            .disabled(busy || isPurging || !store.cleanupHistory.canPersist)
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除所有隔离舱克隆，清理历史保留但不再支持原位还原。此操作不可撤销。")
        }
    }

    private func vaultRoots() async -> [URL] {
        let urls = store.libraries.map(\.url)
        return await Task.detached(priority: .utility) {
            VaultManager.allVaultRoots(for: urls)
        }.value
    }

    private func refreshSummary() async {
        let roots = await vaultRoots()
        guard !Task.isCancelled else { return }
        let updated = await VaultManager.summary(in: roots)
        guard !Task.isCancelled else { return }
        summary = updated
    }

    private func purgeAllVaults() async {
        guard !busy, !isPurging, store.cleanupHistory.canPersist else { return }
        isPurging = true
        defer { isPurging = false }
        let roots = await vaultRoots()
        guard !busy, store.cleanupHistory.canPersist else { return }
        await store.cleanupHistory.purgeAllVaults(in: roots)
        await store.refreshOrphanedVaultEntries()
        await refreshSummary()
    }
}

// MARK: - 通用

private struct GeneralSettings: View {
    @Bindable var store: LibraryStore
    @State private var copied = false

    var body: some View {
        SettingsGroup(title: String(localized: "外观")) {
            SettingsRow {
                Text("主题").accessibilityHidden(true)
                Spacer()
                Picker("主题", selection: $store.appearanceMode) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .tint(AppColor.accent)
                .fixedSize()
            }
        }

        SettingsGroup(title: String(localized: "命令行工具")) {
            SettingsRow {
                Image(systemName: "terminal").foregroundStyle(AppColor.secondaryText)
                Text(verbatim: "fcp-cleaner").font(AppFont.body(.medium, design: .monospaced))
                Spacer()
                Button(copied ? String(localized: "已复制命令") : String(localized: "复制安装命令")) {
                    let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/fcp-cleaner").path
                    let command = "sudo ln -sf \"\(helper)\" /usr/local/bin/fcp-cleaner"
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(command, forType: .string)
                }
                .tint(AppColor.settingsHighlight)
                .help("支持脚本定时只读巡检、--event / --low-value-only 与 JSON 报告输出")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { copied = false }
                }
            }
        }

        SettingsGroup(title: String(localized: "关于")) {
            SettingsRow {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().scaledToFit().frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "FCP Cleaner").font(AppFont.heading(.semibold))
                    BrandLinksView(
                        repositoryURL: URL(string: "https://github.com/zhouxuan3550/fcp-cleaner"),
                        repositoryName: "FCP Cleaner"
                    )
                }
                Spacer()
                Button("检查更新") { UpdateController.shared.checkForUpdates() }
                    .tint(AppColor.settingsHighlight)
                    .disabled(!UpdateController.shared.isConfigured)
            }
            .padding(.vertical, 10)
        }
    }
}

// MARK: - 共用分组与控件

private struct SettingsGroup<Accessory: View, Rows: View>: View {
    let title: String
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let rows: Rows

    init(title: String, @ViewBuilder accessory: () -> Accessory = { EmptyView() }, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.accessory = accessory()
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(AppFont.body(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                accessory
            }
            .frame(minHeight: 20)
            .padding(.horizontal, 3)
            VStack(alignment: .leading, spacing: 0) {
                rows
            }
            .padding(.horizontal, 14)
            .background(AppColor.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

private struct SettingsRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) { content }
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
    }
}

private struct SettingsSwitch: View {
    let title: String
    @Binding var value: Bool

    var body: some View {
        SettingsRow {
            Toggle(isOn: $value) {
                HStack {
                    Text(title)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .toggleStyle(.switch)
            .tint(AppColor.accent)
        }
    }
}

private struct SettingsHelp: View {
    let title: String
    let detail: String
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(AppFont.heading(.medium))
                .foregroundStyle(AppColor.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(format: String(localized: "了解%@"), title))
        .help(String(format: String(localized: "了解%@"), title))
        .popover(isPresented: $presented) {
            Text(detail)
                .font(AppFont.body())
                .lineSpacing(3)
                .frame(width: 272, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
        }
    }
}
