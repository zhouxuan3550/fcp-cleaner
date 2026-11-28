import AppKit

import Foundation

import UniformTypeIdentifiers

import FCPLibraryCleanerCore



// MARK: - 诊断数据模型



struct VolumeDiagnosticsEntry: Codable, Sendable {

    let libraryName: String

    let libraryPath: String

    let volumeName: String

    let mounted: Bool?

    let writable: Bool?

    let checkedAt: Date?

    let lastAccessibleAt: Date?

    let lastKnownTotalSize: Int64?

    let lastKnownCleanableSize: Int64?

    let scanError: String?

    let cleanupError: String?

}



struct BookmarkStatusReport: Codable, Sendable {

    let libraryBookmarkCount: Int

    let workDirectoryBookmarkCount: Int

    let storedLibraryArchiveBytes: Int?

    let storedWorkDirectoryArchiveBytes: Int?

}



struct DiagnosticsFailure: Codable, Sendable {

    let date: Date

    let libraryName: String

    let errorMessages: [String]

}



enum DiagnosticsOutcome: Sendable {

    case success

    case failure(String)

}



// MARK: - 打包器（无副作用纯流程，便于测试）



enum DiagnosticsWriter {

    /// 隐私防线：输出文本一律将用户主目录前缀替换为 `~`。应用自身的 os.log 已在源头做路径哈希脱敏，

    /// 这里是导出侧的第二道防线。

    static func redact(_ text: String, homeDirectory: String) -> String {

        guard !homeDirectory.isEmpty, homeDirectory != "/" else { return text }

        return text.replacingOccurrences(of: homeDirectory, with: "~")

    }



    static func suggestedFileName(now: Date = Date()) -> String {

        let formatter = DateFormatter()

        formatter.dateFormat = "yyyyMMdd-HHmm"

        return "FCP-Cleaner-Diagnostics-\(formatter.string(from: now)).zip"

    }



    /// 组装诊断包：写文件 → /usr/bin/zip → 移动到用户选择的位置。全部在调用方提供的后台上下文执行。

    static func writeBundle(

        to destination: URL,

        logText: String,

        volumeReports: [VolumeDiagnosticsEntry],

        mediaInventories: [String] = [],

        bookmarkStatus: BookmarkStatusReport,

        failures: [DiagnosticsFailure],

        systemInfo: String,

        homeDirectory: String = NSHomeDirectory()

    ) -> DiagnosticsOutcome {

        let fileManager = FileManager.default

        let staging = fileManager.temporaryDirectory

            .appendingPathComponent("fcpc-diagnostics-\(UUID().uuidString)", isDirectory: true)

        defer { try? fileManager.removeItem(at: staging) }

        do {

            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)



            try redact(logText, homeDirectory: homeDirectory)

                .data(using: .utf8)

                .map { try $0.write(to: staging.appendingPathComponent("os-log.txt"), options: .atomic) }



            try encodeRedacted(volumeReports, homeDirectory: homeDirectory).map {

                try $0.write(to: staging.appendingPathComponent("volume-access.json"), options: .atomic)

            }

            try encode(bookmarkStatus).map {

                try $0.write(to: staging.appendingPathComponent("bookmarks.json"), options: .atomic)

            }

            try encodeRedacted(failures, homeDirectory: homeDirectory).map {

                try $0.write(to: staging.appendingPathComponent("recent-failures.json"), options: .atomic)

            }

            // v5.0 3.3：Original Media 只读清单（逐库一文件）。

            let inventories = mediaInventories.filter { !$0.isEmpty }

            if !inventories.isEmpty {

                try inventories.joined(separator: "\n\n")

                    .data(using: .utf8)

                    .map { try $0.write(to: staging.appendingPathComponent("original-media-inventory.txt"), options: .atomic) }

            }

            try redact(systemInfo, homeDirectory: homeDirectory)

                .data(using: .utf8)

                .map { try $0.write(to: staging.appendingPathComponent("system-info.txt"), options: .atomic) }



            let archive = staging.deletingLastPathComponent()

                .appendingPathComponent("FCP-Cleaner-Diagnostics-\(UUID().uuidString).zip")

            try runZip(sourceDirectory: staging, outputURL: archive)

            if fileManager.fileExists(atPath: destination.path) {

                try fileManager.removeItem(at: destination)

            }

            try fileManager.moveItem(at: archive, to: destination)

            return .success

        } catch {

            return .failure(error.localizedDescription)

        }

    }



    /// 近 1 小时应用日志。subsystem 与 CleanupEngine/扫描心跳一致；路径脱敏已在打点时内建。

    static func collectRecentLog(minutes: Int = 60, executablePath: String = "/usr/bin/log") -> String {

        let process = Process()

        process.executableURL = URL(fileURLWithPath: executablePath)

        process.arguments = [

            "show", "--style", "compact", "--last", "\(minutes)m",

            "--predicate", "subsystem == \"com.fcplibrarycleaner\"",

        ]

        let pipe = Pipe()

        let errorPipe = Pipe()

        process.standardOutput = pipe

        process.standardError = errorPipe

        do {

            try process.run()

            // stderr 必须与 stdout 并行排空：串行读取时 stderr 写满 64KB 管道

            // 会令 log show 进程阻塞，stdout 永不 EOF，导出从此永久挂起。

            let stderrData = DispatchQueue.global(qos: .utility).sync {

                errorPipe.fileHandleForReading.readDataToEndOfFile()

            }

            let data = pipe.fileHandleForReading.readDataToEndOfFile()

            process.waitUntilExit()

            let output = String(data: data, encoding: .utf8) ?? ""

            if process.terminationStatus != 0 {

                let message = String(data: stderrData, encoding: .utf8) ?? String(localized: "未知错误")

                return String(format: String(localized: "log show 失败（exit %@）：%@"), String(process.terminationStatus), String(message))

            }

            return output.isEmpty ? String(format: String(localized: "（近 %@ 分钟无日志）"), String(minutes)) : output

        } catch {

            return String(format: String(localized: "log show 无法启动：%@"), String(error.localizedDescription))

        }

    }



    /// v5.0 3.3：Original Media 只读清单（供用户在 FCP 内对照复查孤立媒体）。
    /// 引用关系无法从可读数据可靠推导——报告仅列出文件与体积，绝不判定孤立。
    static func mediaInventory(for record: LibraryRecord, fileManager: FileManager = .default) -> String {
        // 真实 FCP 库的 Original Media 位于各 Event 子目录下（实测取证），
        // 逐一枚举事件目录内的 Original Media（库根直挂的旧式布局也兼容）。
        let roots: [URL] = {
            var found: [URL] = []
            let direct = record.url.appendingPathComponent("Original Media", isDirectory: true)
            if fileManager.fileExists(atPath: direct.path) { found.append(direct) }
            let children = (try? fileManager.contentsOfDirectory(
                at: record.url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                let eventOriginal = child.appendingPathComponent("Original Media", isDirectory: true)
                if fileManager.fileExists(atPath: eventOriginal.path) { found.append(eventOriginal) }
            }
            return found
        }()
        guard !roots.isEmpty else { return "" }
        var lines: [String] = []
        var total: Int64 = 0
        var count = 0
        for root in roots {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                options: []
            ) else { continue }
            let rootLabel = root.deletingLastPathComponent().lastPathComponent  // Event 名
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                guard values?.isDirectory != true, let size = values?.fileSize else { continue }
                count += 1
                total += Int64(size)
                if count <= 200 {
                    let relative = url.path.replacingOccurrences(of: root.path, with: "")
                    lines.append("  [\(rootLabel)]\(relative) — \(FormatHelpers.bytes(Int64(size)))")
                }
            }
        }
        guard count > 0 else { return "" }
        var header = String(format: String(localized: "Original Media 媒体清单（%@ 个文件，共 %@）"), String(count), FormatHelpers.bytes(total))
        header += "\n" + String(localized: "引用关系需在 Final Cut Pro 内对照复查，本报告不判定孤立性。")
        if count > 200 {
            header += "\n" + String(format: String(localized: "（仅列出前 200 项）"))
        }
        return header + "\n" + lines.joined(separator: "\n")
    }

    static func systemInfo(libraryCount: Int, scanHealth: ScanHealthSummary, homeDirectory: String = NSHomeDirectory()) -> String {

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"

        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

        let processInfo = ProcessInfo.processInfo

        let lines = [

            String(localized: "FCP Cleaner 诊断信息"),

            String(format: String(localized: "导出时间：%@"), String(Date().formatted(date: .abbreviated, time: .standard))),

            String(format: String(localized: "应用版本：%@（Build %@）"), String(version), String(build)),

            String(format: String(localized: "系统：%@"), String(processInfo.operatingSystemVersionString)),

            String(format: String(localized: "架构：%@ 核 / %@ 内存"), String(processInfo.activeProcessorCount), String(processInfo.physicalMemory.formatted())),

            String(format: String(localized: "资源库：%@ 个（已扫描 %@，其中增量复用 %@，失败 %@）"), String(libraryCount), String(scanHealth.scanned), String(scanHealth.cacheReused), String(scanHealth.failed.count)),

            String(format: String(localized: "主目录：%@"), String(homeDirectory)),

        ]

        return lines.joined(separator: "\n")

    }



    private static func encode<T: Encodable>(_ value: T) throws -> Data? {

        let encoder = JSONEncoder()

        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

        encoder.dateEncodingStrategy = .iso8601

        return try encoder.encode(value)

    }



    /// JSON 字符串字段同样执行主目录脱敏，避免资源库路径和错误信息泄露用户名。

    static func encodeRedacted<T: Encodable>(_ value: T, homeDirectory: String) throws -> Data? {

        guard let data = try encode(value),

              let json = String(data: data, encoding: .utf8) else { return nil }

        return redact(json, homeDirectory: homeDirectory).data(using: .utf8)

    }



    private static func runZip(sourceDirectory: URL, outputURL: URL) throws {

        let process = Process()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")

        process.arguments = ["-qr", outputURL.path, "."]

        process.currentDirectoryURL = sourceDirectory

        let errorPipe = Pipe()

        process.standardError = errorPipe

        try process.run()

        process.waitUntilExit()

        guard process.terminationStatus == 0 else {

            let message = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? String(localized: "未知错误")

            throw CleanupError.trashFailed(outputURL, String(format: String(localized: "zip 打包失败：%@"), String(message)))

        }

    }

}
