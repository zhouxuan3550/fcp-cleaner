// [INPUT]: 系统 Application Support 目录路径。
// [OUTPUT]: FCP Cleaner 结构化状态文件的统一目录（Application Support/com.fcpcleaner.app/State/）。
// [POS]: App 持久化分层目录定义；隔离大体积结构化数据与 UserDefaults 轻量偏好。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

enum AppStateDirectory {
    /// 结构化状态文件目录（书签表、体积趋势、吞吐样本等），避免撑大 cfprefsd 管理的 UserDefaults plist。
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.fcpcleaner.app", isDirectory: true)
            .appendingPathComponent("State", isDirectory: true)
    }

    static func fileURL(_ fileName: String, in directory: URL = defaultDirectory) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }
}
