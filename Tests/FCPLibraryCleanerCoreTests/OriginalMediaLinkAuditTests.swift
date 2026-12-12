import FCPLibraryCleanerCore
import Foundation
import Testing

/// WP-3：Original Media 外链原片只读审计。
/// 红线：审计绝不穿透符号链接、绝不修改任何原片，结果不进入清理计划。
struct OriginalMediaLinkAuditTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func makeLibrary() throws -> (library: URL, event: URL, original: URL) {
        let library = base.appendingPathComponent("AuditLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")

        let original = event.appendingPathComponent("Original Media")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        try Data(repeating: 0x4D, count: 4096).write(to: original.appendingPathComponent("real.mov"))
        return (library, event, original)
    }

    private func symlink(at url: URL, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: destination)
    }

    @Test("库外链接计数：有效外链与断链分别统计，库内链接不计")

    func countsExternalAndBrokenLinks() throws {
        let (library, event, original) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        // 库外真实目标
        let externalDir = base.appendingPathComponent("ExternalMedia", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try Data("ext".utf8).write(to: externalDir.appendingPathComponent("ext.mov"))
        try symlink(at: original.appendingPathComponent("valid-external.mov"), to: externalDir.appendingPathComponent("ext.mov").path)
        // 库外断链
        try symlink(at: original.appendingPathComponent("broken-external.mov"), to: base.appendingPathComponent("offline.mov").path)
        // 库内链接（绝对路径、相对路径及 /private/var 规范化路径）：均不计
        try symlink(at: original.appendingPathComponent("inside-absolute.mov"), to: original.appendingPathComponent("real.mov").path)
        try symlink(at: original.appendingPathComponent("inside-relative.mov"), to: "real.mov")
        try symlink(
            at: original.appendingPathComponent("inside-canonical.mov"),
            to: original.appendingPathComponent("real.mov").resolvingSymlinksInPath().path)

        let summary = OriginalMediaLinkAudit.audit(libraryURL: library, eventURLs: [event])
        #expect(summary.externalSymlinkCount == 2)
        #expect(summary.brokenSymlinkCount == 1)
        #expect(summary.locationGroups.count == 2)
        #expect(summary.brokenLinks.count == 1)
        #expect(summary.brokenLinks.first?.eventName == "Event One")
        #expect(summary.brokenLinks.first?.fileName == "broken-external.mov")
        #expect(summary.markdownReport(libraryName: "AuditLib").contains("broken-external.mov"))
        #expect(summary.csvReport().contains("broken_link"))
        // 审计只读：全部原始文件与链接原样保留
        #expect(FileManager.default.fileExists(atPath: original.appendingPathComponent("real.mov").path))
        #expect(FileManager.default.fileExists(atPath: externalDir.appendingPathComponent("ext.mov").path))
    }

    @Test("旧版 ExternalOriginalMediaSummary JSON 缺 locationGroups/brokenLinks 时向后兼容解码")
    func legacySummaryDecodesEmptyGroups() throws {
        let legacyJSON = #"{"externalSymlinkCount":3,"brokenSymlinkCount":1}"#
        let decoded = try JSONDecoder().decode(ExternalOriginalMediaSummary.self, from: Data(legacyJSON.utf8))
        #expect(decoded.externalSymlinkCount == 3)
        #expect(decoded.brokenSymlinkCount == 1)
        #expect(decoded.locationGroups.isEmpty)
        #expect(decoded.brokenLinks.isEmpty)
    }

    @Test("目录符号链接不穿透：只审计链接本身，目标目录内容不计")

    func directorySymlinkNotPenetrated() throws {
        let (library, event, original) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let externalDir = base.appendingPathComponent("ExternalFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        // 目标目录内再放一个外链——若穿透会被重复计数
        try symlink(at: externalDir.appendingPathComponent("nested.mov"), to: "/nonexistent-target.mov")
        try symlink(at: original.appendingPathComponent("linked-folder"), to: externalDir.path)

        let summary = OriginalMediaLinkAudit.audit(libraryURL: library, eventURLs: [event])
        #expect(summary.externalSymlinkCount == 1)
        #expect(summary.brokenSymlinkCount == 0)
    }

    @Test("Original Media 整体外置：目录本身是符号链接时计一条外链")

    func wholeOriginalMediaExternalized() throws {
        let library = base.appendingPathComponent("WholeLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")
        try FileManager.default.createDirectory(at: event, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        defer { try? FileManager.default.removeItem(at: base) }

        let externalDir = base.appendingPathComponent("ExternalOriginal", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try Data("ext".utf8).write(to: externalDir.appendingPathComponent("ext.mov"))
        try symlink(at: event.appendingPathComponent("Original Media"), to: externalDir.path)

        let summary = OriginalMediaLinkAudit.audit(libraryURL: library, eventURLs: [event])
        #expect(summary.externalSymlinkCount == 1)
        #expect(summary.brokenSymlinkCount == 0)
        // 目标目录内容未被遍历计数
        #expect(FileManager.default.fileExists(atPath: externalDir.appendingPathComponent("ext.mov").path))
    }

    @Test("旧布局：Original Media 直挂库根同样被审计；隐藏文件跳过")

    func legacyRootLayoutAndHiddenFiles() throws {
        let (library, event, _) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let legacyRoot = library.appendingPathComponent("Original Media")
        try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
        try symlink(at: legacyRoot.appendingPathComponent("legacy-external.mov"), to: "/nonexistent-legacy.mov")
        try symlink(at: legacyRoot.appendingPathComponent(".hidden-external.mov"), to: "/nonexistent-hidden.mov")

        let summary = OriginalMediaLinkAudit.audit(libraryURL: library, eventURLs: [event])
        #expect(summary.externalSymlinkCount == 1)
        #expect(summary.brokenSymlinkCount == 1)
    }

    @Test("无链接时为零；扫描器把审计结果挂载到扫描结果")

    func scannerMountsSummary() async throws {
        let (library, _, _) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let clean = OriginalMediaLinkAudit.audit(libraryURL: library, eventURLs: [library.appendingPathComponent("Event One")])
        #expect(clean == ExternalOriginalMediaSummary(externalSymlinkCount: 0, brokenSymlinkCount: 0))

        let scan = try await LibraryScanner().scan(libraryURL: library)
        #expect(scan.externalOriginalMedia == clean)
    }

    @Test("旧缓存兼容：缺少 externalOriginalMedia 键的扫描结果解码为 nil")

    func oldCacheDecodesNilSummary() throws {
        let result = LibraryScanResult(
            libraryURL: URL(fileURLWithPath: "/tmp/legacy.fcpbundle"),
            totalAllocatedSize: 0, totalLogicalSize: 0,
            coreDataSnapshots: [], cacheItems: [],
            observedCacheItems: [], protectedItems: [], issues: [])
        let data = try JSONEncoder().encode(result)

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "externalOriginalMedia")

        let legacyData = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(LibraryScanResult.self, from: legacyData)
        #expect(decoded.externalOriginalMedia == nil)
    }
}
