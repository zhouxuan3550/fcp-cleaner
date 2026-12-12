// [INPUT]: FSEventsCheckpoint 与目标资源库 URL。
// [OUTPUT]: FSEventsReplayState、FSEventsHistoryProbe（一次性历史事件探针）。
// [POS]: App 实时缓存层；提供历史回放状态机与实验性探针（Mutex 线程安全）。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import CoreServices
import Darwin
import Foundation
import Synchronization

enum FSEventsHistoryResult: Sendable, Equatable {
    case unchanged
    case changed
    case unavailable
}

final class FSEventsReplayState: Sendable {
    private struct State: Sendable {
        var historyDone = false
        var changed = false
        var didNotifyChange = false
    }

    private let state = Mutex(State())
    let wake = DispatchSemaphore(value: 0)
    private let onChange: (@Sendable () -> Void)?

    init(onChange: (@Sendable () -> Void)? = nil) { self.onChange = onChange }

    func receive(_ flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        var sawHistoryDone = false
        var sawChange = false
        for index in 0..<count {
            if flags[index] == FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) {
                sawHistoryDone = true
            } else {
                // Includes ordinary events, dropped history, wrap, root changes and mounts.
                sawChange = true
            }
        }

        let (shouldWake, shouldNotify) = state.withLock { current -> (Bool, Bool) in
            if sawHistoryDone { current.historyDone = true }
            if sawChange { current.changed = true }
            let wakeNow = current.changed || current.historyDone
            let notifyNow = sawChange && current.historyDone && !current.didNotifyChange
            if notifyNow { current.didNotifyChange = true }
            return (wakeNow, notifyNow)
        }
        if shouldWake { wake.signal() }
        if shouldNotify { onChange?() }
    }

    var result: FSEventsHistoryResult {
        state.withLock { current in
            current.changed ? .changed : (current.historyDone ? .unchanged : .unavailable)
        }
    }
}

private final class FSEventsProbeResult: Sendable {
    private let continuation: Mutex<CheckedContinuation<FSEventsHistoryResult, Never>?>
    init(_ continuation: CheckedContinuation<FSEventsHistoryResult, Never>) {
        self.continuation = Mutex(continuation)
    }

    func finish(_ result: FSEventsHistoryResult) {
        let pending = continuation.withLock { current -> CheckedContinuation<FSEventsHistoryResult, Never>? in
            let taken = current
            current = nil
            return taken
        }
        pending?.resume(returning: result)
    }
}

enum FSEventsHistoryProbe {
    // Experimental only: a just-written event can be delivered after
    // HistoryDone and FlushSync. Do not use an unchanged result for cache reuse
    // until that gap has a reliable synchronization barrier.
    // A stalled daemon can block FlushSync; permit at most one such worker.
    private static let gate = DispatchSemaphore(value: 1)

    static func compare(_ checkpoint: FSEventsCheckpoint, libraryURL: URL) async -> FSEventsHistoryResult {
        await withCheckedContinuation { continuation in
            guard gate.wait(timeout: .now()) == .success else {
                continuation.resume(returning: .unavailable)
                return
            }

            let result = FSEventsProbeResult(continuation)
            DispatchQueue.global(qos: .utility).async {
                defer { gate.signal() }
                result.finish(compareSynchronously(checkpoint, libraryURL: libraryURL))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { result.finish(.unavailable) }
        }
    }

    private static func compareSynchronously(_ checkpoint: FSEventsCheckpoint, libraryURL: URL) -> FSEventsHistoryResult {
        guard let before = FSEventsCheckpoint.capture(libraryURL: libraryURL), checkpoint.hasSameRoots(as: before) else {
            return .unavailable
        }
        for root in checkpoint.roots {
            let result = replay(root)
            if result != .unchanged { return result }
        }
        guard let after = FSEventsCheckpoint.capture(libraryURL: libraryURL), checkpoint.hasSameRoots(as: after) else {
            return .unavailable
        }
        return .unchanged
    }

    private static func replay(_ root: FSEventsCheckpoint.Root) -> FSEventsHistoryResult {
        var file = stat()
        guard stat(root.canonicalPath, &file) == 0 else { return .unavailable }

        let state = FSEventsReplayState()

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(state).toOpaque(), retain: nil, release: nil, copyDescription: nil)

        let callback: FSEventStreamCallback = { _, info, count, _, flags, _ in
            guard let info else { return }
            Unmanaged<FSEventsReplayState>.fromOpaque(info).takeUnretainedValue().receive(flags, count: count)
        }

        let paths = [root.relativePath] as CFArray
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
        guard let stream = FSEventStreamCreateRelativeToDevice(nil, callback, &context, file.st_dev, paths, root.eventID, 0.05, flags)
        else { return .unavailable }

        let queue = DispatchQueue(label: "com.fcpcleaner.fsevents-replay")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return .unavailable
        }
        defer {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            queue.sync {}
            FSEventStreamRelease(stream)
            withExtendedLifetime(state) {}
        }
        guard state.wake.wait(timeout: .now() + 3) == .success else { return .unavailable }
        guard state.result == .unchanged else { return state.result }
        FSEventStreamFlushSync(stream)
        queue.sync {}
        return state.result
    }
}
