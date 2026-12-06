// [INPUT]: CleanupCoordinator.preflight(_:useSnapshot:)、LibraryUseSnapshot。
// [OUTPUT]: 批量预检共用占用快照时的通过 / 拦截行为。
// [POS]: App 协调层测试；只访问临时库样本。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct BatchPreflightSnapshotTests {
    private func makePlan() async throws -> CleanupPlan {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-batch-preflight-\(UUID().uuidString)", isDirectory: true)
        let library = base.appendingPathComponent("Lib.fcpbundle", isDirectory: true)
        let event = library.appendingPathComponent("Event One", isDirectory: true)
        let render = event.appendingPathComponent("Render Files", isDirectory: true)
        try FileManager.default.createDirectory(at: render, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        try Data(repeating: 0x41, count: 4096).write(to: render.appendingPathComponent("render.mov"))
        let scan = try await LibraryScanner().scan(libraryURL: library)
        return try CleanupPlan(scanResult: scan, categories: [.renderFiles])
    }

    @Test("完整且未命中的快照：预检通过，且不触发任何进程扫描式的逐库检测")
    func completeSnapshotPasses() async throws {
        let coordinator = CleanupCoordinator()
        let plan = try await makePlan()
        try await coordinator.preflight(plan, useSnapshot: LibraryUseSnapshot(openPaths: [], isComplete: true))
    }

    @Test("不完整的快照：按占用拦截（fail-closed）")
    func incompleteSnapshotBlocks() async throws {
        let coordinator = CleanupCoordinator()
        let plan = try await makePlan()
        await #expect(throws: CleanupError.self) {
            try await coordinator.preflight(plan, useSnapshot: LibraryUseSnapshot(openPaths: [], isComplete: false))
        }
    }

    @Test("快照命中资源库路径：按占用拦截")
    func matchingSnapshotBlocks() async throws {
        let coordinator = CleanupCoordinator()
        let plan = try await makePlan()
        let libraryPath = plan.libraryURL.resolvingSymlinksInPath().path
        let snapshot = LibraryUseSnapshot(openPaths: [libraryPath + "/CurrentVersion.flexolibrary"], isComplete: true)
        await #expect(throws: CleanupError.self) {
            try await coordinator.preflight(plan, useSnapshot: snapshot)
        }
        // 清理条目本身被别的进程打开同样算占用
        let render = plan.entries[0].item.url.resolvingSymlinksInPath().path
        let snapshot2 = LibraryUseSnapshot(openPaths: [render], isComplete: true)
        await #expect(throws: CleanupError.self) {
            try await coordinator.preflight(plan, useSnapshot: snapshot2)
        }
    }
}
