// [INPUT]: 原片核对当前轮的目录 URL 与待比较的两个文件。
// [OUTPUT]: 同卷、不穿透软链接的只读目录遍历与逐字节比对。
// [POS]: OriginalMediaReview 的私有文件系统边界。没有写权限或持久状态。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation

struct ReviewFolder: Sendable, Equatable {
    let url: URL
    let volumeID: String?
    let device: dev_t
    let inode: ino_t

    // 仅展开系统别名，不能通过 resolvingSymlinksInPath 放宽用户选择范围。
    static func normalized(_ url: URL) -> URL {
        let path = url.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path == "/tmp" || path == "/var" {
            return URL(fileURLWithPath: "/private" + path, isDirectory: url.hasDirectoryPath)
        }
        return url
    }

    init(_ input: URL, library: Bool = false) throws {
        let url = Self.normalized(input)
        let components = url.pathComponents
        guard input.isFileURL, (input.host ?? "").isEmpty, !input.path.utf8.contains(0),
              !components.contains(".."), !components.contains("."),
              library ? url.pathExtension.lowercased() == "fcpbundle" : !components.contains(where: Self.excluded)
        else { throw OriginalMediaReview.Failure.invalidFolder }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw OriginalMediaReview.Failure.invalidFolder }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw OriginalMediaReview.Failure.invalidFolder }
        self.url = URL(fileURLWithPath: url.path, isDirectory: true)
        volumeID = try? self.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        device = info.st_dev
        inode = info.st_ino
    }

    var isCurrent: Bool {
        guard let live = try? Self(url, library: url.pathExtension.lowercased() == "fcpbundle") else { return false }
        return live.inode == inode && live.device == device && live.volumeID == volumeID
    }

    func contains(_ child: URL) -> Bool {
        let prefix = url.path == "/" ? "/" : url.path + "/"
        return (child.path.utf8.elementsEqual(url.path.utf8) || child.path.utf8.starts(with: prefix.utf8))
            && !child.pathComponents.contains("..")
    }

    func hasRegularFile(_ name: String) -> Bool {
        var info = stat()
        return lstat(url.appendingPathComponent(name, isDirectory: false).path, &info) == 0
            && info.st_dev == device && info.st_mode & S_IFMT == S_IFREG
    }

    static func permitsMedia(_ url: URL) -> Bool {
        !url.pathComponents.contains(where: excluded)
    }

    private static func excluded(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".fcpbundle") || lower.hasSuffix(".fcpcache") || lower == ".trashes"
            || lower == ".trash" || lower == "backups.backupdb"
            || [".flexolibrary", ".fcpevent", ".fcpproject"].contains { lower.hasSuffix($0) }
    }

    func walk(
        _ start: URL, issue: (URL) -> Void, onDirectory: (URL, stat) -> Void = { _, _ in },
        visit: (URL, stat) -> Void
    ) throws {
        var pending = [start]
        while let parent = pending.popLast() {
            try list(parent, issue: issue, onDirectory: onDirectory) { child, info in
                if info.st_mode & S_IFMT == S_IFDIR { pending.append(child) }
                else { visit(child, info) }
            }
        }
    }

    /// 每次只持有一个目录流。切盘、无法读取、遍历途中消失都让调用方降级结果。
    func list(
        _ parent: URL, issue: (URL) -> Void, onDirectory: (URL, stat) -> Void = { _, _ in },
        visit: (URL, stat) -> Void
    ) throws {
        try Task.checkCancellation()
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { issue(parent); return }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, let stream = fdopendir(fd) else {
            close(fd)
            issue(parent)
            return
        }
        defer { closedir(stream) }
        onDirectory(parent, info)
        let isLibrary = url.pathExtension.lowercased() == "fcpbundle"
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { issue(parent) }
                break
            }
            guard entry.pointee.d_name.0 != 46 else { continue }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { issue(parent); continue }
            if !isLibrary, Self.excluded(name) { continue }
            var child = stat()
            guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0, child.st_dev == device else {
                issue(parent.appendingPathComponent(name, isDirectory: false))
                continue
            }
            let kind = child.st_mode & S_IFMT
            visit(parent.appendingPathComponent(name, isDirectory: kind == S_IFDIR), child)
        }
    }
}

/// 只记已遍历目录和命中文件。空目录后来出现同名文件时也必须让旧索引失效。
struct ReviewIndexSnapshot {
    private var entries: [(URL, stat)] = []

    mutating func capture(_ url: URL, _ info: stat) {
        entries.append((url, info))
    }

    static func unchanged(_ old: stat, _ live: stat) -> Bool {
        old.st_dev == live.st_dev && old.st_ino == live.st_ino && old.st_size == live.st_size
            && old.st_mode == live.st_mode
            && old.st_mtimespec.tv_sec == live.st_mtimespec.tv_sec
            && old.st_mtimespec.tv_nsec == live.st_mtimespec.tv_nsec
            && old.st_ctimespec.tv_sec == live.st_ctimespec.tv_sec
            && old.st_ctimespec.tv_nsec == live.st_ctimespec.tv_nsec
    }

    func validate() throws {
        for (url, expected) in entries {
            try Task.checkCancellation()
            var live = stat()
            guard lstat(url.path, &live) == 0, Self.unchanged(expected, live) else {
                throw OriginalMediaReview.Failure.changedFolder
            }
        }
    }
}

enum ReviewComparison {
    private struct File {
        let handle: FileHandle
        let url: URL
        let info: stat

        init?(_ input: URL, in folder: ReviewFolder) {
            let url = ReviewFolder.normalized(input)
            guard folder.contains(url), ReviewFolder.permitsMedia(url) else { return nil }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == folder.device,
                  info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                close(fd)
                return nil
            }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            self.url = url
            self.info = info
        }

        func unchanged(in folder: ReviewFolder) -> Bool {
            guard let current = File(url, in: folder)?.info else { return false }
            return ReviewIndexSnapshot.unchanged(info, current)
        }
    }

    static func compare(
        _ source: URL, _ copy: URL, sources: ReviewFolder, copies: ReviewFolder,
        onChunk: (Int64, Int64) -> Void
    ) throws -> OriginalMediaReview.Result {
        guard let a = File(source, in: sources), let b = File(copy, in: copies) else { return .uncertain }
        guard a.info.st_dev != b.info.st_dev || a.info.st_ino != b.info.st_ino else { return .sameFile }
        guard a.info.st_nlink == 1, b.info.st_nlink == 1 else { return .uncertain }
        var equal = a.info.st_size == b.info.st_size
        var remaining = a.info.st_size
        while equal && remaining > 0 {
            try Task.checkCancellation()
            let count = min(1_048_576, Int(remaining))
            guard let left = try? a.handle.read(upToCount: count), left.count == count,
                  let right = try? b.handle.read(upToCount: count), right.count == count else { return .uncertain }
            equal = left == right
            remaining -= off_t(count)
            if a.info.st_size > 1_048_576 { onChunk(a.info.st_size - remaining, a.info.st_size) }
        }
        guard a.unchanged(in: sources), b.unchanged(in: copies) else { return .uncertain }
        return equal ? .identical : .different
    }
}
