// [INPUT]: 高频扫描进度值与最小转发间隔。
// [OUTPUT]: 线程安全的节流合并器 ScanProgressCoalescer（Synchronization.Mutex）。
// [POS]: App 扫描调度辅助；把后台进度流降频后投递到主线程。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Synchronization

/// Coalesces scanner progress callbacks so the main actor receives at most one
/// update per minimum interval; when several callbacks land inside the window,
/// only the newest buffered value is forwarded later.
///
/// The tail of a suppressed burst is deliberately dropped rather than flushed:
/// scans finish by swapping in their result view, and cancels are independent
/// of this path, so no extra timer task is warranted.
final class ScanProgressCoalescer<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var pending: Value?
        var lastForwardedAt = ContinuousClock.now - Duration.seconds(3600)
    }

    private let state = Mutex(State())
    private let minimumInterval: Duration

    init(minimumInterval: Duration = .milliseconds(100)) {
        self.minimumInterval = minimumInterval
    }

    /// Returns nil while still inside the throttle window (value is buffered),
    /// or the progress to forward once the interval has elapsed.
    func consume(_ progress: Value, force: Bool = false) -> Value? {
        state.withLock { current in
            guard force || ContinuousClock.now - current.lastForwardedAt >= minimumInterval else {
                current.pending = progress
                return nil
            }
            current.lastForwardedAt = .now
            current.pending = nil
            return progress
        }
    }
}
