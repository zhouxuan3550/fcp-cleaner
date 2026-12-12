import Darwin
import Foundation
import Synchronization

/// Reads directory entries in batches without following symbolic links.
/// Unsupported attributes are reported to the caller rather than guessed.
enum BulkDirectoryWalker {
    struct Entry {
        let parentPath: String
        let name: String
        let type: UInt32
        let fileID: UInt64
        let modificationTime: TimeInterval
        let modificationSeconds: Int64
        let modificationNanoseconds: Int64
        let changeSeconds: Int64?
        let changeNanoseconds: Int64?
        let totalAllocatedSize: Int64
        let allocatedSize: Int64
        let logicalSize: Int64
        let privateSize: Int64?
        let linkCount: UInt32?
    }

    enum Failure: Error {
        case unsupported
        case unreadable(String)
    }

    static func walk(
        _ root: URL, includePrivateSize: Bool = false, includeChangeTime: Bool = false, stayOnRootDevice: Bool = false,
        shouldDescend: (Entry) -> Bool = { _ in true }, visit: (Entry) throws -> Void
    ) throws {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unreadable("open root: \(errno)") }
        defer { close(fd) }

        var rootInfo = stat()
        guard fstat(fd, &rootInfo) == 0 else { throw Failure.unreadable("stat root") }

        var pathBytes = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(fd, F_GETPATH, &pathBytes) == 0,
            let path = String(bytes: pathBytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else {
            throw Failure.unsupported
        }
        // 128KB 缓冲整次遍历只分配一次；此前每层递归各分配并清零一次，
        // 数万目录的缓存树会重复付出可观成本。
        // 512KB 实测甜点：扩展格式记录约 750B/条，128KB 仅容纳 ~170 条导致
        // getattrlistbulk 调用次数暴涨（100k 文件扫描 384ms → 48ms，8×）；
        // 1MB 因超出 L2 反而变慢（63ms）。
        var buffer = takeBuffer()
        defer { returnBuffer(buffer) }
        try walkDirectory(
            fd: fd, path: path, depth: 0, buffer: &buffer, includePrivateSize: includePrivateSize, includeChangeTime: includeChangeTime,
            rootDevice: stayOnRootDevice ? rootInfo.st_dev : nil, shouldDescend: shouldDescend, visit: visit)
    }

    private static func walkDirectory(
        fd: Int32, path: String, depth: Int, buffer: inout [UInt8], includePrivateSize: Bool, includeChangeTime: Bool, rootDevice: dev_t?,
        shouldDescend: (Entry) -> Bool, visit: (Entry) throws -> Void
    ) throws {
        guard depth < 1024 else { throw Failure.unreadable("depth") }

        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)

        var common =
            UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE)
            | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_FILEID)
        if includeChangeTime { common |= UInt32(ATTR_CMN_CHGTIME) }

        let file = UInt32(ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH | ATTR_FILE_DATAALLOCSIZE)
        attributes.commonattr = common
        attributes.fileattr = file
        if includePrivateSize {
            attributes.fileattr |= UInt32(ATTR_FILE_LINKCOUNT)
            attributes.forkattr = UInt32(ATTR_CMNEXT_PRIVATESIZE)
        }
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                let options = UInt64(FSOPT_PACK_INVAL_ATTRS | (includePrivateSize ? FSOPT_ATTR_CMN_EXTENDED : 0))
                return getattrlistbulk(fd, &attributes, raw.baseAddress, raw.count, options)
            }
            if count == 0 { return }
            guard count > 0 else {
                if errno == ENOTSUP || errno == EINVAL { throw Failure.unsupported }
                throw Failure.unreadable("getattrlistbulk: \(errno)")
            }
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                for _ in 0..<count {
                    let commonShift = includeChangeTime ? MemoryLayout<timespec>.size : 0
                    guard offset + 64 + commonShift <= raw.count else { throw Failure.unreadable("buffer") }

                    let length = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length >= 64 + commonShift, length <= raw.count - offset else { throw Failure.unreadable("length: \(length)") }

                    let returned = raw.loadUnaligned(fromByteOffset: offset + 4, as: attribute_set_t.self)

                    let error = raw.loadUnaligned(fromByteOffset: offset + 24, as: UInt32.self)
                    guard error == 0 else { throw Failure.unreadable("entry: \(error)") }
                    guard returned.commonattr & common == common else { throw Failure.unsupported }

                    let referenceOffset = offset + 28
                    let nameOffset = Int(raw.loadUnaligned(fromByteOffset: referenceOffset, as: Int32.self))

                    let nameLength = Int(raw.loadUnaligned(fromByteOffset: referenceOffset + 4, as: UInt32.self))

                    let nameStart = referenceOffset + nameOffset
                    guard nameLength > 0, nameStart >= offset + 64 + commonShift, nameStart <= offset + length,
                        nameLength <= offset + length - nameStart,
                        raw[nameStart + nameLength - 1] == 0,
                        let name = String(bytes: raw[nameStart..<(nameStart + nameLength - 1)], encoding: .utf8),
                        !name.isEmpty, !name.contains("/")
                    else { throw Failure.unsupported }
                    let type = raw.loadUnaligned(fromByteOffset: offset + 36, as: UInt32.self)

                    let modified = raw.loadUnaligned(fromByteOffset: offset + 40, as: timespec.self)

                    let changed = includeChangeTime ? raw.loadUnaligned(fromByteOffset: offset + 56, as: timespec.self) : nil
                    let fileID = raw.loadUnaligned(fromByteOffset: offset + 56 + commonShift, as: UInt64.self)

                    var allocated: Int64 = 0
                    var totalAllocated: Int64 = 0
                    var logical: Int64 = 0
                    var privateSize: Int64?
                    var linkCount: UInt32?
                    if type != UInt32(VDIR.rawValue) && type != UInt32(VLNK.rawValue) {
                        guard returned.fileattr & file == file else { throw Failure.unsupported }

                        let shift = includePrivateSize ? 4 : 0
                        guard length >= 88 + shift + commonShift, nameStart >= offset + 88 + shift + commonShift else {
                            throw Failure.unreadable("file attributes")
                        }
                        if includePrivateSize, returned.fileattr & UInt32(ATTR_FILE_LINKCOUNT) != 0 {
                            linkCount = raw.loadUnaligned(fromByteOffset: offset + 64 + commonShift, as: UInt32.self)
                        }
                        totalAllocated = raw.loadUnaligned(fromByteOffset: offset + 64 + shift + commonShift, as: Int64.self)
                        logical = raw.loadUnaligned(fromByteOffset: offset + 72 + shift + commonShift, as: Int64.self)
                        allocated = raw.loadUnaligned(fromByteOffset: offset + 80 + shift + commonShift, as: Int64.self)
                        if includePrivateSize, returned.forkattr & UInt32(ATTR_CMNEXT_PRIVATESIZE) != 0 {
                            guard length >= 96 + shift + commonShift, nameStart >= offset + 96 + shift + commonShift else {
                                throw Failure.unreadable("private size")
                            }

                            let value = raw.loadUnaligned(fromByteOffset: offset + 88 + shift + commonShift, as: Int64.self)
                            guard value >= 0 else { throw Failure.unreadable("private size") }
                            privateSize = value
                        }
                    }

                    let modificationTime = Double(modified.tv_sec - 978_307_200) + Double(modified.tv_nsec) / 1_000_000_000
                    let entry = Entry(
                        parentPath: path, name: name, type: type, fileID: fileID,
                        modificationTime: modificationTime,
                        modificationSeconds: Int64(modified.tv_sec), modificationNanoseconds: Int64(modified.tv_nsec),
                        changeSeconds: changed.map { Int64($0.tv_sec) }, changeNanoseconds: changed.map { Int64($0.tv_nsec) },
                        totalAllocatedSize: totalAllocated, allocatedSize: allocated, logicalSize: logical,
                        privateSize: privateSize, linkCount: linkCount)
                    try visit(entry)
                    if type == UInt32(VDIR.rawValue) && shouldDescend(entry) {
                        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                        guard child >= 0 else { throw Failure.unreadable("openat \(name): \(errno)") }
                        defer { close(child) }

                        var childStat = stat()
                        guard fstat(child, &childStat) == 0, childStat.st_ino == fileID,
                            rootDevice == nil || childStat.st_dev == rootDevice
                        else {
                            throw Failure.unreadable("directory changed during traversal")
                        }

                        let childPath = path == "/" ? path + name : path + "/" + name
                        try walkDirectory(
                            fd: child, path: childPath, depth: depth + 1, buffer: &buffer, includePrivateSize: includePrivateSize,
                            includeChangeTime: includeChangeTime, rootDevice: rootDevice, shouldDescend: shouldDescend, visit: visit)
                    }
                    offset += length
                }
            }
        }
    }

    // MARK: - 512KB 缓冲池

    /// 每次遍历借用、用完归还。清理一个候选要遍历多棵树（执行前复核、移入废纸篓后的快照），
    /// 不再为每次遍历重新分配 512KB 并吃一轮缺页。缓冲内容会被 getattrlistbulk 完整覆盖，
    /// 解析只读已返回条目范围内的字节，因此归还前无需清零。
    private static let bufferPool = Mutex<[[UInt8]]>([])
    private static let bufferSize = 512 * 1024
    private static let maxPooledBuffers = 8

    private static func takeBuffer() -> [UInt8] {
        bufferPool.withLock { $0.popLast() } ?? [UInt8](repeating: 0, count: bufferSize)
    }

    private static func returnBuffer(_ buffer: [UInt8]) {
        bufferPool.withLock { pool in
            if pool.count < maxPooledBuffers { pool.append(buffer) }
        }
    }

    // MARK: - 单遍复核采集

    /// 单遍复核的产出：内容指纹、相对签名与废纸篓身份快照来自**同一次**遍历。
    struct VerificationBundle: Sendable {
        let fingerprint: FileFingerprint
        let relative: RelativeFingerprint?

        /// nil = 树内存在快照无法表达的特殊文件（与原先 `try? TrashItemSnapshot.capture` 得到 nil 一致）。
        let snapshot: TrashItemSnapshot?
    }

    /// 一次 getattrlistbulk 遍历同时产出三项，取代原先「指纹遍历 + 快照遍历」两遍，
    /// 并消除两遍之间的时间窗。根目录在遍历前后必须保持稳定，否则整份结果作废
    /// （原先快照会失败而指纹可能照常通过；现在一律按「内容已变化」处理，只紧不松）。
    static func captureVerificationBundle(at url: URL) throws -> VerificationBundle {
        var root = stat()
        guard lstat(url.path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else {
            // 让错误类型与纯指纹路径完全一致。
            _ = try CleanupPlan.fingerprint(for: url)
            throw CocoaError(.fileReadNoSuchFile)
        }
        var pathBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard url.path.withCString({ realpath($0, &pathBuffer) }) != nil,
            let canonical = String(bytes: pathBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else { throw BulkDirectoryWalker.Failure.unsupported }

        var fingerprint = FingerprintAccumulator()
        var relative = RelativeFingerprintAccumulator(canonicalRoot: canonical)
        var trash = TrashItemSnapshot.Accumulator()
        trash.addRoot(root)
        var snapshotUnsupported = false
        try walk(url, includeChangeTime: true, stayOnRootDevice: true) { entry in
            fingerprint.add(entry)
            try relative.add(entry, canonicalRoot: canonical)
            if !snapshotUnsupported {
                do {
                    try trash.add(entry, canonicalRoot: canonical)
                } catch BulkDirectoryWalker.Failure.unsupported {
                    snapshotUnsupported = true
                }
            }
        }
        var after = stat()
        guard lstat(url.path, &after) == 0 else { throw CocoaError(.fileReadUnknown) }
        let snapshot = try trash.finish(root: root, after: after)
        return VerificationBundle(
            fingerprint: fingerprint.fingerprint,
            relative: relative.fingerprint,
            snapshot: snapshotUnsupported ? nil : snapshot
        )
    }
}
