import FCPLibraryCleanerCore
import Foundation
import os

/// 清理前的 APFS 本地快照保护（设置可关，默认开）。
///
/// 实测约束（2026-11-15，macOS 27.2）：`tmutil localsnapshot` 的卷参数会被
/// 忽略，快照恒落在启动卷组——因此只有内置卷上的资源库受益；外置卷清理
/// 仍以废纸篓为唯一回滚保障。快照是 purgeable 的，系统可随时自动回收；
/// 创建失败绝不阻塞清理——它只是废纸篓之外的附加保险层。
enum APFSSnapshotGuard {
    private static let logger = Logger(subsystem: "com.fcplibrarycleaner", category: "snapshot")

    /// 本地快照通常亚秒级完成；30 秒仍未结束视为系统异常，放弃这层附加保险。
    static let snapshotTimeout: Duration = .seconds(30)

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter
    }()

    /// 对计划涉及的库创建本地快照；返回快照时间，失败/外置卷返回 nil。
    /// 卷判定与 tmutil 进程都在后台线程运行，主线程不做任何磁盘 I/O。
    static func prepareSnapshot(for plan: CleanupPlan, tmutilPath: String = "/usr/bin/tmutil", timeout: Duration = snapshotTimeout) async
        -> Date?
    {
        await Task.detached(priority: .userInitiated) {
            // 卷判定是一次 stat 级磁盘访问：机械盘休眠唤醒可达数秒，必须在后台。
            guard isOnBootDataVolume(plan.libraryURL) else { return nil }
            return run(tmutilPath: tmutilPath, timeout: timeout)
        }.value
    }

    /// 内置卷判定：实测 /tmp、/var/folders、/Users 的 volumeURL 均为 "/"。
    /// 同步磁盘访问——只允许在后台线程调用。
    static func isOnBootDataVolume(_ url: URL, fileManager: FileManager = FileManager.default) -> Bool {
        MainThreadIOAssert.assertOffMainThread("APFSSnapshotGuard.isOnBootDataVolume")
        guard let values = try? url.resourceValues(forKeys: [.volumeURLKey]),
            let volumeURL = values.allValues[.volumeURLKey] as? URL
        else { return false }
        return volumeURL.path == "/"
    }

    /// 同步磁盘访问 + 子进程——只允许在后台线程调用。
    static func run(tmutilPath: String, timeout: Duration = snapshotTimeout) -> Date? {
        MainThreadIOAssert.assertOffMainThread("APFSSnapshotGuard.run")
        let runner = SubprocessRunner(executable: tmutilPath, arguments: ["localsnapshot"], timeout: timeout)
        let output: SubprocessOutput
        do {
            output = try runner.run()
        } catch {
            logger.error("tmutil 无法启动: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let code = output.exitCode, code == 0 else {
            // 非零退出 / 超时 / 被信号终止：stderr 为空时用结束原因兜底。
            let stderr = output.standardErrorText.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = stderr.isEmpty ? output.terminationDescription : stderr
            logger.error("本地快照创建失败: \(message, privacy: .public)")
            return nil
        }

        let text = output.standardOutputText
        guard let marker = text.range(of: "Created local snapshot with date: "),
            let date = dateFormatter.date(from: String(text[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            logger.error("本地快照输出无法解析")
            return nil
        }
        logger.info("已创建清理前本地快照")
        return date
    }
}
