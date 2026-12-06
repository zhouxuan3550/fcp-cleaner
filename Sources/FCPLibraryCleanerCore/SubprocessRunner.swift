import Darwin
import Foundation
import Synchronization

/// 一次性子进程的运行结果。
public struct SubprocessOutput: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// 正常退出，携带退出码。
        case exited(Int32)

        /// 被信号终止，携带信号编号。
        case signalled(Int32)

        /// 超过 timeout，已被终止阶梯结束。
        case timedOut

        /// 调用方 Task 被取消，已被终止阶梯结束。
        case cancelled
    }

    public let outcome: Outcome

    /// 进程结束前已收齐的 stdout / stderr（超时中止时为已获取的部分）。
    public let stdout: Data
    public let stderr: Data

    /// 子进程 PID（测试与诊断用；返回时进程已结束）。
    public let processIdentifier: pid_t

    public init(outcome: Outcome, stdout: Data = Data(), stderr: Data = Data(), processIdentifier: pid_t = 0) {
        self.outcome = outcome
        self.stdout = stdout
        self.stderr = stderr
        self.processIdentifier = processIdentifier
    }

    /// 进程是否已不存在（kill(pid, 0) 报 ESRCH）。
    public func processIsGone() -> Bool {
        kill(processIdentifier, 0) == -1 && errno == ESRCH
    }

    /// 仅正常退出时非 nil。
    public var exitCode: Int32? {
        if case .exited(let code) = outcome { return code }
        return nil
    }

    public var succeeded: Bool { exitCode == 0 }

    /// 面向日志与诊断文本的有损解码：非法 UTF-8 不会让整段输出丢失。
    public var standardOutputText: String { String(decoding: stdout, as: UTF8.self) }

    public var standardErrorText: String { String(decoding: stderr, as: UTF8.self) }

    /// 非 stderr 可用时的结束原因描述（如「timed out」「signal 15」）。
    public var terminationDescription: String {
        switch outcome {
        case .exited(let code): "exit \(code)"
        case .signalled(let signal): "signal \(signal)"
        case .timedOut: "timed out"
        case .cancelled: "cancelled"
        }
    }
}

public enum SubprocessError: Error, Sendable, Equatable {
    /// 可执行文件不存在或无法启动。
    case launchFailed(String)
}

/// 统一的子进程运行器：stdout 与 stderr **真并发**排空，超时必填。
///
/// 为什么必须并发排空：`Process` 的管道缓冲区只有 64KB。若先等 stderr 读到 EOF 再读
/// stdout，子进程一旦向 stdout 写满 64KB 就会阻塞在 write 上、再也关不掉 stderr，
/// 调用线程也就永远等不到 stderr 的 EOF——经典双管互锁。`DispatchQueue.sync`
/// 同样会阻塞调用线程，不是并发。这里用 `readabilityHandler` 让两条管道各自在
/// 数据到达时被读取，EOF 时自动收尾。
///
/// 超时阶梯：SIGTERM → 宽限 500ms → SIGKILL。进程退出后若仍有孙进程继承着管道写端，
/// 最多再等 1 秒即摘除回调并关闭读端，调用方绝不会挂死。
public struct SubprocessRunner: Sendable {
    /// SIGTERM 之后等待进程自行退出的宽限期。
    public static let terminateGrace: Duration = .milliseconds(500)

    /// 进程退出后等待管道 EOF 的上限；仅当孙进程继承了写端时才会用尽。
    private static let drainGrace: Duration = .seconds(1)

    /// SIGKILL 之后等待内核报告退出的上限（兜底，正常情况瞬时完成）。
    private static let killGrace: Duration = .seconds(5)

    public let executable: String
    public let arguments: [String]
    public let timeout: Duration
    public let currentDirectory: URL?
    public let environment: [String: String]

    /// - Parameter timeout: 必填。没有默认值，调用方必须为每个外部工具显式给出上限。
    public init(
        executable: String, arguments: [String], timeout: Duration,
        currentDirectory: URL? = nil, environment: [String: String] = [:]
    ) {
        self.executable = executable
        self.arguments = arguments
        self.timeout = timeout
        self.currentDirectory = currentDirectory
        self.environment = environment
    }

    /// 同步运行并等待结束。会阻塞调用线程，只应在后台线程上调用。
    public func run() throws -> SubprocessOutput {
        try run(control: Control())
    }

    /// 在独立任务中运行；调用方 Task 被取消时走同一终止阶梯并返回 `.cancelled`。
    public func output() async throws -> SubprocessOutput {
        let control = Control()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                try self.run(control: control)
            }.value
        } onCancel: {
            control.cancel()
        }
    }

    // MARK: - 实现

    private enum Interrupt { case timedOut, cancelled }

    private func run(control: Control) throws -> SubprocessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        if !environment.isEmpty { process.environment = environment }
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()

        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.terminationHandler = { _ in control.exited.signal() }

        do {
            try process.run()
        } catch {
            for handle in [
                outPipe.fileHandleForReading, outPipe.fileHandleForWriting,
                errPipe.fileHandleForReading, errPipe.fileHandleForWriting,
            ] {
                try? handle.close()
            }
            throw SubprocessError.launchFailed(error.localizedDescription)
        }

        let group = DispatchGroup()

        let outSink = StreamSink(group: group)

        let errSink = StreamSink(group: group)

        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading
        outSink.attach(outRead)
        errSink.attach(errRead)

        let interrupt = waitforExit(process: process, control: control, deadline: DispatchTime.now().adding(timeout))
        if interrupt != nil {
            terminate(process: process, control: control)
        }

        let outcome = outcome(process: process, interrupt: interrupt)
        // 进程已结束：其持有的写端随之关闭，两条管道随即 EOF。
        // 若孙进程仍继承着写端，则到点强制收尾，绝不无限等待。
        defer {
            outSink.detach(outRead)
            errSink.detach(errRead)
        }
        _ = group.wait(timeout: DispatchTime.now().adding(Self.drainGrace))
        return SubprocessOutput(
            outcome: outcome, stdout: outSink.bytes, stderr: errSink.bytes,
            processIdentifier: process.processIdentifier)
    }

    /// 等到进程退出、超时或调用方取消；返回中断原因（nil = 正常等到退出）。
    private func waitforExit(process: Process, control: Control, deadline: DispatchTime) -> Interrupt? {
        while true {
            let result = control.exited.wait(timeout: deadline)
            if control.isCancelled && process.isRunning { return .cancelled }
            if !process.isRunning { return nil }
            if result == .timedOut { return .timedOut }
        }
    }

    /// SIGTERM → 宽限 → SIGKILL，并等到内核确认退出。
    private func terminate(process: Process, control: Control) {
        let pid = process.processIdentifier
        guard process.isRunning else { return }
        kill(pid, SIGTERM)
        if awaitExit(process: process, control: control, until: DispatchTime.now().adding(Self.terminateGrace)) { return }
        guard process.isRunning else { return }
        kill(pid, SIGKILL)
        _ = awaitExit(process: process, control: control, until: DispatchTime.now().adding(Self.killGrace))
    }

    private func awaitExit(process: Process, control: Control, until deadline: DispatchTime) -> Bool {
        while true {
            let result = control.exited.wait(timeout: deadline)
            if !process.isRunning { return true }
            if result == .timedOut { return false }
        }
    }

    private func outcome(process: Process, interrupt: Interrupt?) -> SubprocessOutput.Outcome {
        if let interrupt {
            return interrupt == .timedOut ? .timedOut : .cancelled
        }
        guard !process.isRunning else { return .timedOut }
        if process.terminationReason == .uncaughtSignal {
            return .signalled(process.terminationStatus)
        }
        return .exited(process.terminationStatus)
    }
}

extension DispatchTime {
    /// SDK 未提供 DispatchTime + Duration，按秒/阿秒分量换算。
    fileprivate func adding(_ duration: Duration) -> DispatchTime {
        let (seconds, attoseconds) = duration.components
        return self + .seconds(Int(seconds)) + .nanoseconds(Int(attoseconds / 1_000_000_000))
    }
}

/// 退出信号：terminationHandler 与调用方取消共用同一个信号量。
private final class Control: Sendable {
    let exited = DispatchSemaphore(value: 0)

    private let cancelled = Mutex(false)

    var isCancelled: Bool { cancelled.withLock { $0 } }

    func cancel() {
        cancelled.withLock { $0 = true }
        exited.signal()
    }
}

/// 单条管道的汇：数据到达即读走，EOF 时摘除回调并对 DispatchGroup leave（保证只做一次）。
private final class StreamSink: Sendable {
    private struct State {
        var data = Data()

        var finished = false
    }

    private let state = Mutex(State())

    private let group: DispatchGroup

    init(group: DispatchGroup) {
        self.group = group
    }

    func attach(_ handle: FileHandle) {
        group.enter()
        handle.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                if state.withLock({ state -> Bool in
                    let first = !state.finished
                    state.finished = true
                    return first
                }) {
                    group.leave()
                }
            } else {
                state.withLock { $0.data.append(chunk) }
            }
        }
    }

    /// 兜底收尾（幂等）：尚未 EOF 的管道摘除回调并补上 leave。
    ///
    /// 这里不显式 close 读端：正在执行的回调块持有 handle 的强引用，
    /// 由 Pipe / FileHandle 释放时的 deinit 关闭 fd 才不会与在途的
    /// `availableData` 调用竞争。孙进程下次写入会收到 EPIPE 而退出。
    func detach(_ handle: FileHandle) {
        handle.readabilityHandler = nil
        let shouldLeave = state.withLock { state -> Bool in
            let first = !state.finished
            state.finished = true
            return first
        }
        if shouldLeave { group.leave() }
    }

    var bytes: Data { state.withLock { $0.data } }
}
