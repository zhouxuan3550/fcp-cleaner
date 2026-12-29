// [INPUT]: UserDefaults 轻量标量偏好键。
// [OUTPUT]: 独立可观察的 AppPreferencesStore，支持依赖注入隔离测试。
// [POS]: 自 LibraryStore 拆出的偏好状态层；与高频扫描/清理状态解耦，避免设置变更与进度更新互相触发重绘。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Observation

@Observable @MainActor
final class AppPreferencesStore {
    @ObservationIgnored private let defaults: UserDefaults

    private func protectionKey(_ record: LibraryRecord) -> String {
        "editing.v1." + ScanResultCache.stableKey(record.url.standardizedFileURL.path)
    }

    func restoreProtection(_ record: LibraryRecord) {
        let key = protectionKey(record)
        record.editingLock = defaults.bool(forKey: key)
        record.editingEvents = Set(defaults.stringArray(forKey: key + ".events") ?? [])
    }

    func setProtection(_ record: LibraryRecord) {
        let key = protectionKey(record)
        defaults.set(record.editingLock, forKey: key)
        defaults.set(Array(record.editingEvents), forKey: key + ".events")
    }

    /// 目录级忽略集（标准化的绝对路径）。仅作用于自动发现与列表分层，
    /// 手动添加/拖入不受影响；绝不影响清理链路。
    var ignoredLibraryDirectories: [String] {
        didSet { defaults.set(ignoredLibraryDirectories, forKey: "ignoredLibraryDirectories") }
    }

    var librarySort: LibrarySort {
        didSet { defaults.set(librarySort.rawValue, forKey: "librarySort") }
    }

    var appearanceMode: AppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: "appearanceMode") }
    }

    var notificationsEnabled: Bool {
        didSet { defaults.set(notificationsEnabled, forKey: "notificationsEnabled") }
    }

    /// 低价值缓存重构开关：开启后扫描将波形/缩略图从渲染文件中拆分为独立候选。默认关闭。
    var lowValueCacheSplitEnabled: Bool {
        didSet { defaults.set(lowValueCacheSplitEnabled, forKey: "lowValueCacheSplitEnabled") }
    }

    /// 隔离舱原位还原保留天数（0 = 关闭）。clonefile 同卷零占用。
    var vaultRetentionDays: Int {
        didSet { defaults.set(vaultRetentionDays, forKey: "vaultRetentionDays") }
    }

    /// 清理前对内置卷创建 APFS 本地快照（外置卷系统机制不可用，自动跳过）。
    var cleanupSnapshotsEnabled: Bool {
        didSet { defaults.set(cleanupSnapshotsEnabled, forKey: "cleanupSnapshotsEnabled") }
    }

    var lowSpaceWarningGB: Int {
        didSet { defaults.set(lowSpaceWarningGB, forKey: "lowSpaceWarningGB") }
    }

    var scheduledCheckFrequency: ScheduledCheckFrequency {
        didSet { defaults.set(scheduledCheckFrequency.rawValue, forKey: ScheduledCheckController.frequencyStorageKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.ignoredLibraryDirectories = defaults.stringArray(forKey: "ignoredLibraryDirectories") ?? []
        self.librarySort = LibrarySort(rawValue: defaults.string(forKey: "librarySort") ?? "") ?? .sizeDescending
        if let rawAppearance = defaults.object(forKey: "appearanceMode") as? Int,
            let mode = AppearanceMode(rawValue: rawAppearance)
        {
            self.appearanceMode = mode
        } else {
            self.appearanceMode = .dark
        }
        self.notificationsEnabled = defaults.object(forKey: "notificationsEnabled") as? Bool ?? true
        self.lowValueCacheSplitEnabled = defaults.bool(forKey: "lowValueCacheSplitEnabled")
        self.vaultRetentionDays = defaults.object(forKey: "vaultRetentionDays") as? Int ?? 3
        self.cleanupSnapshotsEnabled = defaults.object(forKey: "cleanupSnapshotsEnabled") as? Bool ?? true
        if defaults.object(forKey: "lowSpaceWarningGB") == nil {
            self.lowSpaceWarningGB = 100
            defaults.set(100, forKey: "lowSpaceWarningGB")
        } else {
            self.lowSpaceWarningGB = max(10, defaults.integer(forKey: "lowSpaceWarningGB"))
        }
        self.scheduledCheckFrequency =
            ScheduledCheckFrequency(
                rawValue: defaults.string(forKey: ScheduledCheckController.frequencyStorageKey) ?? ""
            ) ?? .off
    }
}
