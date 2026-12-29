// [INPUT]: Core 清理执行器、预检和可选快照服务。
// [OUTPUT]: 单库及批量共用的预检、执行与进度回调。
// [POS]: App 与 Core 之间的清理协调层；吞吐记录在执行后更新。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

/// Owns the shared preflight and execution path for single and batch cleanup.
@MainActor
final class CleanupCoordinator {
    let batchSnapshot: @Sendable () async -> LibraryUseSnapshot
    private let check: @Sendable (CleanupPlan) async throws -> Void
    typealias Perform = @Sendable (CleanupPlan, @escaping @Sendable (Int, Int) -> Void) async throws -> CleanupResult
    private let perform: Perform?
    private let prepareSnapshot: @MainActor (CleanupPlan) async -> Date?
    private let prepareVault: @MainActor (CleanupPlan) async -> VaultRecord?
    private let recordThroughput: @MainActor (String?, Int64, Double) -> Void

    init(
        batchSnapshot: @escaping @Sendable () async -> LibraryUseSnapshot = {
            await Task.detached(priority: .userInitiated) { LibraryUseDetector().snapshotActiveProcesses() }.value
        },
        check: @escaping @Sendable (CleanupPlan) async throws -> Void = {
            try await CleanupEngine().preflight(plan: $0, verifyContents: false)
        },
        perform: Perform? = nil,
        prepareSnapshot: @escaping @MainActor (CleanupPlan) async -> Date? = { await APFSSnapshotGuard.prepareSnapshot(for: $0) },
        prepareVault: @escaping @MainActor (CleanupPlan) async -> VaultRecord? = {
            await VaultManager.createVaultSnapshot(for: $0, vaultRoot: VaultManager.vaultRoot(for: $0.libraryURL))
        },
        recordThroughput: @escaping @MainActor (String?, Int64, Double) -> Void = {
            CleanupThroughputStore.record(volumeID: $0, bytes: $1, seconds: $2)
        }
    ) {
        self.batchSnapshot = batchSnapshot
        self.check = check
        self.perform = perform
        self.prepareSnapshot = prepareSnapshot
        self.prepareVault = prepareVault
        self.recordThroughput = recordThroughput
    }

    func preflight(_ plan: CleanupPlan) async throws { try await check(plan) }

    /// 批量预检：传入共享的占用快照时，全部计划只扫一遍宿主进程，逐库判断是纯内存前缀匹配
    /// （131 个库不再各扫一次 FCP 的地址空间）。这只是预检阶段的建议性判断——
    /// 真正执行每个计划前仍由 `execute` 做实时复核。
    func preflight(_ plan: CleanupPlan, useSnapshot: LibraryUseSnapshot?) async throws {
        if let useSnapshot {
            try await CleanupEngine(useSnapshot: useSnapshot)
                .preflight(plan: plan, verifyContents: false)
        } else {
            try await check(plan)
        }
    }

    func execute(
        _ plan: CleanupPlan, volumeID: String?, snapshotEnabled: Bool = false,
        vaultEnabled: Bool = false,
        checkpoint: (@Sendable (URL, TrashedItem?, UUID?) async throws -> Void)? = nil,
        onProgress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> CleanupResult {
        // 快照与隔离舱都必须在移动条目之前创建——它们保护的是「清理动作」本身。
        var snapshotDate: Date?
        if snapshotEnabled { snapshotDate = await prepareSnapshot(plan) }

        var vaultRecord: VaultRecord?
        if vaultEnabled { vaultRecord = await prepareVault(plan) }

        let start = ContinuousClock.now
        var result: CleanupResult
        if let perform {
            result = try await perform(plan, onProgress)
        } else {
            let vaultID = vaultRecord?.id
            result = try await CleanupEngine().executeRecording(plan: plan, onProgress: onProgress) { url, item in
                try await checkpoint?(url, item, vaultID)
            }
        }

        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        result.elapsedSeconds = seconds
        result.snapshotDate = snapshotDate
        result.vaultID = vaultRecord?.id
        recordThroughput(volumeID, result.freedAllocatedSize, seconds)
        return result
    }

    /// 单库和批量共用同一提交顺序。历史或日志写入失败时禁止继续下一库。
    func executeRecorded(
        _ run: CleanupRun, journal: CleanupTransactionJournal, history: CleanupHistoryStore,
        record: LibraryRecord, snapshotEnabled: Bool, vaultEnabled: Bool,
        onProgress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> CleanupResult {
        await history.waitForLoad()
        guard history.canPersist else { throw CleanupError.recoveryWriteFailed }
        let result: CleanupResult
        do {
            result = try await execute(
                run.plan, volumeID: record.volumeID, snapshotEnabled: snapshotEnabled, vaultEnabled: vaultEnabled,
                checkpoint: { url, item, vaultID in
                    try await journal.recordMove(runID: run.id, originalURL: url, item: item, vaultID: vaultID)
                }, onProgress: onProgress)
        } catch {
            history.appendFailure(libraryName: record.displayName, libraryURL: record.url, plan: run.plan, error: error)
            // 执行抛错时没有本轮全部完成的证据，尤其不能因外置卷离线而销账。
            guard await history.persistImmediately() else {
                throw CleanupError.recoveryWriteFailed
            }
            throw error
        }
        history.append(
            libraryName: record.displayName, libraryURL: record.url, plan: run.plan,
            result: result, volumeName: record.volumeName, id: run.id, volumes: run.volumes)
        var saved = await history.persistImmediately()
        if saved && !result.movedToTrash.isEmpty {
            saved = await journal.acknowledge([run.id: Set(result.movedToTrash)])
        }
        guard saved || result.hasRecoveryFailure else {
            var partial = CleanupResult(
                movedToTrash: result.movedToTrash, trashedItems: result.trashedItems,
                freedAllocatedSize: result.freedAllocatedSize, errors: result.errors + [.recoveryWriteFailed],
                snapshotDate: result.snapshotDate, elapsedSeconds: result.elapsedSeconds, vaultID: result.vaultID)
            partial.wasCancelled = result.wasCancelled
            return partial
        }
        return result
    }
}

extension CleanupResult {
    var hasRecoveryFailure: Bool {
        errors.contains {
            if case .recoveryWriteFailed = $0 { return true }
            return false
        }
    }
}
