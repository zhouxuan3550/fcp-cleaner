// [INPUT]: SubprocessRunner —— 统一子进程运行器（真并发排空 + 超时阶梯）。
// [OUTPUT]: 双管互锁、挂起进程、忽略 SIGTERM、孙进程占管、取消等边界的行为验证。
// [POS]: Core 测试；只调用系统自带 /bin/sh、/bin/sleep、dd。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation
import Testing

@testable import FCPLibraryCleanerCore

struct SubprocessRunnerTests {
    private let shell = "/bin/sh"

    /// 256KB：远超 macOS 管道 64KB 缓冲区。
    private let blockSize = 262_144

    private func timed(_ body: () throws -> SubprocessOutput) throws -> (SubprocessOutput, Duration) {
        let start = ContinuousClock.now
        let output = try body()
        return (output, ContinuousClock.now - start)
    }

    @Test("先写满 256KB stdout 再写 256KB stderr：1 秒内无死锁完成且数据完整")

    func largeStdoutThenStderr() throws {
        let runner = SubprocessRunner(
            executable: shell,
            arguments: [
                "-c",
                "dd if=/dev/zero bs=4096 count=64 >&1 2>/dev/null; dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null",
            ],
            timeout: .seconds(10))
        let (output, duration) = try timed { try runner.run() }
        #expect(output.exitCode == 0)
        #expect(output.stdout.count == blockSize)
        #expect(output.stderr.count == blockSize)
        #expect(duration < .seconds(1), "耗时 \(duration) 超出 1 秒")
    }

    @Test("stderr 先写满再写 stdout：同样无死锁")

    func largeStderrThenStdout() throws {
        let runner = SubprocessRunner(
            executable: shell,
            arguments: [
                "-c",
                "dd if=/dev/zero bs=4096 count=64 >&2 2>/dev/null; dd if=/dev/zero bs=4096 count=64 >&1 2>/dev/null",
            ],
            timeout: .seconds(10))
        let (output, duration) = try timed { try runner.run() }
        #expect(output.stdout.count == blockSize)
        #expect(output.stderr.count == blockSize)
        #expect(duration < .seconds(1))
    }

    @Test("两条管道交替各写 256KB：数据不串流、不丢失")

    func interleavedStreams() throws {
        let runner = SubprocessRunner(
            executable: shell,
            arguments: [
                "-c",
                "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32; do "
                    + "dd if=/dev/zero bs=8192 count=1 >&1 2>/dev/null; dd if=/dev/zero bs=8192 count=1 >&2 2>/dev/null; done",
            ],
            timeout: .seconds(10))
        let (output, duration) = try timed { try runner.run() }
        #expect(output.exitCode == 0)
        #expect(output.stdout.count == blockSize)
        #expect(output.stderr.count == blockSize)
        #expect(duration < .seconds(2))
    }

    @Test("永不退出的进程：按超时安全返回且进程已被杀死")

    func hangingProcessTimesOut() throws {
        let runner = SubprocessRunner(executable: "/bin/sleep", arguments: ["600"], timeout: .milliseconds(200))

        let (output, duration) = try timed { try runner.run() }
        #expect(output.outcome == .timedOut)
        #expect(duration < .seconds(1), "超时后应在 1 秒内返回，实际 \(duration)")
        #expect(output.processIdentifier > 0)
        #expect(output.processIsGone())
    }

    @Test("忽略 SIGTERM 的进程：500ms 宽限后 SIGKILL，已写出的部分输出保留")

    func stubbornProcessIsKilled() throws {
        let runner = SubprocessRunner(
            executable: shell, arguments: ["-c", "trap '' TERM; echo ready; while true; do sleep 1; done"],
            timeout: .milliseconds(200))
        let (output, duration) = try timed { try runner.run() }
        #expect(output.outcome == .timedOut)
        #expect(duration >= SubprocessRunner.terminateGrace)
        #expect(duration < .seconds(4), "SIGKILL 阶梯应在 4 秒内结束，实际 \(duration)")
        #expect(output.standardOutputText == "ready\n")
        #expect(output.processIsGone())
    }

    @Test("孙进程继承管道写端：调用方仍按时返回，不被残留句柄挂死")

    func orphanedGrandchildDoesNotBlock() throws {
        // 两条命令让 sh 不做 exec 优化：sh 被 SIGTERM 后，sleep 5 孙进程仍握着管道写端。
        let runner = SubprocessRunner(executable: shell, arguments: ["-c", "sleep 5; echo late"], timeout: .milliseconds(200))

        let (output, duration) = try timed { try runner.run() }
        #expect(output.outcome == .timedOut)
        #expect(duration < .seconds(3), "残留句柄应在 3 秒内收尾，实际 \(duration)")
        #expect(output.processIsGone())
    }

    @Test("可执行文件不存在：抛出 launchFailed")

    func launchFailureThrows() {
        let runner = SubprocessRunner(executable: "/nonexistent/tool-\(UUID().uuidString)", arguments: [], timeout: .seconds(1))
        #expect(throws: SubprocessError.self) { try runner.run() }
    }

    @Test("非零退出码与 stderr 原样带回")

    func nonZeroExitCarriesStderr() throws {
        let runner = SubprocessRunner(executable: shell, arguments: ["-c", "echo oops >&2; exit 3"], timeout: .seconds(5))

        let output = try runner.run()
        #expect(output.exitCode == 3)
        #expect(output.succeeded == false)
        #expect(output.standardErrorText == "oops\n")
        #expect(output.terminationDescription == "exit 3")
    }

    @Test("被信号终止的进程归为 signalled")

    func signalledProcess() throws {
        let runner = SubprocessRunner(executable: shell, arguments: ["-c", "kill -TERM $$"], timeout: .seconds(5))
        #expect(try runner.run().outcome == .signalled(SIGTERM))
    }

    @Test("工作目录与环境变量生效")

    func workingDirectoryAndEnvironment() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let runner = SubprocessRunner(
            executable: shell, arguments: ["-c", "pwd; echo $FCP_RUNNER_PROBE"],
            timeout: .seconds(5), currentDirectory: directory,
            environment: ["FCP_RUNNER_PROBE": "hello"])
        let lines = try runner.run().standardOutputText.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines.last == "hello")
        #expect(
            URL(fileURLWithPath: String(lines[0])).standardizedFileURL.path
                == directory.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    @Test("调用方取消：走终止阶梯并返回 cancelled")

    func cancellationEndsProcess() async throws {
        let runner = SubprocessRunner(executable: "/bin/sleep", arguments: ["600"], timeout: .seconds(30))

        let task = Task.detached { try await runner.output() }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()

        let start = ContinuousClock.now
        let output = try await task.value
        #expect(output.outcome == .cancelled)
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(output.processIsGone())
    }
}
