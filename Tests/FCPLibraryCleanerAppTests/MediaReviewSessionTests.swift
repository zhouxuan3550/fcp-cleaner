// [INPUT]: 隔离的临时资源库、工作目录及离线目标。
// [OUTPUT]: 核对范围、只读边界、筛选、全量 CSV、取消和失效验证。
// [POS]: App 原片核对回归测试，不访问用户资源库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing
@testable import FCPLibraryCleanerApp

@MainActor
struct MediaReviewSessionTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var library: URL { root.appending(path: "长镜头.fcpbundle") }

    private func sample(_ count: Int = 1) throws {
        let fm = FileManager.default
        let event = library.appending(path: "=1+1")
        let media = event.appending(path: "Original Media")
        try fm.createDirectory(at: media, withIntermediateDirectories: true)
        try Data().write(to: library.appending(path: "CurrentVersion.flexolibrary"))
        try Data().write(to: event.appending(path: "CurrentVersion.fcpevent"))
        for i in 0..<count {
            try fm.createSymbolicLink(at: media.appending(path: "别名\(i).mov"),
                                       withDestinationURL: root.appending(path: "素材,场记\"\(i).mov"))
        }
    }

    @Test("导出全部 501 条且防公式、引号和逗号，筛选不会改变导出范围")
    func export() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try sample(501)
        let report = try OriginalMediaReview.inspect([.init(library)], destination: root)
        #expect(ReviewFilter.offline.rows(in: report, query: "别名30.mov").count == 1)
        #expect(ReviewFilter.missing.rows(in: report, query: "场记").count == 501)
        #expect(ReviewFilter.outside.rows(in: report, query: "").isEmpty)
        #expect(ReviewFilter.all.rows(in: report, query: "长镜头").count == 501)
        let text = String(decoding: try report.csv(), as: UTF8.self)
        #expect(text.components(separatedBy: "\r\n").count == 503)
        #expect(text.contains("\"'=1+1\""))
        #expect(text.contains("素材,场记\"\"500.mov"))
    }

    @Test("总览排除忽略库，单库限定范围，核对不修改勾选或剪辑保护")
    func scope() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try sample()
        let store = LibraryStore(restoreOnInit: false, cleanupHistory: CleanupHistoryStore(storageURL: root.appending(path: "h.json")))
        let a = LibraryRecord(url: library)
        let b = LibraryRecord(url: root.appending(path: "B.fcpbundle"))
        b.ignoredUntil = .distantFuture
        a.editingLock = true
        store.libraries = [a, b]
        store.batchSelectedIDs = [b.id]
        let initial = ReviewScope.read(store, only: nil)
        #expect(initial.map(\.id) == [a.id])
        #expect(ReviewScope.read(store, only: b.id).map(\.id) == [b.id])
        let session = MediaReviewSession()
        session.start(initial.map(\.library))
        try await wait(session)
        #expect(session.report?.rows.count == 1)
        #expect(store.batchSelectedIDs == [b.id] && a.editingLock && a.scanResult == nil)
        a.isScanning = true
        #expect(ReviewScope.read(store, only: nil) != initial)
        session.invalidate()
        #expect(session.report == nil && session.message != nil)
    }

    @Test("停止、目录失效和抢先重启后旧任务不回写")
    func replace() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try sample()
        let session = MediaReviewSession()
        session.start([.init(library)])
        session.invalidate()
        try await Task.sleep(for: .milliseconds(30))
        #expect(!session.running && session.report == nil && session.message != nil)
        session.start([.init(library)], destination: root.appending(path: "不存在"))
        try await wait(session)
        #expect(session.message != nil && session.report == nil)
        session.start([])
        session.start([.init(library)])
        try await wait(session)
        #expect(session.report?.rows.count == 1 && session.message == nil)
    }

    private func wait(_ session: MediaReviewSession) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while session.running && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!session.running)
    }
}
