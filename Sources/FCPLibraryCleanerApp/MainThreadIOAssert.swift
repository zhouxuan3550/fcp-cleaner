import Foundation

/// 研发期门禁（P0-2.2）：标记「只允许在后台线程执行」的同步磁盘 I/O。
///
/// Xcode 的 Main Thread Checker 只能发现 AppKit/UIKit 的线程误用，看不见磁盘 I/O。
/// 这里用自定义包装器补上：Debug 构建下，被标记的函数一旦从主线程调用就立即断言失败，
/// 让「机械盘休眠唤醒 / NAS 抖动时主线程 stat() 冻住 UI」这类问题在开发与测试阶段暴露。
/// Release 构建为零开销空操作（`assert` 在优化构建中被整体移除）。
///
/// 用法：在同步磁盘访问函数入口写一行
/// `MainThreadIOAssert.assertOffMainThread("类型.函数名")`，并把该函数标为「只允许后台调用」。
enum MainThreadIOAssert {
    @inline(__always)
    static func assertOffMainThread(_ label: @autoclosure () -> String) {
        assert(!Thread.isMainThread, "主线程同步磁盘 I/O：\(label()) —— 机械盘/NAS 会冻住 UI，请改到后台执行")
    }
}
