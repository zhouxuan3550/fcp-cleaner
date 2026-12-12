// [INPUT]: FSEventsCheckpoint、目标资源库 URL 与变更回调。
// [OUTPUT]: 校验历史回放无变更后由 VolumeFSEventsHub 接管的长期监视租约。
// [POS]: App 实时缓存层；先挂 Hub 再停短生命周期回放流，消除交接盲窗。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CoreServices
import Darwin
import Foundation
import Synchronization

/// Keeps the live watch alive after historical replay succeeds.
///
/// 长期监视由 `VolumeFSEventsHub` 按物理卷复用（每卷 1 条 `FSEventStream` + 1 条队列）。
/// 回放校验阶段仍按根建立短生命周期流覆盖 `[checkpoint.eventID, now]`；
/// 校验通过时先注册到 Hub 再停掉回放流，保证交接区间零盲窗。
final class FSEventsLiveLease: Sendable {
    private let hub: VolumeFSEventsHub
    private let watchID: UUID

    private init(hub: VolumeFSEventsHub, watchID: UUID) {
        self.hub = hub
        self.watchID = watchID
    }

    deinit {
        hub.unwatch(id: watchID)
    }

    static func open(
        checkpoint: FSEventsCheckpoint,
        libraryURL: URL,
        hub: VolumeFSEventsHub = .shared,
        onChange: @escaping @Sendable () -> Void
    ) async -> FSEventsLiveLease? {
        await withCheckedContinuation { continuation in
            let gate = hub.replayGate
            guard gate.wait(timeout: .now()) == .success else {
                continuation.resume(returning: nil)
                return
            }

            let result = OpenResult(continuation)
            DispatchQueue.global(qos: .utility).async {
                defer { gate.signal() }
                let lease = openSynchronously(
                    checkpoint: checkpoint,
                    libraryURL: libraryURL,
                    hub: hub,
                    onChange: onChange
                )
                if !result.finish(lease) {
                    // 已超时：确保新创建的 lease 立即析构并从 hub 注销。
                    _ = lease
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                _ = result.finish(nil)
            }
        }
    }

    private static func openSynchronously(
        checkpoint: FSEventsCheckpoint,
        libraryURL: URL,
        hub: VolumeFSEventsHub,
        onChange: @escaping @Sendable () -> Void
    ) -> FSEventsLiveLease? {
        guard let before = FSEventsCheckpoint.capture(libraryURL: libraryURL),
            checkpoint.hasSameRoots(as: before)
        else { return nil }

        // 1) 先以 `before` 的事件 ID 在 Hub 挂好长期监视，再启动历史回放流：
        //    - 早于注册时刻已被 fseventsd 持久化的变更，必被随后的回放流捕获并拒绝缓存；
        //    - 晚于注册时刻才分配 ID 或迟到投递的变更，必被已就位的 Hub 流捕获并触发 onChange。
        let watchID = UUID()
        let hubSince = before.roots.map(\.eventID).min()
        let sawLiveChangeDuringReplay = Mutex(false)
        let wrappedOnChange: @Sendable () -> Void = {
            sawLiveChangeDuringReplay.withLock { $0 = true }
            onChange()
        }
        guard hub.watch(checkpoint: checkpoint, id: watchID, sinceEventID: hubSince, onChange: wrappedOnChange) else {
            return nil
        }

        var keepHubWatch = false
        defer {
            if !keepHubWatch {
                hub.unwatch(id: watchID)
            }
        }

        let replayQueue = DispatchQueue(label: "com.fcpcleaner.fsevents-replay", qos: .utility)
        var streams: [FSEventStreamRef] = []
        var states: [FSEventsReplayState] = []

        func tearDownReplayStreams() {
            for stream in streams {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
            }
            replayQueue.sync {}
            for stream in streams {
                FSEventStreamRelease(stream)
            }
            withExtendedLifetime(states) {}
        }
        defer { tearDownReplayStreams() }

        for root in checkpoint.roots {
            var file = stat()
            guard stat(root.canonicalPath, &file) == 0 else { return nil }

            let state = FSEventsReplayState()
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(state).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let callback: FSEventStreamCallback = { _, info, count, _, flags, _ in
                guard let info else { return }
                Unmanaged<FSEventsReplayState>.fromOpaque(info).takeUnretainedValue().receive(flags, count: count)
            }
            guard
                let stream = FSEventStreamCreateRelativeToDevice(
                    nil,
                    callback,
                    &context,
                    file.st_dev,
                    [root.relativePath] as CFArray,
                    root.eventID,
                    0.01,
                    FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
                )
            else { return nil }
            states.append(state)
            streams.append(stream)
            FSEventStreamSetDispatchQueue(stream, replayQueue)
            guard FSEventStreamStart(stream) else { return nil }
        }

        // 2) 等待所有根的历史回放到位并确认无变更。
        for state in states {
            guard state.wake.wait(timeout: .now() + 3) == .success, state.result == .unchanged else {
                return nil
            }
        }
        for stream in streams { FSEventStreamFlushSync(stream) }
        replayQueue.sync {}
        guard states.allSatisfy({ $0.result == .unchanged }),
            !sawLiveChangeDuringReplay.withLock({ $0 }),
            let after = FSEventsCheckpoint.capture(libraryURL: libraryURL),
            checkpoint.hasSameRoots(as: after)
        else { return nil }

        keepHubWatch = true
        return FSEventsLiveLease(hub: hub, watchID: watchID)
    }
}

private final class OpenResult: Sendable {
    private let state: Mutex<CheckedContinuation<FSEventsLiveLease?, Never>?>

    init(_ continuation: CheckedContinuation<FSEventsLiveLease?, Never>) {
        self.state = Mutex(continuation)
    }

    /// 首次调用恢复 continuation 并返回 true；后续竞争调用返回 false。
    @discardableResult
    func finish(_ lease: FSEventsLiveLease?) -> Bool {
        let continuation = state.withLock { current -> CheckedContinuation<FSEventsLiveLease?, Never>? in
            let taken = current
            current = nil
            return taken
        }
        guard let continuation else { return false }
        continuation.resume(returning: lease)
        return true
    }
}
