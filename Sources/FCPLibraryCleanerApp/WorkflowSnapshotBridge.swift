// [INPUT]: 主 App 扫描结果产出的单库只读摘要与目标资源库 URL。
// [OUTPUT]: 跨进程只读快照桥接（WorkflowLibrarySnapshot / WorkflowSnapshotBridge），供 Workflow Extension 2.0 展示空间健康卡。
// [POS]: 仅依赖 Foundation（APPLICATION_EXTENSION_API_ONLY 安全）；主 App 与 Workflow Extension 共享此源文件。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

/// 供 Final Cut Pro Workflow Extension 只读展示的单库轻量空间快照。
struct WorkflowLibrarySnapshot: Codable, Sendable, Equatable {
    let libraryPath: String
    let totalAllocatedSize: Int64
    let cleanableSize: Int64
    let renderBytes: Int64
    let proxyBytes: Int64
    let optimizedBytes: Int64
    let externalSymlinkCount: Int
    let brokenSymlinkCount: Int
    let lastScannedAt: Date?
}

/// 跨进程只读快照读写器：
/// 优先使用 App Group 容器（Developer ID 正式签名时与沙盒 Extension 无缝互通），
/// 无 App Group 时回退至 `~/Library/Caches/com.fcpcleaner.app/WorkflowSnapshots.json`。
enum WorkflowSnapshotBridge {
    static let appGroupIdentifier = "group.com.fcpcleaner.shared"
    static let fileName = "WorkflowSnapshots.json"

    private static let writeQueue = DispatchQueue(label: "com.fcpcleaner.workflow-snapshot", qos: .utility)

    static func defaultStorageURL(fileManager: FileManager = .default) -> URL {
        if let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return container.appendingPathComponent(fileName, isDirectory: false)
        }
        return fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    /// 主 App 后台更新单库快照（原子写盘，绝不阻塞主线程，失败静默跳过）。
    static func upsert(_ snapshot: WorkflowLibrarySnapshot, storageURL: URL = defaultStorageURL()) {
        writeQueue.async {
            upsertSynchronously(snapshot, storageURL: storageURL)
        }
    }

    static func upsertSynchronously(_ snapshot: WorkflowLibrarySnapshot, storageURL: URL) {
        let key = normalizedKey(snapshot.libraryPath)
        var map = loadAll(from: storageURL)
        map[key] = snapshot
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(map)
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // 共享快照写入失败不得影响主 App 扫描或清理。
        }
    }

    /// Workflow Extension 只读读取指定资源库的最新快照；无权访问或未扫描过返回 nil。
    static func loadSnapshot(for libraryURL: URL, storageURL: URL = defaultStorageURL()) -> WorkflowLibrarySnapshot? {
        let map = loadAll(from: storageURL)
        let standardized = normalizedKey(libraryURL.standardizedFileURL.path)
        if let direct = map[standardized] {
            return direct
        }
        let canonical = normalizedKey(libraryURL.resolvingSymlinksInPath().standardizedFileURL.path)
        return map[canonical]
    }

    private static func loadAll(from storageURL: URL) -> [String: WorkflowLibrarySnapshot] {
        guard let data = try? Data(contentsOf: storageURL) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: WorkflowLibrarySnapshot].self, from: data)) ?? [:]
    }

    private static func normalizedKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
