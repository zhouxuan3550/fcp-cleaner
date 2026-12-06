// [INPUT]: 临时多 Event 资源库与 CleanupEngine 的取消传播链路。
// [OUTPUT]: 验证取消在条目边界停止并返回已完成部分的结果（不丢数据）。
// [POS]: Core 清理取消回归测试；只使用临时资源库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerCore

struct CleanupCancellationTests {
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()

        private var fired = false
        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fired
        }

        func fire() {
            lock.lock()
            fired = true
            lock.unlock()
        }
    }

    @Test("cancelling mid-cleanup returns partial result and keeps remaining entries on disk")

    func cancelReturnsPartialResult() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcp-cleanup-cancel-\(UUID().uuidString)", isDirectory: true)
        let library = base.appendingPathComponent("CancelLib.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        // 40 个 Event 各带一个 Render Files 候选：取消后必有剩余条目。
        for index in 0..<40 {
            let event = library.appendingPathComponent("Event \(index)")

            let render = event.appendingPathComponent("Render Files")
            try FileManager.default.createDirectory(at: render, withIntermediateDirectories: true)
            try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
            try Data(repeating: 0x52, count: 64 * 1024).write(to: render.appendingPathComponent("render.mov"))
        }
        defer { try? FileManager.default.removeItem(at: base) }

        let scan = try await LibraryScanner().scan(libraryURL: library)

        let plan = try CleanupPlan(scanResult: scan, categories: Set(CacheCategory.cleanableCases))
        #expect(plan.entries.count == 40)

        let firstProgress = OnceFlag()

        let engine = CleanupEngine(isLibraryInUse: { _ in false })

        let task = Task {
            try await engine.execute(plan: plan) { completed, _ in
                if completed >= 1 { firstProgress.fire() }
            }
        }
        while !firstProgress.value {
            try await Task.sleep(for: .milliseconds(2))
        }
        task.cancel()

        let result = try await task.value

        #expect(result.wasCancelled)
        #expect(!result.movedToTrash.isEmpty)
        #expect(result.movedToTrash.count < plan.entries.count)
        #expect(result.errors.isEmpty)
        // 已完成的条目真实离开原路径；未完成的条目原样保留。
        let remainingOnDisk = plan.entries.filter { FileManager.default.fileExists(atPath: $0.item.url.path) }
        #expect(remainingOnDisk.count == plan.entries.count - result.movedToTrash.count)
        // 部分结果可重建剩余计划（中断恢复同一安全模型）。
        let retry = plan.retryingItemsNotCompleted(in: result)
        #expect(retry?.entries.count == remainingOnDisk.count)
    }
}
