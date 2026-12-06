import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

/// v5.0 蓝图 3.2：低价值缓存拆分（Peaks Data / Thumbnail Media）。
/// 实测目录名取自真实库（2026-11-16）：波形 = Render Files/Peaks Data，
/// 缩略图 = Render Files/Thumbnail Media——均为 render-files 的嵌套子目录，
/// 因此开关开启时以两个子目录候选替代整个 Render Files（高代价渲染保留）。
struct LowValueCacheSplitTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func makeLibrary(withLowValue: Bool) throws -> URL {
        let library = base.appendingPathComponent("SplitLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")
        try FileManager.default.createDirectory(at: event, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))

        let render = event.appendingPathComponent("Render Files")
        try FileManager.default.createDirectory(at: render, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(to: render.appendingPathComponent("render.mov"))
        if withLowValue {
            let peaks = render.appendingPathComponent("Peaks Data", isDirectory: true)

            let thumbs = render.appendingPathComponent("Thumbnail Media", isDirectory: true)
            try FileManager.default.createDirectory(at: peaks, withIntermediateDirectories: true)
            try Data(repeating: 0x50, count: 8192).write(to: peaks.appendingPathComponent("peaks.data"))
            try FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
            try Data(repeating: 0x54, count: 8192).write(to: thumbs.appendingPathComponent("thumb.data"))
        }
        return library
    }

    @Test("开关开启：波形/缩略图成为独立候选，渲染文件整体候选让位")

    func splitCandidatesWhenEnabled() async throws {
        let library = try makeLibrary(withLowValue: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let scan = try await LibraryScanner().scan(
            libraryURL: library, control: ScanControl(),
            onProgress: { _ in }, onPartialResults: { _ in },
            lowValueCacheEnabled: true)

        let ruleIDs = scan.cacheItems.map(\.ruleID)
        #expect(ruleIDs.contains("event.peaks-data"))
        #expect(ruleIDs.contains("event.thumbnail-media"))
        #expect(!ruleIDs.contains("event.render-files"))
        #expect(scan.cacheItems.count == 2)
        for item in scan.cacheItems where item.ruleID == "event.peaks-data" {
            #expect(item.category == .waveform)
        }
        for item in scan.cacheItems where item.ruleID == "event.thumbnail-media" {
            #expect(item.category == .thumbnails)
        }
    }

    @Test("开关关闭：维持现状——渲染文件整体候选（含波形/缩略图内容）")

    func defaultBehaviorUnchanged() async throws {
        let library = try makeLibrary(withLowValue: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let scan = try await LibraryScanner().scan(
            libraryURL: library, control: ScanControl(),
            onProgress: { _ in }, onPartialResults: { _ in })

        let ruleIDs = scan.cacheItems.map(\.ruleID)
        #expect(ruleIDs.contains("event.render-files"))
        #expect(!ruleIDs.contains("event.peaks-data"))
        #expect(!ruleIDs.contains("event.thumbnail-media"))
        #expect(scan.cacheItems.count == 1)
    }

    @Test("结构校验接受 Peaks/Thumbnail 候选（清理时复核用全量规则）")

    func structureValidationAcceptsLowValue() throws {
        let library = try makeLibrary(withLowValue: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let peaks = library.appendingPathComponent("Event One/Render Files/Peaks Data")

        let thumbnails = library.appendingPathComponent("Event One/Render Files/Thumbnail Media")
        #expect(FCPStructureRules.matchesConfirmedCandidate(peaks, in: library, ruleID: "event.peaks-data"))
        #expect(FCPStructureRules.matchesConfirmedCandidate(thumbnails, in: library, ruleID: "event.thumbnail-media"))
        // 渲染文件规则不得认领这两个子目录（锚定等值校验）
        #expect(!FCPStructureRules.matchesConfirmedCandidate(peaks, in: library, ruleID: "event.render-files"))
    }
}
