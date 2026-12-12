// [INPUT]: 候选目录的一次 getattrlistbulk 遍历条目。
// [OUTPUT]: RelativeFingerprint：与位置、inode 无关的内容签名及其累加器。
// [POS]: Core 安全层；隔离舱克隆的完整性核验依据（clonefile 会分配新 inode、落在不同路径）。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation

/// 相对路径内容签名：只看「相对子路径 + 类型 + 大小 + 修改时间」，不含根路径前缀与 inode。
///
/// `FileFingerprint` 把绝对父路径与 inode（fileID）哈希进去——同一份内容换到另一个路径、
/// 或经 `clonefile` 得到新 inode 之后就不相等。隔离舱克隆恰好同时满足这两点，
/// 所以核验克隆必须用这份「走到哪里都一样」的签名。
public struct RelativeFingerprint: Codable, Hashable, Sendable {
    public let allocatedSize: Int64
    public let logicalSize: Int64
    public let entryCount: Int
    public let signature: UInt64

    public init(allocatedSize: Int64, logicalSize: Int64, entryCount: Int, signature: UInt64) {
        self.allocatedSize = allocatedSize
        self.logicalSize = logicalSize
        self.entryCount = entryCount
        self.signature = signature
    }

    /// 对目录做一次遍历取签名。与 `FileFingerprint` 同口径：只计普通文件（目录与符号链接不参与）。
    public static func capture(at url: URL) throws -> RelativeFingerprint {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard url.path.withCString({ realpath($0, &buffer) }) != nil,
            let canonical = String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
        else { throw BulkDirectoryWalker.Failure.unsupported }
        var accumulator = RelativeFingerprintAccumulator(canonicalRoot: canonical)
        try BulkDirectoryWalker.walk(url, stayOnRootDevice: true) { entry in
            try accumulator.add(entry, canonicalRoot: canonical)
        }
        return accumulator.fingerprint
    }
}

/// 相对签名累加器：与遍历方式解耦，扫描 / 复核的单遍采集器直接喂条目。
/// 各项均为可交换求和，与遍历顺序无关。
struct RelativeFingerprintAccumulator {
    private(set) var allocatedSize: Int64 = 0
    private(set) var logicalSize: Int64 = 0
    private(set) var entryCount = 0
    private(set) var signature: UInt64 = 0
    private let prefix: String

    init(canonicalRoot: String) {
        prefix = canonicalRoot == "/" ? "/" : canonicalRoot + "/"
    }

    /// - Throws: 条目不在根目录之下（相对路径必须落在根内）。
    mutating func add(_ entry: BulkDirectoryWalker.Entry, canonicalRoot: String) throws {
        guard entry.type != UInt32(VDIR.rawValue), entry.type != UInt32(VLNK.rawValue) else { return }
        let relativeParent: String
        if entry.parentPath == canonicalRoot {
            relativeParent = ""
        } else if entry.parentPath.hasPrefix(prefix) {
            relativeParent = String(entry.parentPath.dropFirst(prefix.count)) + "/"
        } else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var hasher = FNVHasher()
        hasher.combine((relativeParent + entry.name).utf8)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.type)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.allocatedSize)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.logicalSize)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.modificationSeconds)
        hasher.combine(UInt8(ascii: "|"))
        hasher.combine(entry.modificationNanoseconds)
        signature &+= hasher.hash
        allocatedSize += entry.allocatedSize
        logicalSize += entry.logicalSize
        entryCount += 1
    }

    var fingerprint: RelativeFingerprint {
        RelativeFingerprint(
            allocatedSize: allocatedSize, logicalSize: logicalSize,
            entryCount: entryCount, signature: signature)
    }
}
