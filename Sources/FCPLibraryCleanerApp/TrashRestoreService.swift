// [INPUT]: 已通过 FCP 占用检查的资源库、普通清理历史项及其所在卷的废纸篓根目录。
// [OUTPUT]: 将身份一致的目录独占移回原位，失败抛错，由调用方保留历史项。
// [POS]: App 历史恢复的后台文件操作，复用 Core 候选规则与目录树快照。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import FCPLibraryCleanerCore
import Foundation

nonisolated enum TrashRestoreService {
    static func restore(
        _ item: CleanupHistoryFile, libraryURL: URL, libraryVolume: String,
        trashRoot: (CleanupHistoryFile) throws -> URL = { item in
            try FileManager.default.url(
                for: .trashDirectory, in: .userDomainMask, appropriateFor: item.trashURL, create: false)
        }
    ) throws {
        guard let snapshot = item.snapshot else { throw CocoaError(.fileReadCorruptFile) }
        let source = try directoryURL(item.trashURL)
        let target = try directoryURL(item.originalURL)
        let library = try directoryURL(libraryURL)
        let root = try directoryURL(trashRoot(item))
        let parent = target.deletingLastPathComponent()
        guard source.deletingLastPathComponent() == root, !target.path.hasPrefix(root.path + "/"),
            CleanupRun.volume(library) == libraryVolume,
            isCandidate(target, in: library, device: snapshot.device)
        else { throw CocoaError(.fileReadCorruptFile) }

        let trash = try openDirectory(root, device: snapshot.device)
        defer { close(trash) }
        let destination = try openDirectory(parent, device: snapshot.device)
        defer { close(destination) }

        let oldName = source.lastPathComponent
        let newName = target.lastPathComponent
        var existing = stat()
        guard fstatat(destination, newName, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            throw CocoaError(.fileWriteFileExists)
        }
        guard faccessat(destination, ".", W_OK | X_OK, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }

        // 遍历可能很久。先固定两端目录，遍历后重新核对库、外置链接、父目录和源目录项。
        guard matches(snapshot, in: trash, name: oldName),
            try TrashItemSnapshot.capture(at: source) == snapshot,
            CleanupRun.volume(library) == libraryVolume,
            isCandidate(target, in: library, device: snapshot.device),
            stillAtPath(trash, root), stillAtPath(destination, parent),
            matches(snapshot, in: trash, name: oldName)
        else { throw CocoaError(.fileReadCorruptFile) }

        // 单次同卷独占改名，不暂存、不跨卷复制。并发创建的文件和悬空链接也不可覆盖。
        let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
        guard renameatx_np(trash, oldName, destination, newName, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard stillAtPath(destination, parent), matches(snapshot, in: destination, name: newName) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private static func directoryURL(_ url: URL) throws -> URL {
        guard url.isFileURL, url.host?.isEmpty != false, url.path.hasPrefix("/"), url.path != "/",
            url.pathComponents.dropFirst().allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0") })
        else { throw CocoaError(.fileReadInvalidFileName) }
        return URL(fileURLWithPath: url.path, isDirectory: true).standardizedFileURL
    }

    private static func isCandidate(_ target: URL, in library: URL, device: UInt64) -> Bool {
        guard LibraryDiscoveryRules.isValidLibraryBundle(library),
            isDatabase(library.appendingPathComponent(FCPStructureRules.libraryDatabaseName))
        else { return false }

        // 外置缓存可以与库分卷，快照设备号应匹配实际缓存根及其目标父目录。
        let external = !target.path.hasPrefix(library.path + "/")
        let root = external ? FCPStructureRules.externalCacheRoot(for: library) : library
        var info = stat()
        guard let root, target.path.hasPrefix(root.path + "/"),
            lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, UInt64(exactly: info.st_dev) == device
        else { return false }

        let relative = target.pathComponents.dropFirst(root.pathComponents.count)
        let ruleID: String
        if let shared = FCPStructureRules.libraryCandidateRules.first(where: { relative.elementsEqual($0.relativePath) }) {
            ruleID = shared.id
        } else {
            // 扫描器只识别库的直属 Event。外置缓存的 Event 也必须在当前库内有对应数据库。
            guard let event = relative.first,
                let rule = FCPStructureRules.allEventCandidateRules.first(where: { relative.dropFirst().elementsEqual($0.relativePath) }),
                isDatabase(
                    library.appendingPathComponent(event, isDirectory: true)
                        .appendingPathComponent(FCPStructureRules.eventDatabaseName))
            else { return false }
            ruleID = rule.id
        }
        return FCPStructureRules.matchesConfirmedCandidate(
            target, in: library, ruleID: external ? FCPStructureRules.externalRulePrefix + ruleID : ruleID)
    }

    private static func isDatabase(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && url.resolvingSymlinksInPath().path == url.path
    }

    private static func openDirectory(_ url: URL, device: UInt64) throws -> Int32 {
        // Foundation 会将 /private/var 标准化为 /var。比较标准路径，再用物理路径拒绝任一层链接。
        guard let path = realpath(url.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(path) }
        let resolved = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        guard resolved.standardizedFileURL.path == url.path else { throw CocoaError(.fileReadCorruptFile) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, UInt64(exactly: info.st_dev) == device else {
            close(fd)
            throw CocoaError(.fileReadCorruptFile)
        }
        return fd
    }

    private static func stillAtPath(_ fd: Int32, _ url: URL) -> Bool {
        var pinned = stat()
        var current = stat()
        return fstat(fd, &pinned) == 0 && lstat(url.path, &current) == 0
            && current.st_dev == pinned.st_dev && current.st_ino == pinned.st_ino
    }

    private static func matches(_ snapshot: TrashItemSnapshot, in fd: Int32, name: String) -> Bool {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && UInt64(exactly: info.st_dev) == snapshot.device && info.st_ino == snapshot.inode
    }
}
