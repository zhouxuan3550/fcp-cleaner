// [INPUT]: LibraryStore 的实时缓存、通知与磁盘监控状态。
// [OUTPUT]: 缓存失效调度、磁盘诊断和按序展示的清理通知。
// [POS]: App 运行期状态协作；不参与清理候选的安全判定。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import Foundation
import UniformTypeIdentifiers

// MARK: - 实时缓存失效、低空间监控、定时检查、通知与卷热插拔

extension LibraryStore {
    func liveCacheChanged(_ record: LibraryRecord, watchID: UUID) {
        guard libraries.contains(where: { $0.id == record.id }), record.acceptLiveCacheChange(watchID: watchID) else { return }
        record.eventRefreshTask?.cancel()
        record.eventRefreshTask = Task { [weak self, weak record] in
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled {
                guard let self, let record, record.eventWatchID == watchID,
                    self.libraries.contains(where: { $0.id == record.id })
                else { return }
                if !record.isScanning && !self.isCleaning && !self.isBatchCleaning && !self.isPreflighting {
                    guard record.eventRefreshPending else { return }
                    record.eventRefreshPending = false
                    self.scan(record, force: true)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// 卷容量探测全部在后台执行——网络卷上这类调用可能阻塞数秒，绝不能上主线程。
    func evaluateLowSpace() {
        if isEvaluatingLowSpace {
            needsLowSpaceReevaluation = true
            return
        }
        isEvaluatingLowSpace = true
        let threshold = Int64(lowSpaceWarningGB) * 1_024 * 1_024 * 1_024
        let volumeURLs = Array(storageVolumes)

        let nameByVolume = Dictionary(uniqueKeysWithValues: volumeURLs.map { ($0, diskName($0)) })

        let cleanableByVolume = volumeTotals()
        Task { [weak self] in
            let capacities = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: volumeURLs.map { ($0, DiskCapacity.read($0)) })
            }.value
            let lowSpaces = capacities.compactMap { (root, capacity) -> (volumeURL: URL, availableSize: Int64)? in
                guard let free = capacity.available, free < threshold else { return nil }
                return (root, free)
            }
            guard let self else { return }
            diskCapacities = capacities
            isEvaluatingLowSpace = false
            applyLowSpaceResults(
                lowSpaces,
                nameByVolume: nameByVolume,
                cleanableByVolume: cleanableByVolume
            )
            if needsLowSpaceReevaluation {
                needsLowSpaceReevaluation = false
                evaluateLowSpace()
            }
        }
    }

    private func applyLowSpaceResults(
        _ lowSpaces: [(volumeURL: URL, availableSize: Int64)],
        nameByVolume: [URL: String],
        cleanableByVolume: [URL: Int64]
    ) {
        var warnings: [DiskSpaceWarning] = []
        for item in lowSpaces {
            let name = nameByVolume[item.volumeURL] ?? item.volumeURL.lastPathComponent
            let cleanable = cleanableByVolume[item.volumeURL] ?? 0
            warnings.append(
                DiskSpaceWarning(
                    volumeURL: item.volumeURL,
                    name: name,
                    availableSize: item.availableSize,
                    cleanableSize: cleanable
                ))

            let lastNotification = lastLowSpaceNotification[item.volumeURL] ?? .distantPast
            if cleanable >= Self.minimumCleanableSize, Date().timeIntervalSince(lastNotification) > 86_400 {
                NotificationController.shared.lowSpace(
                    volumeName: name,
                    availableSize: item.availableSize,
                    cleanableSize: cleanable,
                    enabled: notificationsEnabled
                )
                lastLowSpaceNotification[item.volumeURL] = Date()
            }
        }
        lowSpaceWarnings = warnings.sorted { $0.availableSize < $1.availableSize }
    }

    /// 孤儿隔离舱感知：启动后与低空间评估同节奏轮询（15 分钟一次，够快又不打扰）。
    func startOrphanVaultMonitoring() {
        guard orphanVaultCheckTask == nil else { return }
        orphanVaultCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshOrphanedVaultEntries()
                do {
                    try await Task.sleep(for: .seconds(900))
                } catch {
                    return
                }
            }
        }
    }

    /// 立即重查孤儿批次（后台检查废纸篓文件是否还在）。isBusy 时跳过——
    /// 原位还原 / 清空进行中，本轮结果不可信。
    func refreshOrphanedVaultEntries() async {
        guard !cleanupHistory.isBusy else { return }
        orphanedVaultEntries = await cleanupHistory.orphanedVaultEntries()
    }

    /// 用户确认后的释放动作：删克隆、解除关联、立即重查并按释放量给一条通知。
    func releaseOrphanedVaults(_ confirmed: [CleanupHistoryEntry]? = nil) async {
        let orphans = confirmed ?? orphanedVaultEntries
        guard !orphans.isEmpty, !cleanupHistory.isBusy else { return }
        let freed = await cleanupHistory.releaseOrphanedVaults(orphans)
        await refreshOrphanedVaultEntries()
        let remaining = Set(cleanupHistory.entries.compactMap(\.vaultID))
        let failed = orphans.filter { $0.vaultID.map(remaining.contains) ?? true }.count
        let title = failed > 0 ? String(localized: "隔离舱未全部释放") : String(localized: "已释放隔离舱")
        showCleanupNotice(
            CleanupNotice(
                title: title, libraryCount: orphans.count - failed, freedSize: freed, cleanedItemCount: 0,
                categories: [], errorCount: failed,
                errorMessage: failed > 0 ? String(localized: "请检查原磁盘和访问权限后重试。") : nil,
                customSummary: String(
                    format: String(localized: "已清退克隆，估算大小 %@，未完成 %@ 批"),
                    FormatHelpers.bytes(freed), String(failed))
            ))

    }

    func startSpaceMonitoring() {
        guard spaceMonitorTask == nil else { return }
        spaceMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(900))
                guard !Task.isCancelled, let self else { return }
                evaluateLowSpace()

                let now = Date()
                for warning in lowSpaceWarnings {
                    let lastScan = lastAutomaticLowSpaceScan[warning.volumeURL] ?? .distantPast
                    guard now.timeIntervalSince(lastScan) >= 6 * 60 * 60 else { continue }
                    lastAutomaticLowSpaceScan[warning.volumeURL] = now
                    for record in libraries where record.relatedVolumes.contains(warning.volumeURL) {
                        scan(record, force: false)
                    }
                }
            }
        }
    }

    /// 仪表盘：各卷压力（可用容量 + 可清理合计）。探测全部后台执行。
    struct VolumePressure: Identifiable {
        let id: URL
        let name: String
        let available: Int64?
        let cleanable: Int64
    }

    func volumePressures() async -> [VolumePressure] {
        let totals = volumeTotals()
        let roots = storageVolumes
        let caps = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: roots.map { ($0, DiskCapacity.read($0)) })
        }.value
        diskCapacities = caps
        return caps.map { url, capacity in
            VolumePressure(id: url, name: url.lastPathComponent, available: capacity.available,
                cleanable: totals[url] ?? 0)
        }.sorted { ($0.available ?? .max) < ($1.available ?? .max) }
    }

    /// 仪表盘：最近 7 天移入废纸篓总量（来自清理历史内存态）。
    var weeklyTrashedSize: Int64 {
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        return cleanupHistory.entries
            .filter { $0.date >= cutoff }
            .reduce(Int64(0)) { $0 + $1.freedSize }
    }

    /// 仪表盘：现在最值得清理的候选。
    /// 推荐分 = 可清理体积 × 久未使用 × 卷压力（可用越少权重越高）；
    /// 纯排序启发式——只为把最值得看的排前面，绝不代表任何自动清理。
    func topCleanupCandidates(pressures: [VolumePressure]) -> [LibraryRecord] {
        let availableByVolume = Dictionary(
            uniqueKeysWithValues: pressures.compactMap { pressure in
                pressure.available.map { (pressure.id, $0) }
            }
        )
        return
            waitingLibraries
            .filter { $0.scanResult != nil }
            .sorted { rank($0, availableByVolume: availableByVolume) > rank($1, availableByVolume: availableByVolume) }
            .prefix(3)
            .map(\.self)
    }

    private func rank(_ record: LibraryRecord, availableByVolume: [URL: Int64]) -> Double {
        let size = Double(effectiveCleanableSize(for: record))

        let ageDays = record.lastActivity.map { Date().timeIntervalSince($0) / 86_400 } ?? 90
        let recency = 0.5 + min(max(ageDays, 0) / 30, 3)  // 未用越久权重越高，封顶 3.5
        let pressure =
            record.relatedVolumes.compactMap { availableByVolume[$0] }.min().map {
                1 + max(0, 1 - Double($0) / 20_000_000_000)  // 可用 <20GB 时逐步加权，封顶 2
            } ?? 1
        return size * recency * pressure
    }

    /// 定时检查：自动发现 + 全库增量扫描 + 完成通知。
    /// 产品红线：本路径绝不创建清理计划、绝不调用 CleanupEngine。
    func runScheduledCheck() async {
        discoverLibraries()

        let deadline = Date().addingTimeInterval(900)
        while isDiscovering || pendingMergeCount > 0, Date() < deadline {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
        }
        for record in libraries where !isLibraryIgnored(record) {
            scan(record, force: false)
        }
        // 等待扫描队列静默（上限 15 分钟），扫描本身已在后台并发执行
        while scanQueue.isPending, Date() < deadline {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
        }
        guard !Task.isCancelled else { return }
        evaluateLowSpace()

        let cleanableRecords = libraries.filter {
            !isLibraryIgnored($0) && effectiveCleanableSize(for: $0) >= Self.minimumCleanableSize
        }

        let total = totalCleanableSize
        NotificationController.shared.scheduledCheckFinished(
            cleanableSize: total,
            libraryCount: cleanableRecords.count,
            enabled: notificationsEnabled
        )
    }

    func dismissCleanupNotice() {
        noticeDismissalTask?.cancel()
        cleanupNotice = pendingCleanupNotices.isEmpty ? nil : pendingCleanupNotices.removeFirst()
        if let notice = cleanupNotice { scheduleNoticeDismissal(notice) }
    }

    func showCleanupNotice(_ notice: CleanupNotice) {
        guard cleanupNotice == nil else {
            pendingCleanupNotices.append(notice)
            return
        }
        cleanupNotice = notice
        scheduleNoticeDismissal(notice)
    }

    private func scheduleNoticeDismissal(_ notice: CleanupNotice) {
        noticeDismissalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, self?.cleanupNotice?.id == notice.id else { return }
            self?.dismissCleanupNotice()
        }
    }

    /// 悬停通知时暂停自动消失；移开后重新计时，避免撤销入口过早消失。
    func setCleanupNoticeHoverPaused(_ paused: Bool) {
        if paused {
            noticeDismissalTask?.cancel()
        } else if let notice = cleanupNotice {
            scheduleNoticeDismissal(notice)
        }
    }

    func diagnoseVolumeAccess(_ record: LibraryRecord, path: URL? = nil) {
        guard !record.isDiagnosingVolume else { return }
        record.isDiagnosingVolume = true
        let url = path ?? record.url
        Task { [weak record] in
            let report = await Task.detached(priority: .utility) {
                Self.probeVolumeAccess(url)
            }.value
            guard let record else { return }
            record.accessReport = report
            if report.mounted { record.lastAccessibleAt = Date() }
            record.isDiagnosingVolume = false
        }
    }

    nonisolated private static func probeVolumeAccess(_ url: URL) -> VolumeAccessReport {
        var isDirectory: ObjCBool = false
        let mounted = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let writable = mounted && FileManager.default.isWritableFile(atPath: url.path)

        let volumeName = try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName
        return VolumeAccessReport(
            libraryURL: url,
            volumeName: volumeName,
            mounted: mounted,
            writable: writable,
            checkedAt: Date()
        )
    }

    /// 外置卷重新挂载：库内该卷资源库入队增量扫描（有效缓存直接复用），
    /// 工作目录所在卷重连后重新发现一次。判断本身是纯路径匹配，无主线程 I/O。
    func handleVolumeMount(volumeURL: URL) {
        // 上次清空若在改名途中被打断，磁盘回线后继续收尾（日志读写全部在后台）。
        Task { await cleanupHistory.recoverPendingPurge() }
        reconcileInterruptedCleanup()

        let volumePath = volumeURL.standardizedFileURL.path
        let affected = libraries.filter {
            VolumeMountRules.residesOnVolume(recordPath: $0.url.path, volumePath: volumePath)
                || $0.relatedVolumes.contains(where: { $0.path == volumePath })
                || $0.unavailableVolumes.contains(where: { $0.path == volumePath })
        }

        let workDirsOnVolume = workDirectories.contains {
            VolumeMountRules.residesOnVolume(recordPath: $0.path, volumePath: volumePath)
        }
        guard !affected.isEmpty || workDirsOnVolume else { return }
        for record in affected where !isLibraryIgnored(record) {
            let root = URL(fileURLWithPath: volumePath, isDirectory: true)
            let dependency = record.volumeURL.path != volumePath
            record.accessReport = nil
            if let expected = record.expectedVolumes[root] ?? record.inventory.dependencies[root] {
                record.expectedVolumes[root] = expected
            }
            if record.isScanning {
                record.rescanAfterCancellation = true
                record.scanControl?.cancel()
            } else { scan(record, force: dependency) }
        }
        if workDirsOnVolume {
            discoverLibraries()
        }
    }

    /// 外置卷卸载：保留记录与 lastKnownCleanableSize 兜底显示；取消排队/运行中的扫描，
    /// 避免离线扫描产生"卷已离线"噪声错误；诊断状态联动标为已断开。
    func handleVolumeUnmount(volumeURL: URL) {
        reconcileInterruptedCleanup()
        let volumePath = volumeURL.standardizedFileURL.path
        let affected = libraries.filter {
            VolumeMountRules.residesOnVolume(recordPath: $0.url.path, volumePath: volumePath)
                || $0.relatedVolumes.contains(where: { $0.path == volumePath })
                || $0.unavailableVolumes.contains(where: { $0.path == volumePath })
        }
        guard !affected.isEmpty else { return }
        for record in affected {
            scanQueue.removePending(record)
            record.scanControl?.cancel()
            record.liveEvents = nil
            record.eventRefreshTask?.cancel()
            record.eventWatchID = UUID()
            record.eventRefreshPending = false
            let root = URL(fileURLWithPath: volumePath, isDirectory: true)
            record.unavailableVolumes.insert(root)
            let isLibrary = VolumeMountRules.residesOnVolume(recordPath: record.url.path, volumePath: volumePath)
            if let expected = isLibrary ? record.volumeID : record.inventory.dependencies[root] {
                record.expectedVolumes[root] = expected
            }
            record.reconnectSelection = batchSelectedIDs.remove(record.id) != nil || record.reconnectSelection
            if !isLibrary && record.inventory.origins[root] != nil
                && !record.inventory.items.values.contains(where: { $0.volume == root }) {
                // 仅素材盘离线仍可清理独立的渲染文件。代理和优化媒体立即受保护。
                continue
            }
            // 重连后须先匹配卷身份，旧确认与勾选不可直接用于新盘。
            record.scanResult = nil
            record.accessReport = VolumeAccessReport(
                libraryURL: record.url,
                volumeName: record.volumeName,
                mounted: false,
                writable: false,
                checkedAt: Date()
            )
        }
        diskCapacities[volumeURL] = DiskCapacity()
        evaluateLowSpace()
        reconcileFilteredLibraries()
        saveRecents()
    }

    /// Re-mints the security-scoped bookmark by having the user pick the same
    /// package again — the standard remedy after a scope went stale.
    func reauthorizeLibraryAccess(_ record: LibraryRecord, target: URL? = nil) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "重新授权资源库访问")
        panel.prompt = String(localized: "重新授权")
        let external = target.flatMap { path in
            record.inventory.items.keys.first { $0.standardizedFileURL == path.standardizedFileURL && !$0.path.hasPrefix(record.url.path + "/") }
        }
        let wanted = external?.deletingLastPathComponent() ?? record.url
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        if external != nil {
            panel.title = String(localized: "授权原缓存所在目录")
            panel.canChooseFiles = false
            panel.treatsFilePackagesAsDirectories = true
        }
        panel.directoryURL = wanted.deletingLastPathComponent()
        guard panel.runModal() == .OK, let picked = panel.urls.first else { return }
        guard picked.standardizedFileURL == wanted.standardizedFileURL else {
            showCleanupNotice(
                CleanupNotice(
                    title: String(localized: "重新授权未完成"),
                    libraryCount: 1,
                    freedSize: 0,
                    cleanedItemCount: 0,
                    categories: [],
                    errorCount: 1,
                    errorMessage: external != nil ? String(localized: "请选择原缓存所在目录") :
                        String(format: String(localized: "所选的不是原资源库（%@），请重新选择同一个 .fcpbundle"), String(record.displayName))
                ))
            return
        }
        if external != nil {
            scan(record, force: true)
            return
        }
        // 重新签发的书签需要现场创建（磁盘读）：在后台完成。
        Task {
            await bookmarks.save(
                currentRecentsMetadata(),
                replacementURLs: [record.url.standardizedFileURL: picked.standardizedFileURL]
            )
        }
        // 探测涉及多次文件系统调用（网络卷上可能阻塞），面板关闭后交后台执行。
        let url = record.url
        Task { [weak record] in
            let report = await Task.detached(priority: .utility) {
                Self.probeVolumeAccess(url)
            }.value
            guard let record else { return }
            record.accessReport = report
            if report.mounted { record.lastAccessibleAt = Date() }
            scan(record, force: false)
        }
    }
}
