// [INPUT]: 旧版 UserDefaults 编码的吞吐、趋势与书签存档，以及隔离的临时 State 目录。
// [OUTPUT]: 验证 P4-6.2 一次性无缝迁移至 State/*.plist（binary plist）并移除旧 UserDefaults 键。
// [POS]: App 持久化分层测试；确保升级用户数据零丢失且不再膨胀 UserDefaults。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct StatePersistenceMigrationTests {
    @Test("CleanupThroughputStore migrates legacy UserDefaults JSON to binary plist and cleans old key")
    func throughputMigratesFromUserDefaults() throws {
        let suiteName = "fcpc-migrate-throughput-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-state-tp-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: stateDir)
            defaults.removePersistentDomain(forName: suiteName)
        }

        var legacy = CleanupThroughputIndex()
        legacy.record(volumeID: "VOL-1", bytes: 500_000_000, seconds: 2.0)
        defaults.set(try JSONEncoder().encode(legacy), forKey: CleanupThroughputStore.legacyStorageKey)

        let fileURL = AppStateDirectory.fileURL(CleanupThroughputStore.fileName, in: stateDir)
        let loaded = CleanupThroughputStore.loadOrMigrate(fileURL: fileURL, legacyDefaults: defaults)
        #expect(loaded.averageBytesPerSecond(volumeID: "VOL-1") != nil)
        #expect(defaults.data(forKey: CleanupThroughputStore.legacyStorageKey) == nil)
        let raw = try Data(contentsOf: fileURL)
        #expect(raw.starts(with: Data("bplist00".utf8)))
    }

    @Test("LibrarySizeTrend migrates legacy UserDefaults JSON to binary plist and cleans old key")
    func sizeTrendMigratesFromUserDefaults() throws {
        let suiteName = "fcpc-migrate-trend-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-state-trend-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: stateDir)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let libraryURL = URL(fileURLWithPath: "/tmp/MigrateTrend.fcpbundle")
        let key = LibrarySizeTrend.key(for: libraryURL)
        let legacy: [String: [LibrarySizeTrend.Sample]] = [
            key: [LibrarySizeTrend.Sample(day: Date(timeIntervalSince1970: 1_700_000_000), totalAllocatedSize: 1024, cleanableSize: 512)]
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: LibrarySizeTrend.legacyStorageKey)

        let fileURL = AppStateDirectory.fileURL(LibrarySizeTrend.fileName, in: stateDir)
        let migrated = LibrarySizeTrend.loadOrMigrate(fileURL: fileURL, legacyDefaults: defaults)
        #expect(migrated[key]?.count == 1)
        #expect(migrated[key]?.first?.totalAllocatedSize == 1024)
        #expect(defaults.data(forKey: LibrarySizeTrend.legacyStorageKey) == nil)
        let raw = try Data(contentsOf: fileURL)
        #expect(raw.starts(with: Data("bplist00".utf8)))
    }

    @Test("SecurityScopedBookmarkManager migrates legacy UserDefaults bookmarks to binary plist")
    func bookmarksMigrateFromUserDefaults() async throws {
        let suiteName = "fcpc-migrate-bm-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-state-bm-\(UUID().uuidString)", isDirectory: true)
        let libraryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-mig-lib-\(UUID().uuidString).fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: stateDir)
            try? FileManager.default.removeItem(at: libraryDir)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let bookmarkData = try libraryDir.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        struct LegacyStored: Encodable {
            let data: Data
            let metadata: RecentLibraryMetadata
        }
        let legacyPayload = [
            LegacyStored(
                data: bookmarkData,
                metadata: RecentLibraryMetadata(
                    url: libraryDir, lastScanned: nil, totalAllocatedSize: 42, cleanableSize: 12, lastActivity: nil
                )
            )
        ]
        defaults.set(try JSONEncoder().encode(legacyPayload), forKey: SecurityScopedBookmarkManager.legacyLibraryStorageKey)

        let manager = SecurityScopedBookmarkManager(stateDirectory: stateDir, legacyDefaults: defaults)
        let restored = await manager.resolveStoredLibraries()
        #expect(restored.count == 1)
        #expect(restored.first?.metadata.totalAllocatedSize == 42)
        #expect(defaults.data(forKey: SecurityScopedBookmarkManager.legacyLibraryStorageKey) == nil)

        let fileURL = AppStateDirectory.fileURL(SecurityScopedBookmarkManager.libraryFileName, in: stateDir)
        let raw = try Data(contentsOf: fileURL)
        #expect(raw.starts(with: Data("bplist00".utf8)))
    }
}
