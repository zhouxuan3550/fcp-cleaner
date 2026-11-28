// [INPUT]: LibraryStore 设置状态、CleanupHistoryStore 历史与恢复入口。
// [OUTPUT]: 独立设置窗口和全局历史窗口内容。
// [POS]: 全局辅助窗口；历史中的恢复和永久清空沿用既有确认流程。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import AppKit

import SwiftUI

import FCPLibraryCleanerCore



struct AppSettings: View {

    @Bindable var store: LibraryStore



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

                    .font(.caption)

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

                                        Text(cache.allocatedBytes.map { String(format: String(localized: "识别缓存 %@"), String(FormatHelpers.bytes($0))) } ?? "大小不可用")

                                            .font(.caption)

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

            Stepper(String(format: String(localized: "磁盘预警：%@ GB"), String(store.lowSpaceWarningGB)), value: $store.lowSpaceWarningGB, in: 10...500, step: 10)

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
            Text("内置卷清理前自动创建本地快照，误删可整体回滚；快照由系统按需自动回收。外置卷的系统机制不可用，仍以废纸篓为回滚保障。")

                .font(AppFont.caption(.medium))

                .foregroundStyle(AppColor.tertiaryText)

                .fixedSize(horizontal: false, vertical: true)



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



