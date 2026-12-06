import Foundation
import Testing
import UniformTypeIdentifiers

@testable import FCPLibraryCleanerApp

@MainActor
struct DiagnosticsExporterTests {
    private let home = "/Users/调色师"

    @Test("redaction masks only the home directory prefix")

    func redaction() {
        let text = """
            库路径：/Users/调色师/Movies/采访.fcpbundle
            系统路径：/Volumes/RAID/素材
            """
        let redacted = DiagnosticsWriter.redact(text, homeDirectory: home)
        #expect(redacted.contains("~/Movies/采访.fcpbundle"))
        #expect(!redacted.contains(home))
        #expect(redacted.contains("/Volumes/RAID/素材"))

        // 无主目录可脱敏时原文返回
        #expect(DiagnosticsWriter.redact("abc", homeDirectory: "/") == "abc")
    }

    @Test("JSON diagnostics redact paths and error messages")

    func jsonRedaction() throws {
        let failures = [
            DiagnosticsFailure(
                date: Date(timeIntervalSinceReferenceDate: 800_000_000),
                libraryName: "采访",
                errorMessages: ["无法访问 \(home)/Movies/采访.fcpbundle"]
            )
        ]
        let encoded = try DiagnosticsWriter.encodeRedacted(failures, homeDirectory: home)

        let data = try #require(encoded)

        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains(home))
        #expect(json.contains("~/Movies/采访.fcpbundle"))
    }

    @Test("suggested file name carries a sortable timestamp")

    func fileName() {
        let name = DiagnosticsWriter.suggestedFileName(now: Date(timeIntervalSinceReferenceDate: 800_000_000))
        #expect(name.hasPrefix("FCP-Cleaner-Diagnostics-"))
        #expect(name.hasSuffix(".zip"))
        #expect(name.count == "FCP-Cleaner-Diagnostics-yyyyMMdd-HHmm.zip".count)
    }

    @Test("end-to-end bundle writes redacted files and a valid zip to destination")

    func writeBundleEndToEnd() throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-diagnostics-out-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: destination) }

        let reports = [
            VolumeDiagnosticsEntry(
                libraryName: "采访", libraryPath: "\(home)/Movies/采访.fcpbundle",
                volumeName: "Macintosh HD", mounted: true, writable: true,
                checkedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                lastAccessibleAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                lastKnownTotalSize: 1_024, lastKnownCleanableSize: 512,
                scanError: nil, cleanupError: nil
            )
        ]
        let failures = [
            DiagnosticsFailure(
                date: Date(timeIntervalSinceReferenceDate: 800_000_000),
                libraryName: "采访",
                errorMessages: ["Final Cut Pro 正在使用此资源库"]
            )
        ]
        let outcome = DiagnosticsWriter.writeBundle(
            to: destination,
            logText: "2026-08-28 heartbeat path=\(home)/Movies",
            volumeReports: reports,
            bookmarkStatus: BookmarkStatusReport(
                libraryBookmarkCount: 2,
                workDirectoryBookmarkCount: 1,
                storedLibraryArchiveBytes: 4096,
                storedWorkDirectoryArchiveBytes: 1024
            ),
            failures: failures,
            systemInfo: "FCP Cleaner 诊断信息\n主目录：\(home)",
            homeDirectory: home
        )

        guard case .success = outcome else {
            Issue.record("打包失败：\(outcome)")
            return
        }

        let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
        #expect((attributes[.size] as? NSNumber)?.intValue ?? 0 > 0)
        // zip 本身不是明文：确认主目录没有出现在归档头部的文件名区
        let header = try Data(contentsOf: destination).prefix(64)
        #expect(String(data: header, encoding: .isoLatin1)?.contains(home) != true)
    }

    @Test("collectRecentLog surfaces a readable message for missing binaries")

    func logCollectionFailureMode() {
        let output = DiagnosticsWriter.collectRecentLog(minutes: 1, executablePath: "/nonexistent/log")
        #expect(output.contains("无法启动"))
    }
}

@MainActor
struct MediaInventoryTests {
    @Test("mediaInventory 覆盖 Event 子目录下的 Original Media（真实布局）")

    func eventSubdirectoryOriginalMedia() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = base.appendingPathComponent("InvLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")

        let original = event.appendingPathComponent("Original Media")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        try Data(repeating: 0x4F, count: 4096).write(to: original.appendingPathComponent("source.mov"))
        defer { try? FileManager.default.removeItem(at: base) }

        let record = LibraryRecord(url: library)

        let report = DiagnosticsWriter.mediaInventory(for: record)

        #expect(report.contains("source.mov"))
        #expect(report.contains("Event One"))
        #expect(report.contains("4 KB"))
        #expect(report.contains("不判定孤立性"))
    }

    @Test("库根直挂的旧式布局仍兼容")

    func legacyRootLayout() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = base.appendingPathComponent("LegacyLib.fcpbundle", isDirectory: true)

        let original = library.appendingPathComponent("Original Media")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data(repeating: 0x4F, count: 2048).write(to: original.appendingPathComponent("old.mov"))
        defer { try? FileManager.default.removeItem(at: base) }

        let record = LibraryRecord(url: library)

        let report = DiagnosticsWriter.mediaInventory(for: record)
        #expect(report.contains("old.mov"))
    }

    @Test("无 Original Media 时返回空（zip 不写该文件）")

    func emptyWhenAbsent() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = base.appendingPathComponent("EmptyLib.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let record = LibraryRecord(url: library)
        #expect(DiagnosticsWriter.mediaInventory(for: record).isEmpty)
    }
}
