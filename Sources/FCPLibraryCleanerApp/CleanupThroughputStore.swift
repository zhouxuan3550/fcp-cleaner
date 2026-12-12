// [INPUT]: 卷 ID、已清理字节数与耗时样本；旧版 UserDefaults 键用于一次性无缝迁移。
// [OUTPUT]: 按卷清理吞吐指数（State/CleanupThroughputV2.plist 二进制 plist + 内存缓存）。
// [POS]: App 持久化层；支撑清理耗时 ETA 估算，不再写入 UserDefaults。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization

/// Persists the per-volume cleanup throughput history backing ETA estimates.
///
/// 数据存放在 `Application Support/com.fcpcleaner.app/State/CleanupThroughputV2.plist`
///（binary plist），首次读取时自动从旧版 `UserDefaults["cleanupThroughputIndexV2"]` 无缝迁移并清理旧键。
enum CleanupThroughputStore {
    static let legacyStorageKey = "cleanupThroughputIndexV2"
    static let fileName = "CleanupThroughputV2.plist"

    private static let cache = Mutex<CleanupThroughputIndex?>(nil)
    private static let defaultStore = AtomicFileStore<CleanupThroughputIndex>(
        url: AppStateDirectory.fileURL(fileName),
        format: .binaryPlist,
        debounce: .milliseconds(250)
    )

    static func currentIndex() -> CleanupThroughputIndex {
        if let cached = cache.withLock({ $0 }) {
            return cached
        }
        let loaded = loadOrMigrate(
            fileURL: AppStateDirectory.fileURL(fileName),
            legacyDefaults: .standard
        )
        cache.withLock { $0 = loaded }
        return loaded
    }

    static func averageBytesPerSecond(volumeID: String) -> Double? {
        currentIndex().averageBytesPerSecond(volumeID: volumeID)
    }

    @MainActor
    static func record(volumeID: String?, bytes: Int64, seconds: Double) {
        guard let volumeID else { return }

        var index = currentIndex()
        index.record(volumeID: volumeID, bytes: bytes, seconds: seconds)
        cache.withLock { $0 = index }
        defaultStore.schedule(index)
    }

    /// 加载文件状态；文件不存在时从旧版 UserDefaults 一次性迁移并原子落盘。
    static func loadOrMigrate(fileURL: URL, legacyDefaults: UserDefaults) -> CleanupThroughputIndex {
        if let data = try? Data(contentsOf: fileURL),
            let index = try? PropertyListDecoder().decode(CleanupThroughputIndex.self, from: data)
        {
            return index
        }
        if let legacyData = legacyDefaults.data(forKey: legacyStorageKey),
            let migrated = try? JSONDecoder().decode(CleanupThroughputIndex.self, from: legacyData)
        {
            saveSynchronously(migrated, to: fileURL)
            legacyDefaults.removeObject(forKey: legacyStorageKey)
            return migrated
        }
        return CleanupThroughputIndex()
    }

    static func saveSynchronously(_ index: CleanupThroughputIndex, to fileURL: URL) {
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            let data = try encoder.encode(index)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // 吞吐样本落盘失败不得阻塞清理流程。
        }
    }
}
