// [INPUT]: VolumeFSEventsHub 排序路径路由表与真实临时目录上的 FSEventsLiveLease。
// [OUTPUT]: 验证按卷单流复用、路径匹配无短路、零泄漏注销与回调重入防死锁。
// [POS]: P1-3.3 单元测试套件；使用独立 Hub 实例避免与全局共享状态耦合。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CoreServices
import Foundation
import Synchronization
import Testing

@testable import FCPLibraryCleanerApp

struct VolumeFSEventsHubTests {
    @Test("normalizeRelativePath canonicalizes leading/trailing slashes and volume root")
    func pathNormalization() {
        #expect(VolumeFSEventsHub.normalizeRelativePath("") == "/")
        #expect(VolumeFSEventsHub.normalizeRelativePath("/") == "/")
        #expect(VolumeFSEventsHub.normalizeRelativePath("///") == "/")
        #expect(VolumeFSEventsHub.normalizeRelativePath("private/var/tmp/Lib/") == "/private/var/tmp/Lib")
        #expect(VolumeFSEventsHub.normalizeRelativePath("/private/var/tmp/Lib") == "/private/var/tmp/Lib")
        #expect(VolumeFSEventsHub.pathPrefixes(of: "/a/b/c") == ["/a", "/a/b", "/a/b/c"])
        #expect(VolumeFSEventsHub.pathPrefixes(of: "/") == ["/"])
    }

    @Test("unrelated first path in a batch does not short-circuit later matching events")
    func unrelatedEventDoesNotShortCircuitMatchingWatch() {
        var table = VolumeFSEventsHub.RouteTable()
        let hitsA = Mutex(0)
        let hitsB = Mutex(0)
        let idA = UUID()
        let idB = UUID()

        table.insert(paths: ["/Users/editor/Movies/ProjectA.fcpbundle"], watchID: idA) {
            hitsA.withLock { $0 += 1 }
        }
        table.insert(paths: ["/Users/editor/Movies/ProjectB.fcpbundle"], watchID: idB) {
            hitsB.withLock { $0 += 1 }
        }

        // 模拟真实全卷事件流：前面夹杂大量无关系统路径，后面才命中 ProjectA（且不带前导斜杠、带尾斜杠）。
        let batch: [(path: String, flags: FSEventStreamEventFlags)] = [
            ("private/var/log/system/", 0),
            ("Users/editor/Library/Caches/", 0),
            ("Users/editor/Movies/ProjectA.fcpbundle/Event/Render Files/", 0),
            ("Users/editor/Movies/ProjectA.fcpbundle/Event/Proxy Media/", 0),
        ]
        let callbacks = table.callbacks(for: batch)
        for notify in callbacks { notify() }

        #expect(hitsA.withLock { $0 } == 1)
        #expect(hitsB.withLock { $0 } == 0)
    }

    @Test("parent directory and sibling prefix boundaries are matched accurately")
    func ancestorDescendantAndSiblingBoundary() {
        var table = VolumeFSEventsHub.RouteTable()
        let hitsA = Mutex(0)
        let hitsA2 = Mutex(0)
        table.insert(paths: ["/Work/LibA"], watchID: UUID()) { hitsA.withLock { $0 += 1 } }
        table.insert(paths: ["/Work/LibA2"], watchID: UUID()) { hitsA2.withLock { $0 += 1 } }

        // 仅命中 LibA 的子目录，不得误伤同名兄弟前缀 LibA2。
        for cb in table.callbacks(for: [("Work/LibA/Render Files/", 0)]) { cb() }
        #expect(hitsA.withLock { $0 } == 1)
        #expect(hitsA2.withLock { $0 } == 0)

        // 父目录普通事件（如在 /Work 新增无关文件）不得误伤其下兄弟资源库。
        for cb in table.callbacks(for: [("Work/", 0)]) { cb() }
        #expect(hitsA.withLock { $0 } == 1)
        #expect(hitsA2.withLock { $0 } == 0)

        // 父目录树级失效（MustScanSubDirs / RootChanged）应同时命中其下两个观察者。
        let treeFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        for cb in table.callbacks(for: [("Work/", treeFlag)]) { cb() }
        #expect(hitsA.withLock { $0 } == 2)
        #expect(hitsA2.withLock { $0 } == 1)
    }

    @Test("HistoryDone is ignored while dropped/wrapped flags notify all watches")
    func specialFlagsHandling() {
        var table = VolumeFSEventsHub.RouteTable()
        let hits = Mutex(0)
        table.insert(paths: ["/Work/Lib"], watchID: UUID()) { hits.withLock { $0 += 1 } }

        let historyOnly = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)
        for cb in table.callbacks(for: [("Work/Lib/", historyOnly)]) { cb() }
        #expect(hits.withLock { $0 } == 0)

        for flag in [
            kFSEventStreamEventFlagUserDropped,
            kFSEventStreamEventFlagKernelDropped,
            kFSEventStreamEventFlagEventIdsWrapped,
        ] {
            let before = hits.withLock { $0 }
            for cb in table.callbacks(for: [("unrelated/path/", FSEventStreamEventFlags(flag))]) { cb() }
            #expect(hits.withLock { $0 } == before + 1)
        }
    }

    @Test("multiple libraries on the same volume share one stream and release it when all unwatched")
    func multiplexesPerVolumeAndReleasesCleanly() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("hub-mux-\(UUID().uuidString)", isDirectory: true)
        let libA = base.appendingPathComponent("A.fcpbundle", isDirectory: true)
        let libB = base.appendingPathComponent("B.fcpbundle", isDirectory: true)
        try fm.createDirectory(at: libA, withIntermediateDirectories: true)
        try fm.createDirectory(at: libB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try await Task.sleep(for: .seconds(2))

        let cpA = try #require(FSEventsCheckpoint.capture(libraryURL: libA))
        let cpB = try #require(FSEventsCheckpoint.capture(libraryURL: libB))

        let hub = VolumeFSEventsHub()
        let hitsA = Mutex(0)
        let hitsB = Mutex(0)

        var leaseA: FSEventsLiveLease?
        do {
            let opened: FSEventsLiveLease = try #require(
                await FSEventsLiveLease.open(checkpoint: cpA, libraryURL: libA, hub: hub) {
                    hitsA.withLock { $0 += 1 }
                }
            )
            leaseA = opened
        }
        var leaseB: FSEventsLiveLease?
        do {
            let opened: FSEventsLiveLease = try #require(
                await FSEventsLiveLease.open(checkpoint: cpB, libraryURL: libB, hub: hub) {
                    hitsB.withLock { $0 += 1 }
                }
            )
            leaseB = opened
        }

        // 同卷两个库必须复用为 1 条卷级流。
        #expect(leaseA != nil && leaseB != nil)
        #expect(hub.activeStreamCount == 1)

        try Data("a".utf8).write(to: libA.appendingPathComponent("file"))
        for _ in 0..<40 where hitsA.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(hitsA.withLock { $0 } > 0)
        #expect(hitsB.withLock { $0 } == 0)

        // 释放 A 后 B 仍存活，流数仍为 1 且 B 照常收事件。
        leaseA = nil
        #expect(leaseA == nil)
        #expect(hub.activeStreamCount == 1)

        try Data("b".utf8).write(to: libB.appendingPathComponent("file"))
        for _ in 0..<40 where hitsB.withLock({ $0 }) == 0 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(hitsB.withLock { $0 } > 0)

        // 最后一个 lease 释放后，卷级流立即归零。
        leaseB = nil
        #expect(leaseB == nil)
        #expect(hub.activeStreamCount == 0)
    }

    @Test("dropping the last lease synchronously inside onChange never deadlocks")
    func reentrantUnwatchInsideCallbackDoesNotDeadlock() async throws {
        let fm = FileManager.default
        let lib = fm.temporaryDirectory.appendingPathComponent("hub-reentrant-\(UUID().uuidString).fcpbundle", isDirectory: true)
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: lib) }
        try await Task.sleep(for: .seconds(1))

        let checkpoint = try #require(FSEventsCheckpoint.capture(libraryURL: lib))
        let hub = VolumeFSEventsHub()
        let holder = Mutex<FSEventsLiveLease?>(nil)
        let fired = Mutex(false)

        do {
            let opened = try #require(
                await FSEventsLiveLease.open(checkpoint: checkpoint, libraryURL: lib, hub: hub) {
                    // 在 FSEvents 回调线程内直接释放最后一个 lease，触发重入 unwatch + close。
                    holder.withLock { $0 = nil }
                    fired.withLock { $0 = true }
                }
            )
            holder.withLock { $0 = opened }
        }
        #expect(hub.activeStreamCount == 1)

        try Data("trigger".utf8).write(to: lib.appendingPathComponent("x"))
        for _ in 0..<40 where !fired.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(fired.withLock { $0 })
        #expect(hub.activeStreamCount == 0)
    }
}
