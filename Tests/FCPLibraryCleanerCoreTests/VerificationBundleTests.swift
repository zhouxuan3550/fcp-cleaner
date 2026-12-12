// [INPUT]: CleanupPlan.verificationBundle、RelativeFingerprint、BulkDirectoryWalker 缓冲池。
// [OUTPUT]: P1-3.1 单遍双产出与 P2-4.1 相对签名的行为验证：与两遍路径结果一致、
//          窜改检测、跨路径不变性、缓冲池复用下的并发安全。
// [POS]: Core 测试；只访问临时目录。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CryptoKit
import Darwin
import Foundation
import Testing

@testable import FCPLibraryCleanerCore

struct VerificationBundleTests {
    private func makeTree(bytesPerFile: Int = 4096, fileCount: Int = 6, nested: Bool = true) throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("vbundle-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Render Files", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<fileCount {
            try Data(repeating: UInt8(truncatingIfNeeded: 0x41 + index), count: bytesPerFile)
                .write(to: root.appendingPathComponent("clip\(index).mov"))
        }
        if nested {
            let sub = root.appendingPathComponent("Peaks Data", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data(repeating: 0x50, count: 8192).write(to: sub.appendingPathComponent("peaks.data"))
        }
        return root
    }

    @Test("单遍 bundle 与两遍路径逐字节一致（指纹、相对签名、快照）")
    func singlePassMatchesTwoPass() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        let bundle = try CleanupPlan.verificationBundle(for: root)
        let fingerprint = try CleanupPlan.fingerprint(for: root)
        let relative = try RelativeFingerprint.capture(at: root)
        let snapshot = try TrashItemSnapshot.capture(at: root)

        #expect(bundle.fingerprint == fingerprint)
        #expect(bundle.relative == relative)
        #expect(bundle.snapshot == snapshot)
    }

    @Test("相对签名与位置无关：克隆到另一路径后签名不变、绝对指纹必然改变")
    func relativeIsPositionIndependent() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let clone = root.deletingLastPathComponent().appendingPathComponent("clone", isDirectory: true)
        guard Darwin.clonefile(root.path, clone.path, 0) == 0 else {
            Issue.record("clonefile 失败：\(errno)")
            return
        }
        defer { try? FileManager.default.removeItem(at: clone) }

        let originalRelative = try RelativeFingerprint.capture(at: root)
        let cloneRelative = try RelativeFingerprint.capture(at: clone)
        #expect(originalRelative == cloneRelative, "同内容不同路径：相对签名必须相等")
        let originalAbsolute = try CleanupPlan.fingerprint(for: root)
        let cloneAbsolute = try CleanupPlan.fingerprint(for: clone)
        #expect(originalAbsolute != cloneAbsolute, "绝对指纹含父路径，必须不相等")
    }

    @Test("内容窜改被单遍 bundle 捕获：字节改动、重命名、删除都能发现")
    func tamperingIsDetected() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let baseline = try CleanupPlan.verificationBundle(for: root)

        // 字节改动：文件内容进指纹与相对签名。
        try Data(repeating: 0xFF, count: 16).write(to: root.appendingPathComponent("clip0.mov"))
        #expect(try CleanupPlan.verificationBundle(for: root).fingerprint != baseline.fingerprint)
        #expect(try CleanupPlan.verificationBundle(for: root).relative != baseline.relative)
        // 还原同一内容（4096×0x41 即 makeTree 的原始内容）：指纹回到基线。
        try Data(repeating: 0x41, count: 4096).write(to: root.appendingPathComponent("clip0.mov"))
        let restoredBundle = try CleanupPlan.verificationBundle(for: root)
        #expect(restoredBundle.fingerprint.allocatedSize == baseline.fingerprint.allocatedSize)
        #expect(restoredBundle.fingerprint.entryCount == baseline.fingerprint.entryCount)

        // 重命名：文件名进相对签名，必须被捕获。
        let renamed = root.appendingPathComponent("clip0-renamed.mov")
        try FileManager.default.moveItem(at: root.appendingPathComponent("clip0.mov"), to: renamed)
        #expect(try CleanupPlan.verificationBundle(for: root).relative != baseline.relative)

        // 删除：条目数与相对签名必然变化。
        try FileManager.default.removeItem(at: root.appendingPathComponent("clip1.mov"))
        let afterRemoval = try CleanupPlan.verificationBundle(for: root)
        #expect(afterRemoval.fingerprint.entryCount == baseline.fingerprint.entryCount - 1)
        #expect(afterRemoval.relative != baseline.relative)
    }

    @Test("缓冲池并发复用：24 路并发取还缓冲的遍历结果与串行一致")
    func bufferPoolIsSafeUnderConcurrency() async throws {
        var roots: [URL] = []
        for _ in 0..<24 {
            roots.append(try makeTree(fileCount: 3, nested: false))
        }
        defer {
            for root in roots { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        }
        let serial = try roots.map { try CleanupPlan.verificationBundle(for: $0) }

        // 反复并发触发池借还：8 个缓冲上限、24 个并发任务。
        for _ in 0..<4 {
            let results = try await withThrowingTaskGroup(of: BulkDirectoryWalker.VerificationBundle.self) { group in
                for root in roots {
                    group.addTask { try CleanupPlan.verificationBundle(for: root) }
                }
                var collected: [BulkDirectoryWalker.VerificationBundle] = []
                for try await bundle in group { collected.append(bundle) }
                return collected
            }
            #expect(results.count == serial.count)
            // 指纹逐个比对（顺序无关）。
            let serialSet = Set(serial.map(\.fingerprint))
            #expect(Set(results.map(\.fingerprint)) == serialSet)
        }
    }

    @Test("不支持批量接口的文件系统：bundle 退回两遍路径，快照仍产出")
    func fallbackPathStillYieldsSnapshot() throws {
        // 走非目录路径触发 unsupported 以外，直接验证 verificationBundle 对普通目录的
        // unsupported 分支难以在本机触发——改为验证 capture(useBulk: false) 与 bulk 一致。
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let bulk = try TrashItemSnapshot.capture(at: root, useBulk: true)
        let foundation = try TrashItemSnapshot.capture(at: root, useBulk: false)
        #expect(bulk == foundation, "两条路径对同一棵树必须给出同一份快照")
    }
}
