// [INPUT]: 已确认的 CleanupPlan、磁盘状态及资源库占用检测。
// [OUTPUT]: 逐项复核后移入废纸篓的 CleanupResult 与只读进度回调；取消在条目边界停止并返回部分结果。
// [POS]: Core 清理执行器；进度只作展示，不改变安全校验顺序。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import OSLog

struct CleanupValidationThrottle {
    private var lastValidatedAt: ContinuousClock.Instant?
    let interval: Duration

    init(interval: Duration = .seconds(1)) { self.interval = interval }

    func isDue(at now: ContinuousClock.Instant) -> Bool {
        guard let lastValidatedAt else { return true }
        return now - lastValidatedAt >= interval
    }

    mutating func didValidate(at now: ContinuousClock.Instant) { lastValidatedAt = now }
}

public struct CleanupEngine: Sendable {
    private static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "CleanupEngine")

    /// Instruments 与诊断包里的 os-log.txt 都能看到每次清理的区间与耗时。
    private static let signposter = OSSignposter(subsystem: "com.fcplibrarycleaner", category: "cleanup")

    private let isLibraryInUse: @Sendable (URL) -> Bool

    public init() {
        isLibraryInUse = { LibraryUseDetector().libraryIsInUse($0) }
    }

    /// Dependency injection exists for deterministic tests; production callers use init().
    public init(isFinalCutProRunning: @escaping @Sendable () -> Bool) {
        isLibraryInUse = { _ in isFinalCutProRunning() }
    }

    public init(isLibraryInUse: @escaping @Sendable (URL) -> Bool) {
        self.isLibraryInUse = isLibraryInUse
    }

    public func preflight(plan: CleanupPlan, verifyContents: Bool = true) async throws {
        // detached 任务不继承调用方取消；必须显式接通，否则取消永远到不了
        // 内部的 Task.checkCancellation()。
        // validatePreflight 返回库所在卷 URL，预检调用方不需要它，显式丢弃。
        let task = Task.detached(priority: .userInitiated) {
            _ = try Self.validatePreflight(
                plan: plan,
                isLibraryInUse: isLibraryInUse,
                verifyContents: verifyContents
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func execute(plan: CleanupPlan, onProgress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) async throws -> CleanupResult {
        let task = Task.detached(priority: .userInitiated) {
            try Self.executeSynchronously(plan: plan, isLibraryInUse: isLibraryInUse, onProgress: onProgress)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func executeSynchronously(
        plan: CleanupPlan,
        isLibraryInUse: @escaping @Sendable (URL) -> Bool,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) throws -> CleanupResult {
        let startedAt = ContinuousClock.now
        let signpostState = signposter.beginInterval("CleanupLibrary")
        defer { signposter.endInterval("CleanupLibrary", signpostState) }
        // 入口只做库级闸门；条目级校验在下方循环内逐条收集——整体预检的
        // 严格版（validatePreflight）会让单个坏条目的错误逃出 execute()，
        // 而循环内的 do/catch 才是逐条容错的正确位置。
        let libraryVolume = try validateLibraryStorage(for: plan)
        guard !isLibraryInUse(plan.libraryURL) else { throw CleanupError.libraryInUse }
        try validateCoreData(plan.coreDataSnapshots)

        let fileManager = FileManager.default
        var movedToTrash: [URL] = []
        var trashedItems: [TrashedItem] = []
        var freedAllocatedSize: Int64 = 0
        var errors: [CleanupError] = []
        var validationThrottle = CleanupValidationThrottle()

        var wasCancelled = false

        for (index, entry) in plan.entries.enumerated() {
            // 协作式取消：在条目边界停止并返回已完成部分的结果，
            // 已移入废纸篓的条目照常入账（历史/隔离舱/增量），不丢数据。
            if Task.isCancelled {
                wasCancelled = true
                break
            }
            if isLibraryInUse(plan.libraryURL) {
                errors.append(.libraryInUse)
                break
            }
            do {
                if validationThrottle.isDue(at: .now) {
                    try validateLibraryStorage(for: plan)
                    try validateCoreData(plan.coreDataSnapshots)
                    validationThrottle.didValidate(at: .now)
                }
                try validateEntryStorage(entry, fallbackVolume: libraryVolume, fileManager: fileManager)
                // 单遍复核：指纹复核与「移入废纸篓前的身份快照」出自同一次遍历。
                // A missing snapshot (special file types) disables later permanent
                // deletion; it must not prevent the reversible move to Trash.
                let beforeTrash = try validate(
                    entry, libraryURL: plan.libraryURL, fileManager: fileManager, verifyContents: true)

                var resultingURL: NSURL?
                try fileManager.trashItem(at: entry.item.url, resultingItemURL: &resultingURL)
                movedToTrash.append(entry.item.url)
                if let trashURL = resultingURL as URL? {
                    let afterTrash = try? TrashItemSnapshot.capture(at: trashURL)

                    let verified = beforeTrash != nil && beforeTrash == afterTrash ? afterTrash : nil
                    trashedItems.append(TrashedItem(originalURL: entry.item.url, trashURL: trashURL, snapshot: verified))
                }
                freedAllocatedSize += entry.item.allocatedSize
            } catch let error as CleanupError {
                errors.append(error)
            } catch {
                errors.append(.trashFailed(entry.item.url, error.localizedDescription))
            }
            onProgress(index + 1, plan.entries.count)
        }

        let elapsed = ContinuousClock.now - startedAt
        let elapsedMs =
            Int(elapsed.components.seconds) * 1000
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        logger.info(
            "Cleanup finished: \(movedToTrash.count)/\(plan.entries.count) entries moved / \(freedAllocatedSize) bytes moved to Trash / \(errors.count) errors / cancelled=\(wasCancelled) in \(elapsedMs)ms"
        )

        var result = CleanupResult(
            movedToTrash: movedToTrash,
            trashedItems: trashedItems,
            freedAllocatedSize: freedAllocatedSize,
            errors: errors
        )
        result.wasCancelled = wasCancelled
        return result
    }

    private static func validatePreflight(
        plan: CleanupPlan,
        isLibraryInUse: @escaping @Sendable (URL) -> Bool,
        verifyContents: Bool
    ) throws -> URL {
        let libraryVolume = try validateLibraryStorage(for: plan)
        guard !isLibraryInUse(plan.libraryURL) else { throw CleanupError.libraryInUse }
        try validateCoreData(plan.coreDataSnapshots)
        for entry in plan.entries {
            try validateEntryStorage(entry, fallbackVolume: libraryVolume, fileManager: .default)
            try validate(
                entry,
                libraryURL: plan.libraryURL,
                fileManager: .default,
                verifyContents: verifyContents
            )
        }
        return libraryVolume
    }

    @discardableResult
    private static func validateLibraryStorage(for plan: CleanupPlan) throws -> URL {
        let fileManager = FileManager.default
        guard CacheClassifier.isRealDirectory(plan.libraryURL, fileManager: fileManager) else {
            throw CleanupError.volumeOffline(plan.libraryURL)
        }

        let values: URLResourceValues
        do {
            values = try plan.libraryURL.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeURLKey])
        } catch {
            throw CleanupError.volumeOffline(plan.libraryURL)
        }

        let volumeURL = values.allValues[.volumeURLKey] as? URL ?? plan.libraryURL
        guard values.volumeIsReadOnly != true else { throw CleanupError.readOnlyVolume(volumeURL) }
        guard plan.libraryURL.pathExtension.lowercased() == "fcpbundle",
            fileManager.fileExists(atPath: plan.libraryURL.appendingPathComponent(FCPStructureRules.libraryDatabaseName).path)
        else {
            throw CleanupError.invalidLibrary(plan.libraryURL)
        }
        return volumeURL
    }

    private static func validateEntryStorage(
        _ entry: CleanupPlanEntry,
        fallbackVolume: URL,
        fileManager: FileManager
    ) throws {
        guard CacheClassifier.isRealDirectory(entry.item.url, fileManager: fileManager) else {
            if entry.item.storage == .external { throw CleanupError.volumeOffline(entry.item.url) }
            throw CleanupError.fileChanged(entry.item.url)
        }

        let values: URLResourceValues
        do {
            values = try entry.item.url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeURLKey])
        } catch {
            throw CleanupError.volumeOffline(entry.item.url)
        }

        let volume = values.allValues[.volumeURLKey] as? URL ?? fallbackVolume
        guard values.volumeIsReadOnly != true,
            fileManager.isWritableFile(atPath: entry.item.url.deletingLastPathComponent().path)
        else {
            throw CleanupError.readOnlyVolume(volume)
        }
    }

    /// - Parameter verifyContents: true 时做单遍内容复核，并返回移入废纸篓前的身份快照
    ///   （nil = 树内存在快照无法表达的特殊文件，或 verifyContents 为 false）。
    /// - Returns: 废纸篓身份快照。
    private static func validate(
        _ entry: CleanupPlanEntry,
        libraryURL: URL,
        fileManager: FileManager,
        verifyContents: Bool
    ) throws -> TrashItemSnapshot? {
        guard entry.item.confidence == .confirmed,
            FCPStructureRules.matchesConfirmedCandidate(
                entry.item.url,
                in: libraryURL,
                ruleID: entry.item.ruleID,
                fileManager: fileManager
            )
        else {
            throw CleanupError.unknownStructure(entry.item.url)
        }

        guard CacheClassifier.isRealDirectory(entry.item.url, fileManager: fileManager) else {
            throw CleanupError.fileChanged(entry.item.url)
        }

        let values: URLResourceValues
        do {
            values = try entry.item.url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            throw CleanupError.fileChanged(entry.item.url)
        }
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw CleanupError.fileChanged(entry.item.url)
        }
        guard verifyContents else { return nil }
        let bundle = try CleanupPlan.verificationBundle(for: entry.item.url)
        guard bundle.fingerprint == entry.fingerprint else {
            throw CleanupError.fileChanged(entry.item.url)
        }
        // 相对签名把原树与隔离舱里登记的签名钉在一起：clonefile 克隆与原树的文件名 / 大小 /
        // 修改时间一致，原树自扫描以来没变，克隆就与登记值一致——入舱因此不必再遍历克隆。
        if let expected = entry.item.relativeFingerprint, let actual = bundle.relative, actual != expected {
            throw CleanupError.fileChanged(entry.item.url)
        }
        return bundle.snapshot
    }

    private static func validateCoreData(_ snapshots: [CoreDataSnapshot]) throws {
        for snapshot in snapshots {
            let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.url.path)

            let current = CoreDataSnapshot(
                url: snapshot.url,
                size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                modificationTime: (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            )
            guard current == snapshot else { throw CleanupError.fileChanged(snapshot.url) }
        }
    }
}
