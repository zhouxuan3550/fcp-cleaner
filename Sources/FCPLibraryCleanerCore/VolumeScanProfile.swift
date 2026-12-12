// [INPUT]: 目录 URL、statfs 与 DiskArbitration/IOKit 设备属性。
// [OUTPUT]: VolumeScanProfile（按物理介质划分的卷并发上限）与线程安全缓存。
// [POS]: Core 卷分类器；驱动 VolumeTraversalScheduler 与 LibraryScanQueue。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import DiskArbitration
import Foundation
import IOKit
import Synchronization

private final class VolumeProfileCache: Sendable {
    static let shared = VolumeProfileCache()

    private let profiles = Mutex<[String: VolumeScanProfile]>([:])

    func profile(for key: String, make: () -> VolumeScanProfile) -> VolumeScanProfile {
        profiles.withLock { cache in
            if let profile = cache[key] { return profile }

            let profile = make()
            // DiskArbitration 瞬时失败得到 unknown（整卷降级串行遍历）；这类结果
            // 不入缓存，下一次解析重试，避免一次抖动把卷永久固化成串行。
            if profile.kind != .unknown { cache[key] = profile }
            return profile
        }
    }
}

struct VolumeScanProfile: Sendable, Equatable {
    enum Kind: Sendable { case internalDisk, solidState, rotational, network, unknown }

    let id: String
    let kind: Kind
    let traversalLimit: Int

    static func classify(local: Bool, internalDisk: Bool?, medium: String?, solidState: Bool?) -> Kind {
        guard local else { return .network }
        if internalDisk == true { return .internalDisk }
        if solidState == true || medium == "Solid State" { return .solidState }
        if solidState == false || medium == "Rotational" { return .rotational }
        return .unknown
    }

    static func limit(for kind: Kind) -> Int {
        switch kind {
        case .internalDisk, .solidState: 24
        case .rotational, .network, .unknown: 1
        }
    }

    /// Resolves the actual filesystem used by a cache directory, including
    /// external caches located on a different volume from the library.
    static func resolve(_ url: URL) throws -> VolumeScanProfile {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { throw CleanupError.volumeOffline(url) }

        let mount = withUnsafeBytes(of: &info.f_mntonname) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }

        let local = info.f_flags & UInt32(MNT_LOCAL) != 0
        // Include the kernel filesystem identity so a different volume mounted at
        // the same path is classified again. Resolve once for concurrent scans.
        let filesystemID = withUnsafeBytes(of: &info.f_fsid) { Data($0).base64EncodedString() }

        let cacheKey = mount + ":" + filesystemID
        return VolumeProfileCache.shared.profile(for: cacheKey) {
            resolveMount(mount, local: local)
        }
    }

    private static func resolveMount(_ mount: String, local: Bool) -> VolumeScanProfile {
        guard local else {
            return VolumeScanProfile(id: "network:" + mount, kind: .network, traversalLimit: 1)
        }
        guard let session = DASessionCreate(kCFAllocatorDefault),
            let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: mount, isDirectory: true) as CFURL),
            let description = DADiskCopyDescription(disk) as? [String: Any]
        else {
            return VolumeScanProfile(id: "mount:" + mount, kind: .unknown, traversalLimit: 1)
        }

        let internalDisk = (description[kDADiskDescriptionDeviceInternalKey as String] as? NSNumber)?.boolValue
        let physicalPath = description[kDADiskDescriptionDevicePathKey as String] as? String
        let media = DADiskCopyIOMedia(disk)

        var medium: String?
        var solidState: Bool?
        if media != 0 {
            defer { IOObjectRelease(media) }

            let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            if let characteristics = IORegistryEntrySearchCFProperty(
                media, kIOServicePlane, "Device Characteristics" as CFString, kCFAllocatorDefault, options) as? [String: Any]
            {
                medium = characteristics["Medium Type"] as? String
                solidState = (characteristics["Solid State"] as? NSNumber)?.boolValue
            }
        }

        let kind = classify(local: true, internalDisk: internalDisk, medium: medium, solidState: solidState)

        let id = physicalPath.map { "device:" + $0 } ?? "mount:" + mount
        return VolumeScanProfile(id: id, kind: kind, traversalLimit: limit(for: kind))
    }
}
