// [INPUT]: 本次选中的资源库与卷身份、可选的副本目录和原片目录。
// [OUTPUT]: 逐链接的实时依赖、同名候选、内容比对结果和未核实范围。
// [POS]: 按需只读核对，不复用截断的断链摘要，不写扫描结果、不参与清理。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation

public enum OriginalMediaReview {
    public struct Library: Sendable, Equatable {
        public let url: URL
        let volumeID: String?
        public init(_ url: URL, volumeID: String? = nil) {
            self.url = url
            self.volumeID = volumeID
        }
    }

    public enum Availability: String, Sendable {
        case online, offline, directory, unknown
    }

    public enum Result: String, Sendable {
        case unchecked, notFound, candidate, ambiguous, identical, different, sameFile, uncertain
    }

    public struct Row: Sendable, Identifiable {
        public let library: URL
        public let event: String?
        public let link: URL
        public let target: URL?
        public let availability: Availability
        public let isDirectoryLink: Bool
        fileprivate var resolvedTarget: URL? = nil
        public fileprivate(set) var candidates: [URL] = []
        public fileprivate(set) var result = Result.unchecked
        public fileprivate(set) var outsideDestination: Bool?
        public var id: URL { link }
        public var name: String { target?.lastPathComponent ?? link.lastPathComponent }
    }

    public struct Report: Sendable {
        public let libraries: [Library]
        public let destination: URL?
        public let originals: URL?
        fileprivate let copyIdentity: ReviewFolder?
        public fileprivate(set) var rows: [Row] = []
        public fileprivate(set) var unreadable: [URL] = []
        public fileprivate(set) var filesChecked = 0
        public fileprivate(set) var searchIncomplete = false
        public fileprivate(set) var finishedAt = Date()
    }

    public enum Progress: Sendable {
        case inventory(Int)
        case searching(Int)
        case comparing(Int, Int)
        case reading(Int, Int, Int64, Int64)
    }

    public enum Failure: Error { case invalidFolder, changedFolder }

    /// 每轮都重新读取链接。即使缓存只保留了 200 条，也能覆盖后面的链接。
    public static func inspect(
        _ libraries: [Library], destination: URL? = nil, originals: URL? = nil,
        matching previous: Report? = nil, progress: @Sendable (Progress) -> Void = { _ in }
    ) throws -> Report {
        try Task.checkCancellation()
        let copies = try destination.map { try ReviewFolder($0) }
        let sources = try originals.map { try ReviewFolder($0) }
        if let previous, previous.copyIdentity != copies { throw Failure.changedFolder }
        var report = Report(libraries: libraries, destination: copies?.url, originals: sources?.url, copyIdentity: copies)
        progress(.inventory(0))
        var throttle = ContinuousClock.now
        func due() -> Bool {
            guard throttle.duration(to: .now) >= .milliseconds(120) else { return false }
            throttle = .now
            return true
        }
        for library in libraries {
            try Task.checkCancellation()
            guard let root = try? ReviewFolder(library.url, library: true),
                  library.volumeID == nil || root.volumeID == library.volumeID,
                  root.hasRegularFile(FCPStructureRules.libraryDatabaseName)
            else {
                report.unreadable.append(library.url)
                continue
            }
            let start = report.rows.count
            var events: [URL] = []
            try root.list(root.url, issue: { report.unreadable.append($0) }) { url, metadata in
                guard metadata.st_mode & S_IFMT == S_IFDIR else { return }
                let marker = url.appendingPathComponent(FCPStructureRules.eventDatabaseName, isDirectory: false)
                var info = stat()
                if lstat(marker.path, &info) == 0 {
                    if info.st_mode & S_IFMT == S_IFREG { events.append(url) }
                    else { report.unreadable.append(marker) }
                } else if errno != ENOENT { report.unreadable.append(marker) }
            }
            for base in [root.url] + events {
                try Task.checkCancellation()
                let media = base.appendingPathComponent(FCPStructureRules.originalMediaName, isDirectory: true)
                var info = stat()
                guard lstat(media.path, &info) == 0 else {
                    if errno != ENOENT { report.unreadable.append(media) }
                    continue
                }
                let event = base == root.url ? nil : base.lastPathComponent
                func capture(_ link: URL, directory: Bool) {
                    if let row = readLink(root: root, event: event, link: link, directory: directory) {
                        report.rows.append(row)
                        if due() { progress(.inventory(report.rows.count)) }
                    }
                }
                switch info.st_mode & S_IFMT {
                case S_IFLNK: capture(media, directory: true)
                case S_IFDIR:
                    try root.walk(media, issue: { report.unreadable.append($0) }) { url, metadata in
                        if metadata.st_mode & S_IFMT == S_IFLNK { capture(url, directory: false) }
                        if due() { progress(.inventory(report.rows.count)) }
                    }
                default: report.unreadable.append(media)
                }
            }
            if !root.isCurrent {
                report.rows.removeSubrange(start...)
                report.unreadable.append(library.url)
            }
        }
        try Task.checkCancellation()
        report.rows.sort { $0.link.path < $1.link.path }
        if let copies {
            let needed = Set(report.rows.lazy.filter { !$0.isDirectoryLink && $0.availability != .unknown && $0.target != nil }.map(\.name))
            var index: [String: [URL]] = [:]
            var snapshot = ReviewIndexSnapshot()
            progress(.searching(0))
            if !needed.isEmpty {
                try copies.walk(copies.url, issue: {
                    report.searchIncomplete = true
                    report.unreadable.append($0)
                }, onDirectory: { snapshot.capture($0, $1) }) { url, metadata in
                    guard metadata.st_mode & S_IFMT == S_IFREG else { return }
                    report.filesChecked += 1
                    if due() { progress(.searching(report.filesChecked)) }
                    let name = url.lastPathComponent
                    if needed.contains(name) {
                        snapshot.capture(url, metadata)
                        index[name, default: []].append(url)
                    }
                }
            }
            for key in index.keys.filter({ (index[$0]?.count ?? 0) > 1 }) {
                try Task.checkCancellation()
                index[key]?.sort { $0.path < $1.path }
            }
            if sources != nil {
                progress(.comparing(0, report.rows.count))
                try snapshot.validate()
            }
            guard copies.isCurrent, sources?.isCurrent != false else { throw Failure.changedFolder }
            for i in report.rows.indices {
                try Task.checkCancellation()
                var row = report.rows[i]
                guard let target = row.target else {
                    report.rows[i].result = .uncertain
                    continue
                }
                row.outsideDestination = !copies.contains(target) || row.resolvedTarget.map { !copies.contains($0) } == true
                if row.availability == .unknown {
                    row.result = .uncertain
                } else if !row.isDirectoryLink {
                    row.candidates = index[row.name] ?? []
                    if row.candidates.count > 1 {
                        row.result = .ambiguous
                    } else if report.searchIncomplete {
                        row.result = .uncertain
                    } else if let candidate = row.candidates.first {
                        row.result = .candidate
                        if let sources, row.availability == .online, sources.contains(target) {
                            row.result = try ReviewComparison.compare(target, candidate, sources: sources, copies: copies) { read, size in
                                if due() { progress(.reading(i + 1, report.rows.count, read, size)) }
                            }
                        }
                    } else {
                        row.result = .notFound
                    }
                }
                report.rows[i] = row
                if sources != nil && due() { progress(.comparing(i + 1, report.rows.count)) }
            }
            try snapshot.validate()
            guard copies.isCurrent, sources?.isCurrent != false else { throw Failure.changedFolder }
        }
        try Task.checkCancellation()
        report.finishedAt = Date()
        return report
    }

    private static func readLink(root: ReviewFolder, event: String?, link: URL, directory: Bool) -> Row? {
        guard let text = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), !text.isEmpty else {
            return Row(library: root.url, event: event, link: link, target: nil, availability: .unknown, isDirectoryLink: directory)
        }
        // 原始目标保留给用户。仅为判定归属读取真实路径，不根据解析结果打开文件。
        // 先让文件系统处理「软链接/..」，避免纯字符串消去 .. 后读到另一个同名文件。
        let raw = text.hasPrefix("/") ? text : link.deletingLastPathComponent().path + "/" + text
        let target = ReviewFolder.normalized(URL(fileURLWithPath: raw, isDirectory: false).standardized)
        var info = stat()
        let availability: Availability
        var folder = directory
        var actual: URL?
        if lstat(raw, &info) != 0 {
            availability = errno == ENOENT || errno == ENOTDIR ? .offline : .unknown
        } else if let canonical = realpath(raw, nil) {
            defer { free(canonical) }
            let resolved = URL(fileURLWithFileSystemRepresentation: canonical, isDirectory: false, relativeTo: nil)
            actual = resolved
            if !directory && root.contains(resolved) && root.contains(target) { return nil }
            if directory || info.st_mode & S_IFMT == S_IFDIR {
                folder = true
                availability = info.st_mode & S_IFMT == S_IFDIR ? .directory : .unknown
            } else if info.st_mode & S_IFMT == S_IFREG, target.path == resolved.path,
                      ReviewFolder.permitsMedia(target), access(target.path, R_OK) == 0 {
                availability = .online
            } else {
                availability = .unknown
            }
        } else {
            availability = .unknown
        }
        return Row(library: root.url, event: event, link: link, target: target, availability: availability,
                   isDirectoryLink: folder, resolvedTarget: actual)
    }
}
