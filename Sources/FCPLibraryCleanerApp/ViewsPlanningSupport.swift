// [INPUT]: 扫描快照、勾选范围、风险类型和增长样本。
// [OUTPUT]: 批量清单、保护开关、针对性预检操作及只读复扫状态。
// [POS]: App 单库、总览、确认弹窗共用组件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import AppKit
import FCPLibraryCleanerCore
import SwiftUI

extension LibraryStore {
    func openLibraryDetails(_ record: LibraryRecord) {
        searchText = ""
        selectedVolumeURL = nil
        showsBatchDetail = true
        select(record)
    }
}

struct ProtectionButton: View {
    let store: LibraryStore
    let record: LibraryRecord
    var event: String? = nil
    var locked: Bool { event.map(record.editingEvents.contains) ?? record.editingLock }
    var body: some View {
        let title = locked ? String(localized: "解除剪辑保护") : String(localized: "标记为剪辑中")
        Button { store.toggleProtection(record, event: event) } label: {
            Image(systemName: locked ? "lock.fill" : "lock.open")
                .foregroundStyle(locked ? AppColor.warning : AppColor.secondaryText)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
        .disabled(store.isBatchSelectionLocked || (event != nil && record.editingLock))
    }
}

struct PreflightRecovery: View {
    let store: LibraryStore
    let record: LibraryRecord
    var dismissSheet: (() -> Void)? = nil

    @ViewBuilder var body: some View {
        Group {
            switch record.preflightFailure {
            case .known(.permissionDenied(let target)):
                Button("重新授权") { act { store.reauthorizeLibraryAccess(record, target: target) } }
            case .known(.readOnlyVolume(let path)):
                Button("磁盘诊断") { act {
                    store.openLibraryDetails(record)
                    store.diagnoseVolumeAccess(record, path: path)
                } }
            case .known(.volumeOffline):
                Button("查看依赖关系") { act {
                    store.preferredDisk = record.unavailableVolumes.first ?? record.volumeURL
                    store.viewingDiskDependencies = true
                    store.showsDashboard = true
                } }
            case .known(.recoveryWriteFailed):
                OpenHistoryButton()
            case .known(.usageUnknown), .known(.libraryInUse), .known(.trashFailed):
                Button("重新检查") { act {
                    if record.blockedRequest != nil { store.requestRetry(record) }
                    else { store.scan(record, force: true) }
                } }
            default:
                Button("重扫此库") { act { store.scan(record, force: true) } }
            }
        }.buttonStyle(.borderless).disabled(store.isBatchSelectionLocked || record.isScanning || record.isQueued)
    }

    private func act(_ action: @escaping @MainActor () -> Void) {
        dismissSheet?()
        Task { @MainActor in
            if dismissSheet != nil { try? await Task.sleep(for: .milliseconds(230)) }
            action()
        }
    }
}

private struct OpenHistoryButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("清理记录") { openWindow(id: AuxiliaryWindowID.history) }
    }
}

struct BatchChecklist: View {
    let store: LibraryStore
    var body: some View {
        let records = store.libraries.filter { store.batchSelectedIDs.contains($0.id) }
        let visible = Set(store.filteredLibraries.map(\.id))
        let outside = records.filter { !visible.contains($0.id) }.count
        let blocked = records.filter { $0.preflightFailure != nil || !store.canCleanRecord($0) }.count
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("已选清单").font(.title2.bold())
                Spacer()
                Text(String(format: String(localized: "已选 %@ · 筛选外 %@ · 受阻 %@"), String(records.count), String(outside), String(blocked)))
                    .foregroundStyle(AppColor.secondaryText)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(records) { record in
                        Rectangle().fill(AppColor.border).frame(height: 1)
                        HStack {
                            Button {
                                store.batchSelectedIDs.remove(record.id)
                            } label: { Image(systemName: "checkmark.square.fill") }
                            .buttonStyle(.borderless).accessibilityLabel("取消选择").disabled(store.isBatchSelectionLocked)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text(summary(record)).font(.caption).foregroundStyle(AppColor.secondaryText).lineLimit(2)
                            }
                            if !visible.contains(record.id) { Text("筛选外").font(.caption).foregroundStyle(AppColor.secondaryText) }
                            Spacer()
                            if store.canCleanRecord(record) { Text(FormatHelpers.bytes(record.cleanableDisplaySize)).monospacedDigit() }
                            Button { store.openLibraryDetails(record) } label: { Image(systemName: "chevron.right") }
                                .buttonStyle(.borderless).accessibilityLabel("查看资源库")
                        }
                        if let failure = record.preflightFailure {
                            HStack {
                                Text(failure.advice).font(.callout).foregroundStyle(AppColor.warning)
                                Spacer()
                                PreflightRecovery(store: store, record: record)
                            }
                        }
                    }
                }.padding(.bottom, 76)
            }
        }.foregroundStyle(AppColor.primaryText).padding(22).frame(maxWidth: .infinity, maxHeight: .infinity)
        .compatibleGlassEffect(in: RoundedRectangle(cornerRadius: 20), fallbackColor: AppColor.workspace)
    }

    private func summary(_ record: LibraryRecord) -> String {
        if record.accessReport?.mounted == false { return String(localized: "磁盘已断开") }
        if record.isScanning || record.isQueued { return String(localized: "正在更新") }
        if !store.canCleanRecord(record) { return String(localized: "未达门槛或待复核") }
        let items = record.scanResult?.cacheItems.filter { record.isPermitted($0) } ?? []
        let disks = Set(items.map { store.diskName(record.inventory.items[$0.url]?.volume ?? record.volumeURL) })
        return (disks.sorted() + Set(items.map(\.category.chineseName)).sorted()).joined(separator: " · ")
    }
}

struct UpdatingLibrary: View {
    let store: LibraryStore
    let record: LibraryRecord
    let previous: LibraryScanResult
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                ProgressView().controlSize(.small)
                Text("上次结果 · 正在更新")
                if let date = record.lastScanned { Text(date, style: .relative).foregroundStyle(AppColor.secondaryText) }
                Spacer()
                if record.isScanning || record.isQueued {
                    Button("取消扫描") { store.cancelScan(record) }
                }
            }
            if let partial = record.scanPartialResults, partial.totalDirectories > 0 {
                ProgressView(value: Double(partial.completedDirectories), total: Double(partial.totalDirectories))
            }
            ScrollView {
                VStack(spacing: 16) {
                    StorageBreakdownBar(result: previous)
                    CleanupList(result: previous, scannedAt: record.lastScanned)
                }
            }
        }.padding(22)
    }
}

struct GrowthRows: View {
    let library: LibraryRecord
    let store: LibraryStore
    var expanded = false
    var body: some View {
        ForEach(Array(library.growth.prefix(expanded ? library.growth.count : 1))) { growth in
            HStack {
                Image(systemName: "arrow.up.right").foregroundStyle(AppColor.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: [growth.key.event, growth.key.category.chineseName].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1).truncationMode(.middle)
                    HStack {
                        Text(growth.afterCleanup ? String(localized: "清理后增长") : String(localized: "较上次扫描增长"))
                        Text(growth.since, style: .date)
                    }.font(.caption).foregroundStyle(AppColor.secondaryText)
                }
                Spacer()
                Text(verbatim: "+" + FormatHelpers.bytes(growth.delta)).monospacedDigit()
                ProtectionButton(store: store, record: library, event: growth.key.event)
            }
        }
    }
}
