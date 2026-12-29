// [INPUT]: AtomicFileStore 的同步调度、actor 操作与临时档案。
// [OUTPUT]: 验证防抖写入顺序、取消及严格读改写的错误传播。
// [POS]: App 持久化回归测试，所有文件限于独立临时目录。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerApp

struct AtomicFileStoreOrderingTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("fcpc-order-\(UUID().uuidString)", isDirectory: true)

    private func makeStore() -> AtomicFileStore<Int> {
        AtomicFileStore(url: directory.appendingPathComponent("state.json"), debounce: .milliseconds(15))
    }

    // 在同一次 actor 执行中连续调用，确保异步入队的旧实现没有机会提前接收 schedule。
    private func scheduleThen(
        _ store: isolated AtomicFileStore<Int>,
        _ operation: @Sendable (isolated AtomicFileStore<Int>) throws -> Void
    ) rethrows {
        store.schedule(1)
        try operation(store)
    }

    @Test("schedule 后立即 save，旧值不能延迟覆盖新值")
    func saveSupersedesSchedule() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await scheduleThen(store) { try $0.save(2) }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await store.load() == 2)
    }

    @Test("update 从磁盘值开始，丢弃未落盘的调度")
    func updateSupersedesSchedule() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.save(9)
        try await scheduleThen(store) { store in
            try store.update { $0 = ($0 ?? 0) + 1 }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await store.load() == 10)
    }

    @Test("remove 后旧调度不能重建文件")
    func removeSupersedesSchedule() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.save(9)
        await scheduleThen(store) { $0.remove() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test("flush 立即写入最后一次同步调度的值")
    func flushIncludesLatestSchedule() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await scheduleThen(store) { store in
            store.schedule(2)
            try store.flush()
            #expect(store.load() == 2)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await store.load() == 2)
    }

    @Test("并发调度和取消旧任务后，新调度仍能自动落盘")
    func rescheduleAfterConcurrentCancellation() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<64 {
                group.addTask { store.schedule(index) }
            }
        }
        try await store.save(100)
        store.schedule(101)
        let deadline = ContinuousClock.now + .seconds(2)
        while await store.load() != 101, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await store.load() == 101)
    }

    @Test("严格更新允许创建新档案，并发修改不丢失，置空后可重复清除")
    func checkedUpdateLifecycle() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.updateChecked {
            #expect($0 == nil)
            $0 = 0
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    try await store.updateChecked { $0 = ($0 ?? 0) + 1 }
                }
            }
            try await group.waitForAll()
        }
        #expect(await store.load() == 16)
        try await scheduleThen(store) { store in
            try store.updateChecked { $0 = nil }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
        try await store.updateChecked { $0 = nil }
    }

    @Test("严格更新遇到损坏档案时保留原始字节", arguments: [AtomicFileFormat.json, .binaryPlist])
    func checkedUpdateRejectsCorruption(format: AtomicFileFormat) async throws {
        let store = AtomicFileStore<[Int]>(url: directory.appendingPathComponent("state"), format: format)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: store.url)
        store.schedule([1])
        await #expect(throws: DecodingError.self) {
            try await store.updateChecked {
                Issue.record("解码失败时不应调用 transform")
                $0 = [2]
            }
        }
        try await store.flush()
        #expect(try Data(contentsOf: store.url) == corrupt)
    }

    @Test("严格更新不会把读取失败或断开的链接当作空档案")
    func checkedUpdateRejectsUnreadablePath() async throws {
        let store = makeStore()
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        await #expect(throws: CocoaError.self) {
            try await store.updateChecked { _ in Issue.record("目录不是空档案") }
        }
        try FileManager.default.removeItem(at: store.url)
        let target = directory.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: store.url, withDestinationURL: target)
        await #expect(throws: CocoaError.self) {
            try await store.updateChecked { $0 = 2 }
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: store.url.path) == target.path)
    }

    @Test("严格更新时 transform 取消不改变档案，也不会恢复旧调度")
    func checkedUpdatePropagatesCancellation() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.save(9)
        await #expect(throws: CancellationError.self) {
            try await scheduleThen(store) { store in
                try store.updateChecked {
                    $0 = 2
                    throw CancellationError()
                }
            }
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await store.load() == 9)
    }

    @Test("严格更新删除失败会抛错，保留被换入的目录")
    func checkedUpdatePropagatesDeletionFailure() async throws {
        let store = makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.save(9)
        let original = directory.appendingPathComponent("original")
        await #expect(throws: POSIXError.self) {
            try await store.updateChecked { value in
                try FileManager.default.moveItem(at: store.url, to: original)
                try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
                value = nil
            }
        }
        #expect(try store.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    }
}
