// [INPUT]: FSEventsCheckpoint 的根（canonicalPath / relativePath / st_dev）与失效回调。
// [OUTPUT]: VolumeFSEventsHub——每物理卷单条 FSEventStream + 排序路径表路由，供 FSEventsLiveLease 复用。
// [POS]: App 实时缓存层；无 @MainActor 依赖，纯后台 Mutex 线程安全。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CoreServices
import Darwin
import Foundation
import Synchronization

/// 按物理卷复用的 FSEvents 总线。
///
/// 每块本地卷最多维护 1 条设备级 `FSEventStreamRef`（`FSEventStreamCreateRelativeToDevice`）
/// 与 1 条串行回调队列，避免 100+ 资源库时耗尽 `fseventsd` 客户端配额。
/// 历史回放校验仍由 `FSEventsLiveLease` 的短生命周期流完成；校验通过前先注册到总线再停回放流，
/// 消除交接盲窗。
final class VolumeFSEventsHub: Sendable {
    static let shared = VolumeFSEventsHub()

    /// 供路径路由与测试复用的纯值类型排序路径表。
    struct RouteTable: Sendable {
        struct Entry: Sendable {
            let path: String
            let watchID: UUID
            let onChange: @Sendable () -> Void
        }

        private(set) var entries: [Entry] = []

        var isEmpty: Bool { entries.isEmpty }

        mutating func insert(paths: [String], watchID: UUID, onChange: @escaping @Sendable () -> Void) {
            var uniquePaths = Set<String>()
            for raw in paths {
                let normalized = VolumeFSEventsHub.normalizeRelativePath(raw)
                guard uniquePaths.insert(normalized).inserted else { continue }
                let entry = Entry(path: normalized, watchID: watchID, onChange: onChange)
                let index = lowerBound(for: normalized)
                entries.insert(entry, at: index)
            }
        }

        mutating func remove(watchID: UUID) {
            entries.removeAll { $0.watchID == watchID }
        }

        /// 针对同一批次的 `(path, flag)` 事件计算命中的观察者回调（每个 watchID 最多返回一次）。
        func callbacks(for events: [(path: String, flags: FSEventStreamEventFlags)]) -> [@Sendable () -> Void] {
            guard !entries.isEmpty, !events.isEmpty else { return [] }
            let broadDropMask = FSEventStreamEventFlags(
                kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped
                    | kFSEventStreamEventFlagEventIdsWrapped
            )
            let descendantMask = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagRootChanged
                    | kFSEventStreamEventFlagUnmount
            )
            let historyDoneOnly = FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)

            var notified = Set<UUID>()
            var matched: [@Sendable () -> Void] = []

            func collect(_ entry: Entry) {
                if notified.insert(entry.watchID).inserted {
                    matched.append(entry.onChange)
                }
            }

            func collectAll() {
                for entry in entries {
                    collect(entry)
                }
            }

            for (rawPath, flags) in events {
                // 仅历史回放哨兵，不是真实文件系统变化。
                if flags == historyDoneOnly { continue }
                if (flags & broadDropMask) != 0 {
                    collectAll()
                    break
                }

                let eventPath = VolumeFSEventsHub.normalizeRelativePath(rawPath)
                if eventPath == "/" {
                    if (flags & descendantMask) != 0 {
                        collectAll()
                        break
                    }
                    continue
                }

                // 1) 自身或祖先匹配：eventPath 位于被监视目录内部（watch.path 是 eventPath 的前缀）。
                for prefix in VolumeFSEventsHub.pathPrefixes(of: eventPath) {
                    var idx = lowerBound(for: prefix)
                    while idx < entries.count, entries[idx].path == prefix {
                        collect(entries[idx])
                        idx += 1
                    }
                }

                // 2) 后代传播：仅在树级失效/根变更/卸载标志时向下通知子目录观察者，
                // 避免工作目录本身发生无关改动时误伤其下所有兄弟资源库。
                if (flags & descendantMask) != 0 {
                    let childPrefix = eventPath + "/"
                    var idx = lowerBound(for: childPrefix)
                    while idx < entries.count, entries[idx].path.hasPrefix(childPrefix) {
                        collect(entries[idx])
                        idx += 1
                    }
                }
            }
            return matched
        }

        private func lowerBound(for target: String) -> Int {
            var low = 0
            var high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if entries[mid].path < target {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }
    }

    private struct SendableStreamRef: @unchecked Sendable {
        let raw: FSEventStreamRef
    }

    private final class VolumeChannel: Sendable {
        private static let queueKey = DispatchSpecificKey<UUID>()

        let device: dev_t
        let queueID = UUID()
        let queue: DispatchQueue
        let routes = Mutex(RouteTable())
        let streamBox = Mutex<SendableStreamRef?>(nil)

        init(device: dev_t) {
            self.device = device
            let queue = DispatchQueue(label: "com.fcpcleaner.fsevents-hub.\(device)", qos: .utility)
            queue.setSpecific(key: Self.queueKey, value: queueID)
            self.queue = queue
        }

        func start(sinceEventID: UInt64?) -> Bool {
            let candidate = sinceEventID ?? FSEventsGetCurrentEventId()
            let startEventID =
                (candidate == 0 || candidate == UInt64.max)
                ? UInt64(kFSEventStreamEventIdSinceNow)
                : candidate

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passRetained(self).toOpaque(),
                retain: nil,
                release: { info in
                    info.map { Unmanaged<VolumeChannel>.fromOpaque($0).release() }
                },
                copyDescription: nil
            )

            let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
                guard let info, count > 0 else { return }
                let channel = Unmanaged<VolumeChannel>.fromOpaque(info).takeUnretainedValue()
                let cfArray = unsafeBitCast(eventPaths, to: CFArray.self)
                guard let paths = (cfArray as NSArray) as? [String] else { return }
                let delivered = min(count, paths.count)
                var batch: [(path: String, flags: FSEventStreamEventFlags)] = []
                batch.reserveCapacity(delivered)
                for i in 0..<delivered {
                    batch.append((paths[i], eventFlags[i]))
                }
                channel.deliver(batch)
            }

            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
            )
            guard
                let stream = FSEventStreamCreateRelativeToDevice(
                    nil,
                    callback,
                    &context,
                    device,
                    ["/" as CFString] as CFArray,
                    startEventID,
                    0.05,
                    flags
                )
            else {
                // FSEventStreamCreate 失败时不调用 release，手动平衡 passRetained。
                if let info = context.info {
                    Unmanaged<VolumeChannel>.fromOpaque(info).release()
                }
                return false
            }

            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else {
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                return false
            }
            streamBox.withLock { $0 = SendableStreamRef(raw: stream) }
            return true
        }

        func deliver(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
            let callbacks = routes.withLock { $0.callbacks(for: events) }
            // 在锁外执行外部回调，防止重入 unwatch 时产生锁顺序死锁。
            for notify in callbacks {
                notify()
            }
        }

        /// 安全停流并排空在途回调。
        /// 不在 stream 队列内部调用 `queue.sync` 或 `FSEventStreamFlushSync`，杜绝自死锁。
        func close() {
            let handle = streamBox.withLock { current -> SendableStreamRef? in
                let taken = current
                current = nil
                return taken
            }
            guard let handle else { return }

            let teardown: @Sendable () -> Void = { [queue] in
                FSEventStreamStop(handle.raw)
                FSEventStreamInvalidate(handle.raw)
                queue.sync {}
                FSEventStreamRelease(handle.raw)
            }

            if DispatchQueue.getSpecific(key: Self.queueKey) == queueID {
                // 如果 onChange 回调在流队列里同步释放了最后一个 lease，切到后台队列停流。
                DispatchQueue.global(qos: .utility).async(execute: teardown)
            } else {
                teardown()
            }
        }
    }

    private let channels = Mutex<[dev_t: VolumeChannel]>([:])

    /// 回放校验并发配额：与 `LibraryScanQueue` 跨卷上限（8）对齐，
    /// 既避免多盘并发扫描被旧的 3 槽硬门槛错杀增量缓存，又限制异常 daemon 挂起线程数。
    /// 实例级持有使单元测试的独立 Hub 互不抢占全局配额。
    let replayGate = DispatchSemaphore(value: 8)

    init() {}

    /// 为 checkpoint 的所有根注册长期监视；失败时回滚全部已登记项并返回 false。
    /// - Parameter sinceEventID: 新建卷级流时的起始事件 ID（通常传入 `open` 入口采集的 `before` 检查点 ID），
    ///   保证紧接在 `open` 之前的写入不会落入“回放流已停、新流晚启”的事件 ID 缝隙。
    @discardableResult
    func watch(
        checkpoint: FSEventsCheckpoint,
        id: UUID,
        sinceEventID: UInt64? = nil,
        onChange: @escaping @Sendable () -> Void
    ) -> Bool {
        var byDevice: [dev_t: [String]] = [:]
        for root in checkpoint.roots {
            var file = stat()
            guard stat(root.canonicalPath, &file) == 0 else { return false }
            byDevice[file.st_dev, default: []].append(root.relativePath)
        }
        guard !byDevice.isEmpty else { return false }

        let succeeded = channels.withLock { map -> Bool in
            var newlyCreated: [VolumeChannel] = []
            for (device, relativePaths) in byDevice {
                if let existing = map[device] {
                    existing.routes.withLock { $0.insert(paths: relativePaths, watchID: id, onChange: onChange) }
                } else {
                    let channel = VolumeChannel(device: device)
                    channel.routes.withLock { $0.insert(paths: relativePaths, watchID: id, onChange: onChange) }
                    guard channel.start(sinceEventID: sinceEventID) else {
                        // 回滚本次已加入的既有 channel 与新建 channel。
                        for (_, existing) in map {
                            existing.routes.withLock { $0.remove(watchID: id) }
                        }
                        for created in newlyCreated {
                            map.removeValue(forKey: created.device)
                            created.close()
                        }
                        return false
                    }
                    map[device] = channel
                    newlyCreated.append(channel)
                }
            }
            return true
        }
        return succeeded
    }

    /// 注销观察者；若某个卷已无剩余观察者，在锁外停流并释放。
    func unwatch(id: UUID) {
        let toClose: [VolumeChannel] = channels.withLock { map in
            var empty: [VolumeChannel] = []
            var emptyDevices: [dev_t] = []
            for (device, channel) in map {
                let becameEmpty = channel.routes.withLock { table -> Bool in
                    table.remove(watchID: id)
                    return table.isEmpty
                }
                if becameEmpty {
                    emptyDevices.append(device)
                    empty.append(channel)
                }
            }
            for device in emptyDevices {
                map.removeValue(forKey: device)
            }
            return empty
        }
        for channel in toClose {
            channel.close()
        }
    }

    /// 当前存活的卷级 stream 数（诊断与测试用）。
    var activeStreamCount: Int {
        channels.withLock { $0.count }
    }

    /// 统一规范化卷内相对路径：保留唯一前导 `/`、去除尾 `/`；卷根统一为 `"/"`。
    static func normalizeRelativePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "/" : "/" + trimmed
    }

    /// 返回规范化路径的所有非根目录前缀（含自身），按从浅到深顺序。
    /// 例如 `"/a/b/c"` -> `["/a", "/a/b", "/a/b/c"]`。
    static func pathPrefixes(of normalizedPath: String) -> [String] {
        guard normalizedPath != "/" else { return ["/"] }
        var prefixes: [String] = []
        var current = ""
        for component in normalizedPath.split(separator: "/") {
            current += "/"
            current += component
            prefixes.append(current)
        }
        return prefixes
    }
}
