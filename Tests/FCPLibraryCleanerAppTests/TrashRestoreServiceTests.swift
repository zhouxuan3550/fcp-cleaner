// [INPUT]: 临时资源库、注入的模拟废纸篓与真实目录树快照。
// [OUTPUT]: 普通恢复的身份、候选边界与独占移动回归测试。
// [POS]: App 层 TrashRestoreService 测试，不访问系统废纸篓。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization
import Testing

@testable import FCPLibraryCleanerApp

struct TrashRestoreServiceTests {
    private struct Fixture {
        let base: URL
        var library: URL { base.appendingPathComponent("Sample.fcpbundle", isDirectory: true) }
        var event: URL { library.appendingPathComponent("Event", isDirectory: true) }
        var target: URL { event.appendingPathComponent("Render Files", isDirectory: true) }
        var trash: URL { base.appendingPathComponent("trash", isDirectory: true) }
        var source: URL { trash.appendingPathComponent("Render Files 2", isDirectory: true) }

        func record(source: URL? = nil, target: URL? = nil) throws -> CleanupHistoryFile {
            let url = source ?? self.source
            return CleanupHistoryFile(originalURL: target ?? self.target, trashURL: url, snapshot: try TrashItemSnapshot.capture(at: url))
        }

        func restore(_ item: CleanupHistoryFile) throws {
            let volume = try #require(CleanupRun.volume(library))
            try TrashRestoreService.restore(item, libraryURL: library, libraryVolume: volume, trashRoot: { _ in trash })
        }
    }

    private func withFixture(_ run: (Fixture) throws -> Void) throws {
        let manager = FileManager.default
        let fixture = Fixture(base: manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        try manager.createDirectory(at: fixture.base, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: fixture.base) }
        try manager.createDirectory(at: fixture.event, withIntermediateDirectories: true)
        try Data().write(to: fixture.library.appendingPathComponent(FCPStructureRules.libraryDatabaseName))
        try Data().write(to: fixture.event.appendingPathComponent(FCPStructureRules.eventDatabaseName))
        try manager.createDirectory(at: fixture.source, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: fixture.source.appendingPathComponent("clip"))
        try run(fixture)
    }

    @Test(
        "同卷恢复保留目录身份，支持库级、Event、低价值和当前外置缓存",
        arguments: [
            "Event/Render Files", "Shared Proxy Media", "Event/Render Files/Peaks Data", "external/Event/Transcoded Media/Proxy Media",
        ])
    func validCandidate(path: String) throws {
        try withFixture { fixture in
            let external = path.hasPrefix("external/")
            let cache = fixture.base.appendingPathComponent("Sample.fcpcache", isDirectory: true)
            let root = external ? cache : fixture.library
            let target = root.appendingPathComponent(String(path.dropFirst(external ? "external/".count : 0)), isDirectory: true)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if external {
                try FileManager.default.createSymbolicLink(
                    at: fixture.library.appendingPathComponent(FCPStructureRules.cacheLinkName), withDestinationURL: cache)
            }
            let item = try fixture.record(target: target)
            try fixture.restore(item)
            #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
            #expect(try TrashItemSnapshot.capture(at: target) == item.snapshot)
        }
    }

    @Test("同名替换保留新旧两份目录")
    func replacement() throws {
        try withFixture { fixture in
            let item = try fixture.record()
            let saved = fixture.trash.appendingPathComponent("saved", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.source, to: saved)
            try FileManager.default.copyItem(at: saved, to: fixture.source)
            let replacement = try TrashItemSnapshot.capture(at: fixture.source)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: saved) == item.snapshot)
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == replacement)
            #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        }
    }

    @Test("无快照、卷标识不符或子项已变更均不可恢复")
    func invalidSnapshot() throws {
        try withFixture { fixture in
            let item = try fixture.record()
            let legacy = CleanupHistoryFile(originalURL: fixture.target, trashURL: fixture.source)
            #expect(throws: (any Error).self) { try fixture.restore(legacy) }

            let data = try JSONEncoder().encode(item.snapshot)
            var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            fields["device"] = try #require(item.snapshot).device ^ 1
            let wrongDevice = try JSONDecoder().decode(TrashItemSnapshot.self, from: JSONSerialization.data(withJSONObject: fields))
            let mismatched = CleanupHistoryFile(originalURL: fixture.target, trashURL: fixture.source, snapshot: wrongDevice)
            #expect(throws: (any Error).self) { try fixture.restore(mismatched) }

            try Data("modified".utf8).write(to: fixture.source.appendingPathComponent("clip"))
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip")) == Data("modified".utf8))
            #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        }
    }

    @Test("快照正确也只接受注入根的直属目录", arguments: ["outside", "trash/nested/item"])
    func wrongTrashParent(path: String) throws {
        try withFixture { fixture in
            let source = fixture.base.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let item = try fixture.record(source: source)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: source) == item.snapshot)
            #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        }
    }

    @Test(
        "受保护目录、其他库、嵌套或无数据库的 Event 均不可写入",
        arguments: [
            "Sample.fcpbundle/Event/Original Media", "Sample.fcpbundle/Event/Analysis Files", "Other.fcpbundle/Event/Render Files",
            "Sample.fcpbundle/Event/Nested/Render Files", "Sample.fcpbundle/Unknown/Render Files",
        ])
    func invalidTarget(path: String) throws {
        try withFixture { fixture in
            let target = fixture.base.appendingPathComponent(path, isDirectory: true)
            let parent = target.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if parent.lastPathComponent != "Unknown" {
                try Data().write(to: parent.appendingPathComponent(FCPStructureRules.eventDatabaseName))
            }
            let item = try fixture.record(target: target)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test("拒绝经由符号链接跳出库的白名单路径")
    func redirectedParent() throws {
        try withFixture { fixture in
            let link = fixture.event.appendingPathComponent("Transcoded Media", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.base)
            let target = link.appendingPathComponent("Proxy Media", isDirectory: true)
            let item = try fixture.record(target: target)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            #expect(!FileManager.default.fileExists(atPath: fixture.base.appendingPathComponent("Proxy Media").path))
        }
    }

    @Test("即使内容快照一致也拒绝被换成链接的废纸篓根")
    func redirectedTrashRoot() throws {
        try withFixture { fixture in
            let item = try fixture.record()
            let moved = fixture.base.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.moveItem(at: fixture.trash, to: moved)
            try FileManager.default.createSymbolicLink(at: fixture.trash, withDestinationURL: moved)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        }
    }

    @Test("外置缓存仍在原卷，但资源库已换盘时拒绝恢复")
    func libraryVolumeChanged() throws {
        try withFixture { fixture in
            let cache = fixture.base.appendingPathComponent("Old.fcpcache", isDirectory: true)
            let link = fixture.library.appendingPathComponent(FCPStructureRules.cacheLinkName)
            let target = cache.appendingPathComponent("Shared Render Files", isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: cache)
            let item = try fixture.record(target: target)
            #expect(throws: (any Error).self) {
                try TrashRestoreService.restore(
                    item, libraryURL: fixture.library, libraryVolume: "other", trashRoot: { _ in fixture.trash })
            }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            try fixture.restore(item)
            #expect(try TrashItemSnapshot.capture(at: target) == item.snapshot)
        }
    }

    @Test("外置缓存改指向后不写入旧缓存")
    func redirectedCache() throws {
        try withFixture { fixture in
            let old = fixture.base.appendingPathComponent("Old.fcpcache", isDirectory: true)
            let current = fixture.base.appendingPathComponent("Current.fcpcache", isDirectory: true)
            let link = fixture.library.appendingPathComponent(FCPStructureRules.cacheLinkName)
            let target = old.appendingPathComponent("Shared Render Files", isDirectory: true)
            let manager = FileManager.default
            try manager.createDirectory(at: old, withIntermediateDirectories: false)
            try manager.createDirectory(at: current, withIntermediateDirectories: false)
            try manager.createSymbolicLink(at: link, withDestinationURL: old)
            let item = try fixture.record(target: target)
            try manager.moveItem(at: link, to: fixture.base.appendingPathComponent("old-link"))
            try manager.createSymbolicLink(at: link, withDestinationURL: current)
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            #expect(!manager.fileExists(atPath: target.path))
            #expect(try manager.contentsOfDirectory(atPath: current.path).isEmpty)
        }
    }

    @Test("两个同名目标仅允许一次恢复，另一份原封保留")
    func concurrentConflict() throws {
        try withFixture { fixture in
            let other = fixture.trash.appendingPathComponent("Other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            let items = try [fixture.record(), fixture.record(source: other)]
            let successes = Mutex<[Int]>([])
            DispatchQueue.concurrentPerform(iterations: items.count) { index in
                if (try? fixture.restore(items[index])) != nil {
                    successes.withLock { $0.append(index) }
                }
            }
            let winners = successes.withLock { $0 }
            try #require(winners.count == 1)
            let winner = winners[0]
            let remaining = items[1 - winner]
            #expect(try TrashItemSnapshot.capture(at: fixture.target) == items[winner].snapshot)
            #expect(try TrashItemSnapshot.capture(at: remaining.trashURL) == remaining.snapshot)
        }
    }

    @Test("已占用的目录和悬空链接均不可覆盖", arguments: [false, true])
    func conflict(danglingLink: Bool) throws {
        try withFixture { fixture in
            let item = try fixture.record()
            let manager = FileManager.default
            let missing = fixture.base.appendingPathComponent("missing")
            if danglingLink {
                try manager.createSymbolicLink(at: fixture.target, withDestinationURL: missing)
            } else {
                try manager.createDirectory(at: fixture.target, withIntermediateDirectories: false)
                try Data("new".utf8).write(to: fixture.target.appendingPathComponent("clip"))
            }
            #expect(throws: (any Error).self) { try fixture.restore(item) }
            #expect(try TrashItemSnapshot.capture(at: fixture.source) == item.snapshot)
            if danglingLink {
                #expect(try manager.destinationOfSymbolicLink(atPath: fixture.target.path) == missing.path)
            } else {
                #expect(try Data(contentsOf: fixture.target.appendingPathComponent("clip")) == Data("new".utf8))
            }
        }
    }
}
