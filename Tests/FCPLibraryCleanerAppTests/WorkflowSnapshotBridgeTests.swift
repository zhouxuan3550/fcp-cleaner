// [INPUT]: WorkflowLibrarySnapshot 样本与临时 JSON 存储路径。
// [OUTPUT]: 验证 P3-5.2 共享只读快照的写入、按标准化路径查询与缺失文件降级。
// [POS]: App 层 Workflow Extension 2.0 桥接测试。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerApp

struct WorkflowSnapshotBridgeTests {
    @Test("upsert and loadSnapshot round-trip by standardized path and return nil when missing")
    func snapshotRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-wf-snap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = dir.appendingPathComponent("WorkflowSnapshots.json")
        let lib = dir.appendingPathComponent("Film.fcpbundle", isDirectory: true)

        #expect(WorkflowSnapshotBridge.loadSnapshot(for: lib, storageURL: storage) == nil)

        let snap = WorkflowLibrarySnapshot(
            libraryPath: lib.path,
            totalAllocatedSize: 10_000_000_000,
            cleanableSize: 3_500_000_000,
            renderBytes: 2_000_000_000,
            proxyBytes: 1_000_000_000,
            optimizedBytes: 500_000_000,
            externalSymlinkCount: 12,
            brokenSymlinkCount: 1,
            lastScannedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        WorkflowSnapshotBridge.upsertSynchronously(snap, storageURL: storage)

        let loaded = try #require(WorkflowSnapshotBridge.loadSnapshot(for: lib, storageURL: storage))
        #expect(loaded == snap)
    }
}
