// [INPUT]: 扫描队列、资源库记录、增量缓存和扫描进度。
// [OUTPUT]: 扫描结果、状态复位与延后到扫描结束的归档确认。
// [POS]: App 扫描调度与状态提交。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import AppKit

// MARK: - 扫描队列与执行

extension LibraryStore {
    func observeEditingActivity() {
        guard editingObserver == nil else { return }
        updateEditingActivity()
        editingObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateEditingActivity() }
        }
    }

    private func updateEditingActivity() {
        let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() ?? ""
        editingActive = id.hasPrefix("com.apple.finalcut") || id.hasPrefix("com.apple.motion") || id.hasPrefix("com.apple.compressor")
        scanQueue.editingActive = editingActive
        for record in libraries { record.scanControl?.conserveIO = editingActive }
        if !editingActive { drainScanQueue() }
    }

    func scan(_ record: LibraryRecord, preserveLastCleanup: Bool = false, force: Bool = true) {
        guard !record.isScanning else { return }
        if record.previousSnapshot == nil, !force, !record.isQueued, selectedID == record.id {
            let split = lowValueCacheSplitEnabled
            Task { [weak record, scanCache] in
                guard let record, let preview = await scanCache.preview(libraryURL: record.url, split: split),
                      record.previousSnapshot == nil, record.isQueued || record.isScanning else { return }
                record.previousSnapshot = preview
            }
        }
        scanQueue.enqueue(record, preserveLastCleanup: preserveLastCleanup, force: force)
        drainScanQueue()
    }

    func drainScanQueue() {
        while let request = scanQueue.takeNext(preferredID: selectedID) {
            startScan(request)
        }
    }

    private func startScan(_ request: ScanRequest) {
        let record = request.record
        record.eventRefreshTask?.cancel()
        record.liveEvents = nil
        record.eventRefreshPending = false
        let watchID = UUID()
        record.eventWatchID = watchID
        record.isQueued = false
        let control = ScanControl()
        control.conserveIO = editingActive
        record.scanControl = control
        record.isScanning = true
        record.usedCachedScan = false
        record.scanProgress = ScanProgress(files: 0, directories: 0, allocatedBytes: 0)
        record.scanPartialResults = nil
        record.scanError = nil
        if !request.preserveLastCleanup {
            record.lastCleanup = nil
            record.failedCleanupPlan = nil
            record.failedCleanupRunID = nil
            record.cleanupError = nil
            record.preflightFailure = nil
            record.blockedRequest = nil
        }
        record.inspectorReport = nil
        let last = record.displaySnapshot
        let moved = Set(request.preserveLastCleanup ? (record.lastCleanup?.movedToTrash ?? []) : [])
        let movedItems = last?.cacheItems.filter { moved.contains($0.url) } ?? []
        let split = lowValueCacheSplitEnabled
        Task { [weak self, weak record] in
            guard let self, let record else { return }
            // 防止 App Nap 节流长扫描（笔记本合盖场景下吞吐会莫名劣化）
            let scanActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: String(localized: "FCP Cleaner 扫描资源库")
            )
            defer { ProcessInfo.processInfo.endActivity(scanActivity) }
            var openConfirmation = false
            do {
                var result: LibraryScanResult
                var scannedFresh = false
                var checkpoint: FSEventsCheckpoint?
                let url = record.url
                let expectedVolume = record.volumeID
                let missing = record.unavailableVolumes
                let required = record.expectedVolumes
                let verified = await Task.detached(priority: .utility) {
                    missing.allSatisfy { root in
                        guard let expected = required[root] else { return false }
                        return DiskCapacity.read(root).uuid == expected
                    }
                }.value
                if !verified && record.reconnectSelection { record.reconnectSelection = false }
                if !verified, missing.contains(record.volumeURL) || missing.contains(where: { record.inventory.origins[$0] == nil && required[$0] != nil }) {
                    throw CleanupError.volumeOffline(url)
                }
                if let expectedVolume {
                    let liveID = await Task.detached(priority: .utility) {
                        (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
                    }.value
                    guard liveID == expectedVolume else { throw CleanupError.volumeOffline(url) }
                }
                if !request.force,
                    let live = await scanCache.loadWithLiveEvents(
                        libraryURL: record.url, control: control, lowValueCacheEnabled: lowValueCacheSplitEnabled,
                        onChange: { [weak self, weak record] in
                            Task { @MainActor [weak self, weak record] in
                                guard let self, let record, !control.isCancelled else { return }
                                self.liveCacheChanged(record, watchID: watchID)
                            }
                        })
                {
                    if control.isCancelled { throw CancellationError() }
                    result = live.result
                    record.liveEvents = live.lease
                    record.usedCachedScan = true
                } else if !request.force,
                    let cached = await scanCache.loadIfCurrent(
                        libraryURL: record.url, control: control, lowValueCacheEnabled: split, editing: editingActive)
                {
                    if control.isCancelled { throw CancellationError() }
                    result = cached
                    record.usedCachedScan = true
                } else {
                    let checkpointURL = record.url
                    checkpoint = await Task.detached(priority: .utility) {
                        FSEventsCheckpoint.capture(libraryURL: checkpointURL)
                    }.value
                    let progressCoalescer = ScanProgressCoalescer<ScanProgress>()

                    let partialCoalescer = ScanProgressCoalescer<ScanPartialResults>()
                    let scanner = editingActive ? LibraryScanner(maximumConcurrentFingerprints: 1) : LibraryScanner()
                    result = try await scanner.scan(
                        libraryURL: record.url,
                        control: control,
                        onProgress: { [weak record] progress in
                            if let merged = progressCoalescer.consume(progress) {
                                Task { @MainActor [weak record] in
                                    guard let record, record.isScanning, record.scanControl === control, !control.isCancelled else {
                                        return
                                    }
                                    record.scanProgress = merged
                                }
                            }
                        },
                        onPartialResults: { [weak record] partial in
                            if let merged = partialCoalescer.consume(
                                partial, force: partial.completedDirectories == partial.totalDirectories)
                            {
                                Task { @MainActor [weak record] in
                                    record?.acceptPartialResults(merged, control: control)
                                }
                            }
                        },
                        lowValueCacheEnabled: lowValueCacheSplitEnabled
                    )
                    scannedFresh = true
                }
                guard !control.isCancelled else { throw CancellationError() }
                // 原片可能在库的 FSEvents 范围之外，复用指纹不能复用离线结论。
                if !scannedFresh, (result.externalOriginalMedia?.externalSymlinkCount ?? 0) > 0
                    || result.externalOriginalMedia?.incomplete == true {
                    let events = result.coreDataSnapshots.filter { $0.url.lastPathComponent == FCPStructureRules.eventDatabaseName }
                        .map { $0.url.deletingLastPathComponent() }
                    result.externalOriginalMedia = await Task.detached(priority: .utility) {
                        OriginalMediaLinkAudit.audit(libraryURL: url, eventURLs: events)
                    }.value
                }
                let inventory = await Task.detached(priority: .utility) { [result] in StorageInventory.read(result) }.value
                guard !control.isCancelled else { throw CancellationError() }
                if verified { record.unavailableVolumes.removeAll() }
                record.inventory = inventory
                if !record.unavailableVolumes.isEmpty {
                    for root in missing where record.expectedVolumes[root] != nil && record.expectedVolumes[root] == inventory.dependencies[root] {
                        record.unavailableVolumes.remove(root)
                    }
                }
                record.scanResult = result
                record.pendingFreedSize = 0
                reconcileSharedCaches()
                if record.unavailableVolumes.isEmpty {
                    let scope = record.volumeID.map { libraryVolume in
                        ([libraryVolume] + Set(inventory.dependencies.values).subtracting([libraryVolume]).sorted()).joined(separator: "/")
                    }
                    record.growth = await GrowthHistory.shared.record(result, volumeID: scope,
                        split: split, moved: movedItems)
                }
                // 实时监听独立交接，回放等待不占用扫描槽，也不阻塞已完成的结果。
                if record.liveEvents == nil {
                    Task { [weak self, weak record, checkpoint] in
                        let current: FSEventsCheckpoint?
                        if let checkpoint { current = checkpoint }
                        else {
                            current = await Task.detached(priority: .utility) {
                                FSEventsCheckpoint.capture(libraryURL: url)
                            }.value
                        }
                        guard let current, record?.eventWatchID == watchID, !control.isCancelled else { return }
                        let lease = await FSEventsLiveLease.open(checkpoint: current, libraryURL: url) { [weak self, weak record] in
                            Task { @MainActor in
                                guard let self, let record, !control.isCancelled else { return }
                                self.liveCacheChanged(record, watchID: watchID)
                            }
                        }
                        guard record?.eventWatchID == watchID, !control.isCancelled else { return }
                        record?.liveEvents = lease
                    }
                }
                guard !control.isCancelled else { throw CancellationError() }
                record.lastScanned = Date()
                record.lastKnownTotalSize = record.scanResult?.totalAllocatedSize
                record.lastKnownCleanableSize = record.cleanableDisplaySize
                // stat 可能落在网络卷上，绝不放主线程；结果只在下一帧呈现，无一致性风险。
                let activityURL = record.url
                record.lastActivity = await Task.detached(priority: .utility) {
                    LibraryRecord.activityDate(for: activityURL)
                }.value
                record.lastAccessibleAt = Date()
                // Persisting the cache costs a second traversal plus an atomic write, so it
                // must never sit between a finished scan and the UI showing its result.
                if scannedFresh {
                    let scanCache = scanCache
                    let freshResult = result
                    let freshCheckpoint = checkpoint
                    Task { await scanCache.save(freshResult, checkpoint: freshCheckpoint, lowValueCacheEnabled: split) }
                }
                LibrarySizeTrend.record(
                    libraryURL: record.url,
                    totalAllocatedSize: result.totalAllocatedSize,
                    cleanableSize: result.confirmedCleanableSize
                )
                let renderBytes = result.cacheItems.filter { $0.category == .renderFiles }.reduce(Int64(0)) { $0 + $1.allocatedSize }
                let proxyBytes = result.cacheItems.filter { $0.category == .proxyMedia }.reduce(Int64(0)) { $0 + $1.allocatedSize }
                let optimizedBytes = result.cacheItems.filter { $0.category == .optimizedMedia }.reduce(Int64(0)) {
                    $0 + $1.allocatedSize
                }
                WorkflowSnapshotBridge.upsert(
                    WorkflowLibrarySnapshot(
                        libraryPath: record.url.standardizedFileURL.path,
                        totalAllocatedSize: result.totalAllocatedSize,
                        cleanableSize: record.cleanableDisplaySize,
                        renderBytes: renderBytes,
                        proxyBytes: proxyBytes,
                        optimizedBytes: optimizedBytes,
                        externalSymlinkCount: result.externalOriginalMedia?.externalSymlinkCount ?? 0,
                        brokenSymlinkCount: result.externalOriginalMedia?.brokenSymlinkCount ?? 0,
                        lastScannedAt: record.lastScanned
                    )
                )
                saveRecents()
                if request.preserveLastCleanup, record.lastCleanup != nil {
                    record.cleanupAfterSize = record.scanResult?.totalAllocatedSize
                }
                record.pendingFreedSize = 0
                // v5.0 4.2：Workflow Extension「归档就绪」——扫描完成后进入
                // 确认弹窗（Event 预选不适用，全库预检，绝不绕过预检）。
                if pendingArchiveIntent == record.url {
                    pendingArchiveIntent = nil
                    openConfirmation = true
                }
            } catch is CancellationError {
                record.scanError = nil
            } catch {
                if case CleanupError.permissionDenied = error { record.preflightFailure = .known(.permissionDenied(record.url)) }
                record.scanError = error.localizedDescription
                record.scanResult = nil
                record.pendingFreedSize = 0
                // 扫描失败时清掉未消费的归档意图（P0-4 失败路径）。
                if pendingArchiveIntent == record.url {
                    pendingArchiveIntent = nil
                }
            }
            record.isScanning = false
            if record.eventRefreshPending { record.scanResult = nil }
            record.scanPartialResults = nil
            record.scanControl = nil
            scanQueue.finish(record)
            if record.rescanAfterCancellation || split != lowValueCacheSplitEnabled {
                record.rescanAfterCancellation = false
                if libraries.contains(where: { $0 === record }) { scan(record, force: true) }
            }
            if record.reconnectSelection && !record.isScanning && !record.isQueued && record.scanResult != nil {
                if record.unavailableVolumes.isEmpty && canCleanRecord(record) && !isLibraryIgnored(record) {
                    batchSelectedIDs.insert(record.id)
                }
                record.reconnectSelection = false
            }
            evaluateLowSpace()
            reconcileFilteredLibraries()
            drainScanQueue()
            if openConfirmation && !control.isCancelled { requestClean(record) }
        }
    }

    func cancelScan(_ record: LibraryRecord) {
        if scanQueue.removePending(record) {
            reconcileFilteredLibraries()
            return
        }
        record.scanControl?.cancel()
    }

    func inspect(_ record: LibraryRecord) {
        guard let scanResult = record.scanResult, !record.isInspecting else { return }
        record.isInspecting = true
        Task { [weak record] in
            guard let record else { return }
            do {
                record.inspectorReport = try await LibraryInspector().inspect(scanResult: scanResult)
            } catch is CancellationError {
                record.inspectorReport = nil
            } catch {
                record.scanError = error.localizedDescription
            }
            record.isInspecting = false
        }
    }
}
