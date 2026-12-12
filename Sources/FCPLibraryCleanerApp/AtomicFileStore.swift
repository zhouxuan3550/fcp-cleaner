// [INPUT]: 需要落盘的 Codable 状态（清理历史、事务日志、书签表、体积趋势等）。
// [OUTPUT]: 后台串行、原子替换、可防抖的文件存储 actor；主线程只持有内存快照。
// [POS]: App 持久化底座；调用方为各 @MainActor 状态仓库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation
import OSLog
import Synchronization

/// 泛型类型里不能放静态存储属性，日志器单独安放。
private enum PersistenceLog {
    static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "persistence")
}

/// 值的磁盘编码格式。
enum AtomicFileFormat: Sendable {
    case json
    case binaryPlist
}

/// 后台串行文件存储（actor）。读、写、原子替换全部在 actor 上执行，
/// `@MainActor` 调用方只持有内存快照——主线程上不再有任何磁盘 I/O
/// （机械盘休眠唤醒、网络卷抖动时同步 `stat` / `Data(contentsOf:)` 会直接冻住 UI）。
///
/// 写入节奏（同一实例只应有一个所有者）：
/// - `schedule(_:)`：防抖合并。静默 `debounce` 后只把最后一次的值落盘一次；
/// - `save(_:)`：立即落盘并等到写完——崩溃安全路径必须用它；
/// - `flush()`：把挂起的防抖写入立即落盘；
/// - `update(_:)`：在 actor 内原子地「读—改—写」，并发调用不会互相覆盖
///   （会丢弃同一实例上尚未落盘的 `schedule` 值）。
///
/// 落盘方式：写临时文件 →（`durable` 时刷盘）→ rename 替换。任何时刻磁盘上
/// 要么是完整的旧文件、要么是完整的新文件，不会出现半截 JSON。
actor AtomicFileStore<Value: Codable & Sendable> {
    /// 文件位置；不可变，调用方无需 await 即可引用（诊断、测试断言）。
    nonisolated let url: URL
    private let format: AtomicFileFormat
    private let debounce: Duration
    private let durable: Bool
    private var pending: Value?
    private var pendingTask: Task<Void, Never>?

    /// 最近一次写入失败的描述（nil = 上次写入成功）；诊断导出用。
    private(set) var lastWriteFailure: String?

    /// - Parameters:
    ///   - debounce: `schedule` 的静默窗口。
    ///   - durable: 写入后刷盘（F_FULLFSYNC，失败回退 fsync）。事务日志这类
    ///     「落盘后才允许执行危险操作」的文件必须开启；代价是每次写入多几毫秒到一秒。
    init(url: URL, format: AtomicFileFormat = .json, debounce: Duration = .milliseconds(300), durable: Bool = false) {
        self.url = url
        self.format = format
        self.debounce = debounce
        self.durable = durable
    }

    /// 文件不存在或无法解码时返回 nil（不抛错：启动路径不该被一个坏文件打断）。
    func load() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        switch format {
        case .json:
            return try? JSONDecoder().decode(Value.self, from: data)
        case .binaryPlist:
            return try? PropertyListDecoder().decode(Value.self, from: data)
        }
    }

    /// 立即原子写入；错误抛给调用方决定如何处置。
    func save(_ value: Value) throws {
        cancelPending()
        try write(value)
    }

    /// 非隔离入口：同步调用方直接调用（无需 await），值被送往 actor 排队。
    /// 带递增序号——任务的执行顺序没有严格保证，序号保证旧值不会覆盖新值。
    private let sequencer = Mutex(0)
    private var acceptedSequence = 0

    nonisolated func schedule(_ value: Value) {
        let sequence = sequencer.withLock { sequence -> Int in
            sequence += 1
            return sequence
        }
        Task {
            await enqueue(value, sequence: sequence)
        }
    }

    private func enqueue(_ value: Value, sequence: Int) {
        guard sequence > acceptedSequence else { return }
        acceptedSequence = sequence
        scheduleOnActor(value)
    }

    /// 防抖写入：连续调用只保留最后一次的值。
    private func scheduleOnActor(_ value: Value) {
        pending = value
        guard pendingTask == nil else { return }
        pendingTask = Task {
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            pendingTask = nil
            guard let value = pending else { return }
            pending = nil
            do {
                try write(value)
            } catch {
                recordFailure(error)
            }
        }
    }

    /// 把挂起的防抖写入立即落盘；没有挂起写入时直接返回。
    func flush() throws {
        guard pendingTask != nil, let value = pending else { return }
        cancelPending()
        try write(value)
    }

    /// 原子「读—改—写」。`transform` 留下 nil 表示删除文件。
    func update(_ transform: @Sendable (inout Value?) throws -> Void) throws {
        cancelPending()
        var current = load()
        try transform(&current)
        if let current {
            try write(current)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func remove() {
        cancelPending()
        try? FileManager.default.removeItem(at: url)
    }

    private func cancelPending() {
        pendingTask?.cancel()
        pendingTask = nil
        pending = nil
    }

    private func recordFailure(_ error: Error) {
        lastWriteFailure = error.localizedDescription
        PersistenceLog.logger.error("写入失败 \(self.url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }

    private func write(_ value: Value) throws {
        let data: Data
        switch format {
        case .json:
            data = try JSONEncoder().encode(value)
        case .binaryPlist:
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            data = try encoder.encode(value)
        }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if durable {
            try Self.writeDurably(data, to: url)
        } else {
            try data.write(to: url, options: .atomic)
        }
        lastWriteFailure = nil
    }

    /// 临时文件 → 刷盘 → rename → 目录刷盘。断电后磁盘上只会是完整的旧文件或新文件。
    private static func writeDurably(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var keepTemporary = false
        defer {
            close(descriptor)
            if !keepTemporary { try? FileManager.default.removeItem(at: temporary) }
        }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { throw CocoaError(.fileWriteUnknown) }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += written
            }
        }
        // macOS 的 fsync 不保证数据已离开磁盘缓存；F_FULLFSYNC 才是断电级的持久化。
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        keepTemporary = true
        // 目录项同样刷盘，确保 rename 本身在断电后可见。
        let directoryDescriptor = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { return }
        defer { close(directoryDescriptor) }
        _ = fsync(directoryDescriptor)
    }
}
