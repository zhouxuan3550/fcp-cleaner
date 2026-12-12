// [INPUT]: 临时模拟的 Final Cut Backups 目录、Settings.plist 外置缓存声明、FCP 11 分析子目录。
// [OUTPUT]: 验证 P2-4.2/4.3 三项只读审计与探测逻辑（零写副作用、危险根拒收）。
// [POS]: Core 只读审计测试套件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

struct Phase3ReadOnlyAuditsTests {
    @Test("FinalCutBackupsAudit groups backups by library and separates >30d stale volume")
    func auditsBackupsReadOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("fcp-backups-\(UUID().uuidString)", isDirectory: true)
        let libA = root.appendingPathComponent("CommercialA", isDirectory: true)
        let fresh = libA.appendingPathComponent("20261210_1200_GMT.fcpbundle", isDirectory: true)
        let stale = libA.appendingPathComponent("20261001_1200_GMT.fcpbundle", isDirectory: true)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try fm.createDirectory(at: stale, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let freshFile = fresh.appendingPathComponent("CurrentVersion.flexolibrary")
        let staleFile = stale.appendingPathComponent("CurrentVersion.flexolibrary")
        try Data(repeating: 0x41, count: 8192).write(to: freshFile)
        try Data(repeating: 0x42, count: 16384).write(to: staleFile)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86_400)], ofItemAtPath: fresh.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-45 * 86_400)], ofItemAtPath: stale.path)

        let summary = FinalCutBackupsAudit.auditSynchronously(backupsRoot: root, now: now)
        #expect(summary.totalBackupCount == 2)
        #expect(summary.staleCountOver30Days == 1)
        #expect(summary.groups.count == 1)
        #expect(summary.groups.first?.libraryName == "CommercialA")
        #expect(summary.staleBytesOver30Days > 0)
        #expect(summary.totalAllocatedSize > summary.staleBytesOver30Days)
        // 只读验证：全部备份文件完整保留。
        #expect(fm.fileExists(atPath: freshFile.path))
        #expect(fm.fileExists(atPath: staleFile.path))
    }

    @Test("ExternalCacheBookmarkProbe extracts valid external cache paths and rejects library-internal or dangerous roots")
    func probesSettingsPlistSafely() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("fcp-probe-\(UUID().uuidString)", isDirectory: true)
        let library = base.appendingPathComponent("Studio.fcpbundle", isDirectory: true)
        let externalCache = base.appendingPathComponent("Studio.fcpcache", isDirectory: true)
        let internalFolder = library.appendingPathComponent("InternalCache", isDirectory: true)
        try fm.createDirectory(at: internalFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: externalCache, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let bookmark = try externalCache.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let plist: [String: Any] = [
            "FFExternalCacheLocationBookmark": bookmark,
            "FFInternalCachePath": internalFolder.path,
            "FFDangerousCachePath": "/",
            "FFUnrelatedSetting": "/tmp",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: library.appendingPathComponent("Settings.plist"))

        let probed = ExternalCacheBookmarkProbe.probeCacheRoots(in: library)
        #expect(probed == [externalCache.standardizedFileURL.resolvingSymlinksInPath()])
    }

    @Test("ObservedAnalysisBreakdown classifies FCP 11 Magnetic Mask and Optical Flow read-only")
    func classifiesAnalysisSubdirectories() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("fcp-analysis-\(UUID().uuidString)", isDirectory: true)
        let analysis = base.appendingPathComponent("Analysis Files", isDirectory: true)
        let maskDir = analysis.appendingPathComponent("Magnetic Mask", isDirectory: true)
        let flowDir = analysis.appendingPathComponent("Optical Flow", isDirectory: true)
        try fm.createDirectory(at: maskDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: flowDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        try Data(repeating: 0x01, count: 16384).write(to: maskDir.appendingPathComponent("mask.bin"))
        try Data(repeating: 0x02, count: 4096).write(to: flowDir.appendingPathComponent("flow.bin"))

        let observed = ObservedCacheItem(
            url: analysis,
            category: .analysisFiles,
            allocatedSize: 20480,
            logicalSize: 20480,
            confidence: .likely,
            ruleID: "event.analysis-files"
        )
        let breakdown = ObservedAnalysisBreakdown.inspect(observedItems: [observed])
        #expect(breakdown.map(\.name) == ["Magnetic Mask", "Optical Flow"])
        #expect(breakdown[0].allocatedSize >= breakdown[1].allocatedSize)
    }
}
