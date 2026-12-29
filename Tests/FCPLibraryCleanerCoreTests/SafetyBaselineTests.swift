// [INPUT]: 临时库与可选的专用废纸篓测试卷。
// [OUTPUT]: 原始媒体和受保护文件保留的回归结果。
// [POS]: Core 资源库测试。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CryptoKit
import FCPLibraryCleanerCore
import Foundation
import Testing

/// v5.0 蓝图 7.1 安全性底线测试（T-SAFE-01/02/03）。
/// T-SAFE-04（FCP 运行时 100% 拦截）由 LibraryUseDetectorTests 与
/// AdversarialLibraryTests 覆盖（lsof 无法在 CI 环境稳定模拟真实 FCP 进程）。
struct SafetyBaselineTests {
    private let base =
        trashFixtureRoot
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func makeFullLibrary() throws -> URL {
        let library = base.appendingPathComponent("SafeLib.fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")

        let render = event.appendingPathComponent("Render Files")

        let original = event.appendingPathComponent("Original Media")
        try FileManager.default.createDirectory(at: render, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        try Data(repeating: 0x52, count: 4096).write(to: render.appendingPathComponent("render.mov"))
        // 原始素材：真实大文件 + 硬链接对 + 软链接（T-SAFE-01 的三种形态）
        let originalData = Data(repeating: 0x4F, count: 8192)
        try originalData.write(to: original.appendingPathComponent("source.mov"))
        try FileManager.default.linkItem(
            at: original.appendingPathComponent("source.mov"),
            to: original.appendingPathComponent("source-hardlink.mov"))
        try FileManager.default.createSymbolicLink(
            atPath: original.appendingPathComponent("source-symlink.mov").path,
            withDestinationPath: original.appendingPathComponent("source.mov").path)
        return library
    }

    private func digest(_ url: URL) -> String {
        (try? SHA256.hash(data: Data(contentsOf: url)).compactMap { String($0, radix: 16) }.joined()) ?? ""
    }

    @Test("T-SAFE-01: 全量清理后原始素材 MD5 与文件节点绝对不变")

    func originalMediaUntouched() async throws {
        let library = try makeFullLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let original = library.appendingPathComponent("Event One/Original Media")

        let before = try FileManager.default.contentsOfDirectory(at: original, includingPropertiesForKeys: nil)
            .reduce(into: [URL: String]()) { $0[$1] = digest($1) }

        let scan = try await LibraryScanner().scan(libraryURL: library)

        let plan = try CleanupPlan(scanResult: scan, categories: Set(CacheCategory.cleanableCases))

        let outcome = try await CleanupEngine(isLibraryInUse: { _ in false }).execute(plan: plan)
        #expect(outcome.errors.isEmpty)
        #expect(outcome.movedToTrash.count == 1)  // 只有 Render Files
        _ = outcome.movedToTrash

        for url in before.keys {
            #expect(FileManager.default.fileExists(atPath: url.path), "原始素材被删除：\(url.lastPathComponent)")
            #expect(digest(url) == before[url], "原始素材内容被改动：\(url.lastPathComponent)")
        }
        // 硬链接对：两个名字仍指向同一 inode（节点未变）
        let real = original.appendingPathComponent("source.mov")

        let link = original.appendingPathComponent("source-hardlink.mov")
        #expect((try? FileManager.default.attributesOfItem(atPath: real.path)[.referenceCount] as? UInt) == 2)
        #expect(digest(real) == digest(link))
        // 软链接解析目标仍存在（经软链接路径读到与实体文件相同内容）
        let symlink = original.appendingPathComponent("source-symlink.mov")
        #expect(digest(symlink) == digest(real))
    }

    @Test("T-SAFE-02: 数据库文件即使被误标也在白名单之外")

    func databasesNeverWhitelisted() async throws {
        let library = try makeFullLibrary()
        defer { try? FileManager.default.removeItem(at: base) }
        // 恶意构造：把数据库路径伪装成 render-files 规则条目
        let fakeEntry = library.appendingPathComponent("CurrentVersion.flexolibrary")
        #expect(
            !FCPStructureRules.matchesConfirmedCandidate(
                fakeEntry, in: library, ruleID: "event.render-files"))
        let eventDatabase = library.appendingPathComponent("Event One/CurrentVersion.fcpevent")
        #expect(
            !FCPStructureRules.matchesConfirmedCandidate(
                eventDatabase, in: library, ruleID: "event.render-files"))
        // 事件数据库在白名单结构中始终是受保护项
        let scan = try await LibraryScanner().scan(libraryURL: library)

        let protectedPaths = scan.protectedItems.map { $0.url.standardizedFileURL.path }
        #expect(protectedPaths.contains(library.appendingPathComponent("CurrentVersion.flexolibrary").standardizedFileURL.path))
        #expect(protectedPaths.contains(library.appendingPathComponent("Event One/CurrentVersion.fcpevent").standardizedFileURL.path))
    }

    @Test("T-SAFE-03: Render Files 内的恶意符号链接拒绝穿透")

    func symlinkInRenderFilesRejected() async throws {
        let library = try makeFullLibrary()
        defer { try? FileManager.default.removeItem(at: base) }

        let render = library.appendingPathComponent("Event One/Render Files")
        // 恶意软链接：指向系统目录与外置原片
        try FileManager.default.createSymbolicLink(
            atPath: render.appendingPathComponent("sneaky-system").path,
            withDestinationPath: "/etc")
        try FileManager.default.createSymbolicLink(
            atPath: render.appendingPathComponent("sneaky-external").path,
            withDestinationPath: "/Users")

        let scan = try await LibraryScanner().scan(libraryURL: library)
        // 扫描器不穿透符号链接：候选只有 Render Files 本身
        for item in scan.cacheItems {
            #expect(!item.url.path.contains("sneaky"))
            #expect(!item.url.path.hasSuffix("/etc"))
        }
        // 清理按目录整体移入废纸篓（含软链接本身），软链接目标绝不被触碰
        let plan = try CleanupPlan(scanResult: scan, categories: Set(CacheCategory.cleanableCases))

        let outcome = try await CleanupEngine(isLibraryInUse: { _ in false }).execute(plan: plan)
        #expect(FileManager.default.fileExists(atPath: "/etc"))
        #expect(FileManager.default.fileExists(atPath: "/Users"))
        #expect(outcome.errors.isEmpty)
    }
}
