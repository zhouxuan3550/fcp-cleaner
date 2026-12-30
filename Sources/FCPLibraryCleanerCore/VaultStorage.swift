// [INPUT]: 调用方指定的隔离舱根、实际枚举的目录、磁盘清单及卷身份，以及系统 removefileat(3)。
// [OUTPUT]: 经目录与卷校验的 VaultRecord、清单原子写入及批次删除结果。
// [POS]: Core 隔离舱文件访问层，由 VaultManager 串行调用。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
#if !canImport(Darwin.C.removefile)
internal import CRemoveFile
#endif
import Foundation

/// 拒绝路径中任何一级软链接。macOS 的临时目录常由 Foundation 表示为 /var 或 /tmp，
/// 只展开这两处系统别名，不能先对用户路径调用 resolvingSymlinksInPath。
final class VaultDirectory: Sendable {
    let fd: Int32
    let device: dev_t
    let fileID: ino_t

    static func path(_ url: URL) -> String? {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.baseURL == nil,
            !url.pathComponents.contains(".."), !url.pathComponents.contains(".")
        else { return nil }
        let path = url.path
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") || path == "/var" || path == "/tmp" {
            return "/private" + path
        }
        return path
    }

    init?(_ url: URL, on expectedDevice: dev_t? = nil) {
        guard let path = Self.path(url) else { return nil }
        let descriptor = open(path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, expectedDevice == nil || info.st_dev == expectedDevice else {
            close(descriptor)
            return nil
        }
        fd = descriptor
        device = info.st_dev
        fileID = info.st_ino
    }

    deinit { close(fd) }

    func matches(_ name: String, fileID: ino_t) -> Bool {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_dev == device
            && info.st_ino == fileID && info.st_mode & S_IFMT == S_IFDIR
    }

    func create(_ name: String, exclusive: Bool = false) -> Bool {
        mkdirat(fd, name, 0o700) == 0 || (!exclusive && errno == EEXIST)
    }

    func readManifest() -> VaultRecord? {
        let descriptor = openat(fd, "manifest.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == device,
            info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            let data = try? file.readToEnd()
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(VaultRecord.self, from: data)
    }

    /// 临时文件与发布操作都锚定已打开的目录。写入失败时保留上一版清单。
    func save(_ record: VaultRecord) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(record)
        let name = ".manifest-\(UUID().uuidString)"
        let descriptor = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
            guard renameat(fd, name, fd, "manifest.json") == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            unlinkat(fd, name, 0)
            throw error
        }
    }
}

struct VaultStorage {
    let root: URL
    let device: dev_t
    let volumeUUID: String
    let fileManager: FileManager

    init?(root: URL, fileManager: FileManager, create: Bool = false) {
        guard let path = VaultDirectory.path(root), path != "/" else { return nil }
        if create {
            guard let parent = VaultDirectory(root.deletingLastPathComponent()), parent.create(root.lastPathComponent) else { return nil }
        }
        guard let directory = VaultDirectory(root),
            let uuid = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
            !uuid.isEmpty
        else { return nil }
        self.root = root
        device = directory.device
        volumeUUID = uuid
        self.fileManager = fileManager
    }

    /// 只接受调用方舱根下枚举到的直接子目录。枚举失败与成功枚举到空目录必须区分。
    private func children(_ url: URL) -> [URL]? {
        guard let path = VaultDirectory.path(url),
            let urls = try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil),
            urls.allSatisfy({ VaultDirectory.path($0.deletingLastPathComponent()) == path })
        else { return nil }
        return urls
    }

    func records(observeID: (UUID) -> Void = { _ in }) -> [VaultRecord] {
        guard let stamps = children(root) else { return [] }
        var records: [VaultRecord] = []
        for stamp in stamps {
            guard VaultDirectory(stamp, on: device) != nil, let contents = children(stamp) else { continue }
            // 单层旧格式也必须验证整个目录。不能因多了一份 manifest 就把含 UUID 子批次的父目录当成批次。
            if contents.contains(where: { $0.lastPathComponent == "manifest.json" }),
                let record = readBatch(stamp, stamp: stamp, contents: contents, observeLegacyID: observeID)
            {
                records.append(record)
            }
            for batch in contents {
                guard let id = UUID(uuidString: batch.lastPathComponent) else { continue }
                // 复制目录可能因卷或 inode 不符而被排除，但它的批次 ID 仍然有歧义。
                observeID(id)
                guard VaultDirectory(batch, on: device) != nil, let files = children(batch),
                    let record = readBatch(batch, stamp: stamp, contents: files)
                else { continue }
                records.append(record)
            }
        }
        return records
    }

    private func readBatch(
        _ batch: URL, stamp: URL, contents: [URL], observeLegacyID: (UUID) -> Void = { _ in }
    ) -> VaultRecord? {
        guard let directory = VaultDirectory(batch, on: device), var record = directory.readManifest() else { return nil }
        // 单层旧格式没有 UUID 目录，必须先登记清单声明的 ID，再校验克隆路径及卷身份。
        if batch == stamp { observeLegacyID(record.id) }
        let names = Set(contents.map(\.lastPathComponent))
        guard names == ["manifest.json", "entries"] || names == ["manifest.json"],
            VaultDirectory.path(record.libraryURL) != nil,
            record.libraryURL.pathExtension.lowercased() == "fcpbundle",
            stamp.lastPathComponent.dropFirst(15) == "_" + record.libraryURL.deletingPathExtension().lastPathComponent,
            VaultManager.vaultStampFormatter.date(from: String(stamp.lastPathComponent.prefix(15))) != nil
        else { return nil }

        if batch == stamp {
            guard names.contains("entries") else { return nil }
        } else {
            guard UUID(uuidString: batch.lastPathComponent) == record.id else { return nil }
        }

        // 旧清单没有持久卷身份，必须能核实原库仍在同卷。只缺一项的身份记录不降级。
        if record.volumeUUID == nil && record.batchFileID == nil {
            guard VaultDirectory(record.libraryURL, on: device) != nil,
                batch != stamp || !record.entries.isEmpty
            else { return nil }
        } else {
            guard record.volumeUUID == volumeUUID, record.batchFileID == directory.fileID else { return nil }
        }

        if names.contains("entries") {
            let entries = batch.appendingPathComponent("entries", isDirectory: true)
            guard let container = VaultDirectory(entries, on: device), let clones = children(entries),
                clones.count <= record.entries.count
            else { return nil }
            var pending = Set(clones.map(\.lastPathComponent))
            var seen = Set<String>()
            var remaining: [VaultEntry] = []
            for entry in record.entries {
                let name = entry.vaultURL.lastPathComponent
                let parts = name.split(separator: "_", maxSplits: 1)
                guard VaultDirectory.path(entry.originalURL) != nil,
                    parts.count == 2, UInt(parts[0]) != nil, parts[1] == entry.originalURL.lastPathComponent,
                    seen.insert(name).inserted,
                    VaultDirectory.path(entry.vaultURL) == VaultDirectory.path(entries.appendingPathComponent(name, isDirectory: true)),
                    entry.fingerprint.allocatedSize >= 0
                else { return nil }
                if pending.remove(name) != nil {
                    guard VaultDirectory(entry.vaultURL, on: device) != nil else { return nil }
                    remaining.append(entry)
                } else {
                    // 旧版分次还原，或改名后写清单前中断。只对确已回到原位置的同内容目录补记。
                    var info = stat()
                    guard fstatat(container.fd, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT,
                        VaultDirectory(entry.originalURL, on: device) != nil,
                        VaultManager.isRestoreDestination(entry.originalURL, in: record.libraryURL, fileManager: fileManager),
                        matchesRestoredClone(entry)
                    else { return nil }
                }
            }
            guard pending.isEmpty else { return nil }
            if remaining.count != record.entries.count {
                record = VaultRecord(id: record.id, createdAt: record.createdAt, libraryURL: record.libraryURL, entries: remaining)
            }
        } else if !record.entries.isEmpty {
            return nil
        }
        record.bind(to: batch, volumeUUID: volumeUUID, fileID: directory.fileID)
        return record
    }

    private func matchesRestoredClone(_ entry: VaultEntry) -> Bool {
        if let expected = entry.relativeFingerprint {
            return (try? RelativeFingerprint.capture(at: entry.originalURL)) == expected
        }
        // 旧版绝对路径签名包含文件 inode。原位改名不变更 inode，仅将哈希输入还原成旧舱内路径。
        guard let expected = entry.vaultFingerprint,
            let source = VaultDirectory.path(entry.originalURL),
            let old = VaultDirectory.path(entry.vaultURL)
        else { return false }
        var accumulator = FingerprintAccumulator()
        do {
            try BulkDirectoryWalker.walk(entry.originalURL, stayOnRootDevice: true) { file in
                guard file.parentPath == source || file.parentPath.hasPrefix(source + "/") else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                accumulator.add(file, parentPathOverride: old + file.parentPath.dropFirst(source.count))
            }
        } catch { return false }
        return accumulator.fingerprint == expected
    }

    /// 清退目标只能来自上述枚举。删除前再次比对目录身份，不用克隆路径拼接目标。
    func remove(_ record: VaultRecord) -> Bool {
        guard let batch = record.batchDirectory, let fileID = record.batchFileID,
            let parent = VaultDirectory(batch.deletingLastPathComponent(), on: device),
            record.volumeUUID == volumeUUID, parent.matches(batch.lastPathComponent, fileID: fileID)
        else { return false }

        if fileManager === FileManager.default {
            // 相对已打开的父目录清退，防止中间路径被替换。默认不跨挂载点。
            guard removefileat(parent.fd, batch.lastPathComponent, nil, UInt32(REMOVEFILE_RECURSIVE)) == 0 else { return false }
        } else {
            // 显式注入的文件管理器保留自己的删除策略和失败语义。
            do {
                try fileManager.removeItem(at: batch)
            } catch {
                return false
            }
        }
        var info = stat()
        guard fstatat(parent.fd, batch.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else { return false }
        if UUID(uuidString: batch.lastPathComponent) != nil {
            removeEmptyStamp(batch.deletingLastPathComponent(), fileID: parent.fileID)
        }
        return true
    }

    func removeEmptyStamp(_ stamp: URL, fileID: ino_t) {
        guard let parent = VaultDirectory(root, on: device), parent.matches(stamp.lastPathComponent, fileID: fileID) else { return }
        // 内核仅在目录确实为空时删除，同秒兄弟批次与枚举失败都不会导致递归删除。
        unlinkat(parent.fd, stamp.lastPathComponent, AT_REMOVEDIR)
    }
}
