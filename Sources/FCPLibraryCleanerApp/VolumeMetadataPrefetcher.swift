// [INPUT]: 资源库 URL。
// [OUTPUT]: 卷 URL / 卷名 / 卷 UUID / 数据库修改时间（纯磁盘读，一律在后台执行）。
// [POS]: App 建档元数据预取；LibraryRecord.init 本身不做任何文件系统调用。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization

/// 资源库的建档元数据。
struct VolumeMetadata: Sendable, Equatable {
    var volumeURL: URL
    var volumeName: String
    var volumeID: String?
    var lastActivity: Date?

    /// 纯路径推导（零磁盘访问）：`/Volumes/<名>/…` 与自动挂载的 `/home/<名>/…`，
    /// 其余路径一律视为启动卷 `/`。供 `LibraryRecord.init` 先给出可用占位，
    /// 真实值随后由后台预取覆盖。
    static func derived(fromPath path: String) -> VolumeMetadata {
        var volumePath = "/"
        for prefix in ["/Volumes/", "/home/"] where path.hasPrefix(prefix) {
            let remainder = path.dropFirst(prefix.count)
            if let slash = remainder.firstIndex(of: "/"), slash != remainder.startIndex {
                volumePath = prefix + remainder[..<slash]
            } else if !remainder.isEmpty {
                volumePath = prefix + remainder
            }
        }
        let volumeURL = URL(fileURLWithPath: volumePath, isDirectory: true)
        return VolumeMetadata(volumeURL: volumeURL, volumeName: volumeURL.lastPathComponent, volumeID: nil, lastActivity: nil)
    }
}

/// 卷元数据预取器：把「stat 级磁盘读」从主线程彻底挪走。
///
/// 机械盘休眠唤醒一次 stat 可达 4–8 秒、网络卷抖动时更久；这类调用只要落在
/// `@MainActor` 上就是一次沙滩球。规则：主线程只拿现成的值，缺的值到这里后台补。
enum VolumeMetadataPrefetcher {
    /// 同步磁盘读——只允许在后台线程调用。
    static func metadata(for libraryURL: URL) -> VolumeMetadata {
        MainThreadIOAssert.assertOffMainThread("VolumeMetadataPrefetcher.metadata")
        let derived = VolumeMetadata.derived(fromPath: libraryURL.path)
        let values = try? libraryURL.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey, .volumeUUIDStringKey])
        let volumeURL = values?.allValues[.volumeURLKey] as? URL ?? derived.volumeURL
        let database = libraryURL.appendingPathComponent(FCPStructureRules.libraryDatabaseName)
        let lastActivity = (try? FileManager.default.attributesOfItem(atPath: database.path)[.modificationDate]) as? Date
        return VolumeMetadata(
            volumeURL: volumeURL,
            volumeName: values?.volumeName ?? volumeURL.lastPathComponent,
            volumeID: values?.volumeUUIDString,
            lastActivity: lastActivity
        )
    }

    /// 并行预取一批资源库的元数据。并发上限 8 路：对同一块机械盘并发 stat
    /// 只会加剧寻道，收不到额外收益。
    static func prefetch(_ libraryURLs: [URL]) async -> [URL: VolumeMetadata] {
        let urls = libraryURLs
        return await Task.detached(priority: .utility) { () -> [URL: VolumeMetadata] in
            let results = Mutex<[URL: VolumeMetadata]>([:])
            let stride = 8
            var start = 0
            while start < urls.count {
                let chunkStart = start
                let end = min(start + stride, urls.count)
                DispatchQueue.concurrentPerform(iterations: end - chunkStart) { offset in
                    let url = urls[chunkStart + offset]
                    let metadata = metadata(for: url)
                    results.withLock { $0[url] = metadata }
                }
                start = end
            }
            return results.withLock { $0 }
        }.value
    }
}
