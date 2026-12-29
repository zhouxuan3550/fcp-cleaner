// [INPUT]: 来自 UI 或调用方的扫描取消信号。
// [OUTPUT]: 线程安全的 ScanControl 取消令牌与回调注册表（Synchronization.Mutex）。
// [POS]: Core 并发控制原语；向 detached 文件系统遍历安全传播取消请求。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Synchronization

/// A mutex-backed token lets UI cancellation reach detached filesystem traversal safely.
public final class ScanControl: Sendable {
    private struct State: Sendable {
        var cancelled = false
        var conserveIO = false
        var cancellationHandlers: [UUID: @Sendable () -> Void] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var conserveIO: Bool {
        get { state.withLock { $0.conserveIO } }
        set { state.withLock { $0.conserveIO = newValue } }
    }

    public func cancel() {
        let handlers: [@Sendable () -> Void] = state.withLock { current in
            guard !current.cancelled else { return [] }
            current.cancelled = true
            let pending = Array(current.cancellationHandlers.values)
            current.cancellationHandlers.removeAll()
            return pending
        }
        handlers.forEach { $0() }
    }

    public var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func registerCancellationHandler(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let id: UUID? = state.withLock { current in
            guard !current.cancelled else { return nil }
            let newID = UUID()
            current.cancellationHandlers[newID] = handler
            return newID
        }
        if id == nil {
            handler()
        }
        return id
    }

    func removeCancellationHandler(_ id: UUID?) {
        guard let id else { return }
        state.withLock { _ = $0.cancellationHandlers.removeValue(forKey: id) }
    }
}
