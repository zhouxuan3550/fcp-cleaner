// [INPUT]: 资源库快照、按卷目录清单、容量与原片关系。
// [OUTPUT]: 按盘选择目录、目标容量推荐、只读反向依赖、跨库原片核对与定向批量预检。
// [POS]: App 总览，推荐只修改勾选。实际移动必须通过 Store 预检和确认。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import SwiftUI
import AppKit
import FCPLibraryCleanerCore

struct DashboardView: View {
    @Bindable var store: LibraryStore
    private var roots: [URL] {
        store.storageVolumes.sorted { a, b in
            let x = store.diskCapacities[a]?.available ?? .max
            let y = store.diskCapacities[b]?.available ?? .max
            return x == y ? a.path < b.path : x < y
        }
    }
    private var root: URL? {
        if let preferred = store.preferredDisk, roots.contains(preferred) { return preferred }
        return roots.first
    }
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button {
                        store.showsDashboard = false
                    } label: { Label("资源库", systemImage: "chevron.left") }
                    .buttonStyle(.borderless)
                    Spacer()
                    Button { store.evaluateLowSpace() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help("更新磁盘容量").accessibilityLabel("更新磁盘容量")
                }
                Text("磁盘").font(.headline)
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(roots, id: \.self) { url in
                            diskButton(url)
                        }
                    }
                }
                Rectangle().fill(AppColor.border).frame(height: 1)
                MediaReviewButton(store: store)
                Text("近 7 天移入废纸篓").font(.callout).foregroundStyle(AppColor.secondaryText)
                Text(FormatHelpers.bytes(store.weeklyTrashedSize)).font(.title2.bold()).monospacedDigit()
                if store.editingActive {
                    Label("剪辑中 · 扫描已降速", systemImage: "tortoise").font(.caption)
                }
            }
            .padding(18).frame(width: 245)
            .compatibleGlassEffect(in: RoundedRectangle(cornerRadius: 20), fallbackColor: AppColor.panel)
            if let root {
                DiskWorkspace(store: store, root: root, rows: store.diskRows(root))
                    .id(root)
            } else {
                ContentUnavailableView("暂无磁盘", systemImage: "externaldrive")
            }
        }
        .foregroundStyle(AppColor.primaryText)
        .onAppear { store.evaluateLowSpace() }
        .onChange(of: roots, initial: true) { _, _ in store.preferredDisk = root }
        .onChange(of: store.cleanupHistory.entries.count) { _, _ in store.evaluateLowSpace() }
    }

    private func diskButton(_ url: URL) -> some View {
        let capacity = store.diskCapacities[url]
        let active = root == url
        return Button { store.preferredDisk = url } label: {
            VStack(alignment: .leading, spacing: 8) {
                Label(store.diskName(url), systemImage: url.path == "/" ? "internaldrive" : "externaldrive")
                    .font(.headline).foregroundStyle(AppColor.primaryText).lineLimit(1).truncationMode(.middle)
                if let used = capacity?.usage {
                    CapacityMeter(used: used, highlight: active)
                }
                if let free = capacity?.available {
                    Text(String(format: String(localized: "可用 %@"), FormatHelpers.bytes(free)))
                        .foregroundStyle(capacity?.usage ?? 0 > 0.95 ? AppColor.warning : AppColor.secondaryText)
                } else {
                    Text(capacity == nil ? String(localized: "正在读取…") : String(localized: "离线或无法读取"))
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(active ? AppColor.accent.opacity(0.17) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(url.path)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

extension LibraryStore {
    func diskName(_ url: URL) -> String {
        if let name = libraries.first(where: { $0.volumeURL == url })?.volumeName, !name.isEmpty, name != "/" { return name }
        return url.path == "/" ? String(localized: "启动磁盘") : url.lastPathComponent
    }
}

private struct DiskWorkspace: View {
    @Bindable var store: LibraryStore
    let root: URL
    let rows: [DiskCandidate]
    @State private var goal = "100"
    @State private var selection: [URL: FileFingerprint] = [:]
    @State private var selectionChanged = false
    private var cap: DiskCapacity? { store.diskCapacities[root] }
    private var gap: Int64? {
        guard let free = cap?.available, let input = Int64(goal), input > 0, input <= Int64.max / 1_000_000_000 else { return nil }
        let target = input * 1_000_000_000
        guard target <= (cap?.total ?? Int64.max) else { return nil }
        return max(0, target - free)
    }
    var body: some View {
        let available = rows.filter { $0.exclusion == nil }
        let chosen = available.filter { selection[$0.id] == $0.item.fingerprint }
        let dependencies = store.viewingDiskDependencies
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(store.diskName(root)).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Picker("总览", selection: $store.viewingDiskDependencies) {
                    Text("按盘腾空间").tag(false)
                    Text("依赖关系").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if let cap, let free = cap.available {
                HStack {
                    Text(String(format: String(localized: "可用 %@"), FormatHelpers.bytes(free))).font(.headline)
                    if let total = cap.total { Text(verbatim: "/ " + FormatHelpers.bytes(total)).foregroundStyle(AppColor.secondaryText) }
                    Spacer()
                    Text(String(format: String(localized: "候选缓存 %@"), FormatHelpers.bytes(available.reduce(0) { $0 + $1.item.allocatedSize })))
                }.font(.callout).monospacedDigit()
                if let value = cap.usage { CapacityMeter(used: value, highlight: true) }
            }
            if dependencies {
                DiskDependencies(store: store, root: root)
            } else if cap == nil {
                Spacer()
                ProgressView("正在读取卷容量…").frame(maxWidth: .infinity)
                Spacer()
            } else if cap?.available == nil {
                ContentUnavailableView {
                    Label("离线或无法读取", systemImage: "externaldrive.badge.questionmark")
                } actions: {
                    Button("查看依赖关系") { store.viewingDiskDependencies = true }
                }
            } else {
                goalBar(available)
                HStack {
                    Text("本盘缓存").font(.headline)
                    Spacer()
                    if selectionChanged { Text("已取消失效勾选").font(.caption).foregroundStyle(AppColor.warning) }
                    Button(chosen.isEmpty ? String(localized: "全选可选项") : String(localized: "取消勾选")) {
                        selection = chosen.isEmpty ? Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0.item.fingerprint) }) : [:]
                        selectionChanged = false
                    }.buttonStyle(.borderless).disabled(available.isEmpty || store.isBatchSelectionLocked)
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if rows.isEmpty { Text("暂无达到门槛的候选").foregroundStyle(AppColor.secondaryText).padding() }
                        ForEach(rows) { row in
                            Rectangle().fill(AppColor.border).frame(height: 1)
                            candidate(row)
                        }
                    }
                }
                .onChange(of: chosen.map(\.id)) { _, ids in
                    if ids.count < selection.count {
                        selection = selection.filter { ids.contains($0.key) }
                        selectionChanged = true
                    }
                }
                Rectangle().fill(AppColor.border).frame(height: 1)
                actions(chosen)
            }
        }
        .padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .compatibleGlassEffect(in: RoundedRectangle(cornerRadius: 20), fallbackColor: AppColor.workspace)
        .onChange(of: cap?.uuid) { old, new in if old != new { selection = [:] } }
    }

    private func goalBar(_ available: [DiskCandidate]) -> some View {
        HStack(spacing: 9) {
            Text("目标可用")
            TextField("GB", text: $goal).frame(width: 64).multilineTextAlignment(.trailing).accessibilityLabel("目标可用 GB")
            Text(verbatim: "GB")
            if let gap {
                Text(gap == 0 ? String(localized: "目标已达成") : String(format: String(localized: "还差 %@"), FormatHelpers.bytes(gap)))
            } else { Text("超出容量范围").foregroundStyle(AppColor.warning) }
            Spacer()
            Button("推荐组合") {
                let ids = DiskCandidate.recommend(available, gap: gap ?? 0)
                selection = Dictionary(uniqueKeysWithValues: available.filter { ids.contains($0.id) }.map { ($0.id, $0.item.fingerprint) })
                selectionChanged = false
            }
            .buttonStyle(QueueActionButtonStyle())
            .disabled((gap ?? 0) == 0 || !available.contains { !$0.media && $0.score > 0 } || store.isBatchSelectionLocked)
        }
        .font(.callout).padding(12).background(AppColor.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func candidate(_ row: DiskCandidate) -> some View {
        HStack(spacing: 12) {
            if row.exclusion == nil {
                let picked = selection[row.id] == row.item.fingerprint
                Button {
                    selection[row.id] = picked ? nil : row.item.fingerprint
                } label: {
                    Image(systemName: picked ? "checkmark.square.fill" : "square")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(picked ? AppColor.accent : AppColor.secondaryText)
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(store.isBatchSelectionLocked)
                .accessibilityLabel([row.name, row.item.eventName, row.item.category.chineseName].compactMap { $0 }.joined(separator: " · "))
                .accessibilityAddTraits(picked ? .isSelected : [])
            } else {
                Image(systemName: "lock.fill").foregroundStyle(AppColor.secondaryText).frame(width: 24)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(verbatim: [row.item.eventName, row.item.category.chineseName].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(AppColor.secondaryText).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Text(row.reason).foregroundStyle(row.exclusion == nil ? AppColor.secondaryText : AppColor.warning).font(.callout)
            Text(FormatHelpers.bytes(row.item.allocatedSize)).monospacedDigit().font(.headline)
            if let record = store.libraries.first(where: { $0.id == row.recordID }) {
                Button { store.openLibraryDetails(record) } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.borderless).accessibilityLabel("资源库详情")
            }
        }.padding(.vertical, 11).help(row.item.url.path)
    }

    private func actions(_ chosen: [DiskCandidate]) -> some View {
        let range = SpaceRange(chosen.map(\.item))
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(String(format: String(localized: "已选 %@ 项 · %@"), String(chosen.count), FormatHelpers.bytes(range.bytes)))
                    .font(.headline).monospacedDigit()
                if !chosen.isEmpty {
                    if let lower = range.minimum, let upper = range.maximum {
                        Text(String(format: String(localized: "清空后预计回收 %@–%@"), FormatHelpers.bytes(lower), FormatHelpers.bytes(upper)))
                        if let gap, upper < gap {
                            Text(String(format: String(localized: "仍差至少 %@"), FormatHelpers.bytes(gap - upper))).foregroundStyle(AppColor.warning)
                        } else if let gap, lower < gap { Text("可能不足").foregroundStyle(AppColor.warning) }
                    } else { Text("仅显示候选体积，实际回收量未知") }
                }
            }.font(.caption).foregroundStyle(AppColor.secondaryText)
            Spacer()
            if store.isCleaning {
                Button("取消清理") { store.cancelCleanup() }
            } else {
                Button {
                    let scope = Dictionary(grouping: chosen, by: \.recordID).mapValues { Set($0.map(\.id)) }
                    store.requestBatchClean(scope: scope, goalGap: gap)
                } label: {
                    Text(store.isPreflighting ? String(localized: "正在检查…") : String(localized: "检查所选"))
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .foregroundStyle(AppColor.onAccent)
                        .background(AppColor.accent, in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                }
                .disabled(chosen.isEmpty || store.isBatchSelectionLocked)
                .buttonStyle(.plain)
                .opacity(chosen.isEmpty || store.isBatchSelectionLocked ? 0.58 : 1)
            }
        }
    }
}

private struct DiskDependencies: View {
    let store: LibraryStore
    let root: URL
    @State private var backups: FinalCutBackupsSummary?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text("已识别的依赖").font(.headline)
                ForEach(store.libraries.filter { $0.relatedVolumes.contains(root) }) { record in
                    Rectangle().fill(AppColor.border).frame(height: 1)
                    Button { store.openLibraryDetails(record) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.displayName).font(.headline)
                                Text(dependencyText(record)).font(.callout).foregroundStyle(AppColor.secondaryText)
                            }
                            Spacer()
                            if let date = record.lastScanned {
                                Text(date, style: .date).font(.caption).foregroundStyle(AppColor.secondaryText)
                            }
                            Image(systemName: "chevron.right")
                        }.padding(.vertical, 6).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(record.url.path)
                }
                ForEach(store.possibleOrphanCaches.filter { VolumeMetadata.derived(fromPath: $0.url.path).volumeURL == root }) { item in
                    Rectangle().fill(AppColor.border).frame(height: 1)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Label(item.url.lastPathComponent, systemImage: "folder.badge.questionmark")
                        Text("待核对缓存")
                        if let size = item.allocatedBytes { Text(FormatHelpers.bytes(size)) }
                    }.buttonStyle(.borderless).help(item.url.path)
                }
                if let backups, backups.totalBackupCount > 0 {
                    Rectangle().fill(AppColor.border).frame(height: 1)
                    Button { NSWorkspace.shared.open(backups.backupsRoot) } label: {
                        Label("Final Cut Pro 备份", systemImage: "clock.arrow.circlepath")
                        Text(FormatHelpers.bytes(backups.totalAllocatedSize))
                    }.buttonStyle(.borderless)
                }
            }
        }
        .task(id: root) {
            if VolumeMetadata.derived(fromPath: NSHomeDirectory()).volumeURL == root {
                backups = await FinalCutBackupsAudit.audit()
            }
        }
    }
    private func dependencyText(_ record: LibraryRecord) -> String {
        var parts = [String]()
        if record.volumeURL == root { parts.append(String(localized: "资源库")) }
        if record.inventory.externalRoot == root { parts.append(String(localized: "外置缓存")) }
        if let count = record.inventory.origins[root] {
            parts.append(String(format: String(localized: "%@ 条原片链接"), String(count)))
        }
        let items = record.displaySnapshot?.cacheItems.filter { record.inventory.items[$0.url]?.volume == root } ?? []
        parts.append(contentsOf: Set(items.map(\.category.chineseName)).sorted())
        return parts.joined(separator: " · ")
    }
}

private struct CapacityMeter: View {
    let used: Double
    let highlight: Bool
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColor.border)
                Capsule().fill(highlight ? AppColor.accent : AppColor.secondaryText)
                    .frame(width: max(0, proxy.size.width * used))
            }
        }.frame(height: 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已用比例")
        .accessibilityValue(used.formatted(.percent.precision(.fractionLength(0))))
    }
}
