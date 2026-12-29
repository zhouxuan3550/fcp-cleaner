// [INPUT]: 临时样本与当前构建的命令行工具。
// [OUTPUT]: 参数约束和计划范围回归结果。
// [POS]: Core 测试，命令行只做预演。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation
import Testing

private struct CLITestError: Error { let message: String }

/// 仅在临时工作目录中运行只读扫描和清理预演。
struct CLIBehaviorTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private final class TestBundleToken {}

    private func cliBinary() throws -> URL {
        // swift test --scratch-path 时优先选择测试包同目录的本轮产物，避免跑到默认目录的旧 CLI。
        let products = Bundle(for: TestBundleToken.self).bundleURL.deletingLastPathComponent()
        if let path = ProcessInfo.processInfo.environment["FCP_TEST_PRODUCTS_DIR"] {
            let binary = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("fcp-library-scanner")
            guard FileManager.default.isExecutableFile(atPath: binary.path) else {
                throw CLITestError(message: "指定构建目录没有可执行的 fcp-library-scanner")
            }
            return binary
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            products.appendingPathComponent("fcp-library-scanner"),
            root.appendingPathComponent(".build/debug/fcp-library-scanner"),
            root.appendingPathComponent(".build/arm64-apple-macosx/debug/fcp-library-scanner"),
            root.appendingPathComponent(".build/x86_64-apple-macosx/debug/fcp-library-scanner"),
        ]
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw CLITestError(message: "未找到 fcp-library-scanner 编译产物（swift build 后重试）")
        }
        return binary
    }

    private func runCLI(_ arguments: [String]) throws -> (exit: Int32, stdout: String, stderr: String) {
        try #require(!arguments.contains("--force"), "CLI 行为测试只允许只读扫描与预演")
        let process = Process()
        process.executableURL = try cliBinary()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        process.currentDirectoryURL = base
        process.arguments = arguments
        let outPipe = Pipe()

        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        // 先读完输出再等待退出，避免大输出撑满管道缓冲区造成死锁。
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    private func reports(for arguments: [String]) throws -> [[String: Any]] {
        let run = try runCLI(arguments + ["--json"])
        try #require(run.exit == 0, "\(run.stderr)")
        let json = try #require(try JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == 1)
        return json["libraries"] as? [[String: Any]] ?? [json]
    }

    private func plannedRules(_ report: [String: Any]) throws -> [String] {
        let plan = try #require(report["plan"] as? [String: Any])
        let entries = try #require(plan["entries"] as? [[String: Any]])
        return try entries.map { entry in
            let item = try #require(entry["item"] as? [String: Any])
            return try #require(item["ruleID"] as? String)
        }.sorted()
    }

    /// 含深层渲染帧的库 fixture：Render Files/High Quality Media/uuid 子目录。
    private func makeLibrary(name: String, in parent: URL? = nil) throws -> URL {
        let root = parent ?? base
        let library = root.appendingPathComponent("\(name).fcpbundle", isDirectory: true)

        let event = library.appendingPathComponent("Event One")

        let render = event.appendingPathComponent("Render Files")

        let deep = render.appendingPathComponent("High Quality Media/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("db".utf8).write(to: library.appendingPathComponent("CurrentVersion.flexolibrary"))
        try Data("event".utf8).write(to: event.appendingPathComponent("CurrentVersion.fcpevent"))
        try Data(repeating: 0x52, count: 8192).write(to: deep.appendingPathComponent("frame.mov"))
        return library
    }

    /// 小型临时样本逐文件比较内容，目录保留尾部斜线。
    private func snapshot(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]))
        for case let url as URL in enumerator {
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                result[relative + "/"] = Data()
            } else {
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }

    @Test("scan 单库 --json：退出码 0，输出合法 JSON；裸路径向后兼容")

    func scanSingleLibraryJSON() throws {
        let library = try makeLibrary(name: "Single")
        defer { try? FileManager.default.removeItem(at: base) }

        let run = try runCLI(["scan", "--path", library.path, "--json"])
        #expect(run.exit == 0, "\(run.stderr)")

        let json = try JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: Any]
        #expect(json?["cacheItems"] != nil)
        #expect((json?["libraryURL"] as? String)?.contains("Single.fcpbundle") == true)
        // 裸路径（无子命令）= 只读扫描，保持 4.4 行为
        let bare = try runCLI([library.path])
        #expect(bare.exit == 0, "\(bare.stderr)")
        #expect(!bare.stdout.isEmpty)
    }

    @Test("scan 父目录 --json：递归发现有效库，无效包跳过，汇总字段齐全")

    func scanParentDirectoryJSON() throws {
        let parent = base.appendingPathComponent("Projects", isDirectory: true)

        let nested = parent.appendingPathComponent("2026", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        _ = try makeLibrary(name: "Alpha", in: parent)
        _ = try makeLibrary(name: "Beta", in: nested)
        // 无效包：缺数据库文件，必须被跳过
        let fake = parent.appendingPathComponent("Fake.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let run = try runCLI(["scan", "--path", parent.path, "--json"])
        #expect(run.exit == 0, "\(run.stderr)")

        let json = try #require(try JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: Any])

        let libraries = try #require(json["libraries"] as? [[String: Any]])
        #expect(libraries.count == 2)
        #expect((json["totalAllocatedSize"] as? Int64) ?? 0 > 0 || (json["totalAllocatedSize"] as? Int) ?? 0 > 0)
        #expect(json["totalCleanableSize"] != nil)
        #expect((json["failedPaths"] as? [String])?.isEmpty == true)

        let paths = libraries.compactMap { $0["path"] as? String }
        #expect(paths.contains { $0.contains("Alpha.fcpbundle") })
        #expect(paths.contains { $0.contains("Beta.fcpbundle") })
        #expect(!paths.contains { $0.contains("Fake.fcpbundle") })
    }

    @Test("clean 父目录默认 Dry-Run --json：磁盘零变化")

    func cleanParentDryRunLeavesDiskUntouched() throws {
        let parent = base.appendingPathComponent("Projects", isDirectory: true)
        _ = try makeLibrary(name: "Alpha", in: parent)
        _ = try makeLibrary(name: "Beta", in: parent)
        defer { try? FileManager.default.removeItem(at: base) }

        let before = try snapshot(parent)

        let run = try runCLI(["clean", "--path", parent.path, "--json"])
        #expect(run.exit == 0, "\(run.stderr)")

        let json = try #require(try JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: Any])

        let libraries = try #require(json["libraries"] as? [[String: Any]])
        #expect(libraries.count == 2)
        for library in libraries {
            #expect(library["status"] as? String == "dry-run")
            #expect(library["plan"] != nil)
        }
        #expect(try snapshot(parent) == before, "Dry-Run 改动了磁盘")
    }

    @Test("空路径和空白 Event 均为用法错误，不得默认为工作目录或全库")
    func rejectEmptyScope() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let library = try makeLibrary(name: "Scope")
        let blanks = ["", " \t\n", "　"]
        for blank in blanks {
            #expect(try runCLI([blank]).exit == 2)
        }
        for command in ["scan", "clean"] {
            let args = [command, "--dry-run", "--path"]
            #expect(try runCLI(args + ["--json"]).exit == 2)
            #expect(try runCLI(args + [library.path, "--event", "--json"]).exit == 2)
            for blank in blanks {
                #expect(try runCLI(args + [blank]).exit == 2)
                for path in [library.path, base.path] {
                    #expect(try runCLI(args + [path, "--event", blank]).exit == 2)
                }
            }
        }
    }

    @Test("低价值计划只含波形与缩略图，单库和批量的 scan 与 clean 使用同一范围")
    func lowValueOnlyPlans() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let library = try makeLibrary(name: "Mixed")
        for path in [
            "Shared Render Files", "Shared Proxy Media", "Shared Optimized Media",
            "Event One/Transcoded Media/Proxy Media", "Event One/Optimized Media",
            "Event One/Render Files/Peaks Data", "Event One/Render Files/Thumbnail Media",
            "Event Two/Render Files/Peaks Data",
        ] {
            let directory = library.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(repeating: 0x42, count: 4096).write(to: directory.appendingPathComponent("cache.bin"))
        }
        try Data("db".utf8).write(to: library.appendingPathComponent("Event Two/CurrentVersion.fcpevent"))
        let before = try snapshot(base)
        for path in [library.path, base.path] {
            for command in [["scan", "--plan"], ["clean", "--dry-run"]] {
                let args = command + ["--path", path, "--low-value-only"]
                let all = try reports(for: args)
                try #require(all.count == 1)
                #expect(try plannedRules(all[0]) == ["event.peaks-data", "event.peaks-data", "event.thumbnail-media"])
                let one = try reports(for: args + ["--event", "event one"])
                try #require(one.count == 1)
                #expect(try plannedRules(one[0]) == ["event.peaks-data", "event.thumbnail-media"])
                #expect(one[0]["vaultID"] == nil)
            }
        }
        let normal = try reports(for: ["clean", "--path", library.path, "--dry-run"])
        let rules = try plannedRules(#require(normal.first))
        #expect(rules.contains("event.proxy-media") && rules.contains("event.render-files"))
        #expect(!rules.contains("event.peaks-data"))
        #expect(try snapshot(base) == before)
    }

    @Test("keep-days 保护深层新帧和无法取得子项修改时间的空目录，仍允许旧缓存")
    func keepDaysProtectsFreshDeepRenders() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let library = try makeLibrary(name: "Fresh")
        let render = library.appendingPathComponent("Event One/Render Files")
        let old = library.appendingPathComponent("Shared Proxy Media")
        let empty = library.appendingPathComponent("Shared Optimized Media")
        let recent = library.appendingPathComponent("Shared Render Files")
        for directory in [old, empty, recent] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let oldDate = Date().addingTimeInterval(-3 * 86_400)
        for directory in [old, recent] {
            let file = directory.appendingPathComponent("frame.mov")
            try Data("old".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
        }
        // 让深层新渲染帧成为 Render Files 内唯一的新时间戳。
        let directories = try FileManager.default.subpathsOfDirectory(atPath: render.path)
            .map { render.appendingPathComponent($0) }
            .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
        try #require(directories.count == 2)
        for directory in directories + [render, old, empty] {
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: directory.path)
        }

        let before = try snapshot(base)
        for path in [library.path, base.path] {
            let args = ["clean", "--path", path, "--dry-run", "--keep-days", "1"]
            let all = try reports(for: args)
            try #require(all.count == 1)
            #expect(try plannedRules(all[0]) == ["library.shared-proxy-media"])
            let fresh = try reports(for: args + ["--event", "One"])
            #expect(fresh.first?["status"] as? String == "nothing-to-clean")
        }
        #expect(try snapshot(base) == before)
    }

    @Test("清理帮助说明隔离舱留存与关闭方式")
    func vaultHelp() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let help = try runCLI(["clean", "--help"])
        #expect(help.exit == 0)
        #expect(help.stdout.contains("--no-vault"))
        #expect(help.stdout.contains("隔离舱"))
        #expect(help.stdout.contains("不会自动清退"))
        #expect(help.stdout.contains("vaultID"))
        #expect(help.stdout.contains("vaultEstimatedBytes"))
    }

    @Test("用法错误一律退出码 2：缺 --path 值 / 缺 --keep-days 值 / 未知 --format")

    func usageErrorsExitTwo() throws {
        defer { try? FileManager.default.removeItem(at: base) }

        let library = try makeLibrary(name: "Usage")

        let danglingPath = try runCLI(["scan", "--path"])
        #expect(danglingPath.exit == 2)

        let cleanMissingPath = try runCLI(["clean"])
        #expect(cleanMissingPath.exit == 2)

        let danglingKeepDays = try runCLI(["clean", "--path", library.path, "--keep-days"])
        #expect(danglingKeepDays.exit == 2)

        let badFormat = try runCLI(["scan", "--path", library.path, "--format", "xml"])
        #expect(badFormat.exit == 2)

        let unknownFlag = try runCLI(["clean", "--path", library.path, "--bogus"])
        #expect(unknownFlag.exit == 2)
    }

    @Test("WP-5 自动化参数：schemaVersion=1、--event 子串过滤、--max-depth 限制目录发现深度")
    func automationFlagsAndSchemaVersion() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let shallowDir = base.appendingPathComponent("Work", isDirectory: true)
        let deepDir = shallowDir.appendingPathComponent("Level1/Level2", isDirectory: true)
        let shallowLib = try makeLibrary(name: "Shallow", in: shallowDir)
        _ = try makeLibrary(name: "Deep", in: deepDir)

        // 在 Shallow 库增加第二个 Event 以验证 --event 过滤
        let secondEvent = shallowLib.appendingPathComponent("Event Two/Render Files", isDirectory: true)
        try FileManager.default.createDirectory(at: secondEvent, withIntermediateDirectories: true)
        try Data("ev2".utf8).write(to: shallowLib.appendingPathComponent("Event Two/CurrentVersion.fcpevent"))
        try Data(repeating: 0x22, count: 4096).write(to: secondEvent.appendingPathComponent("frame.bin"))

        // 1) --event 仅保留匹配 Event Two 的计划条目，且 JSON 含 schemaVersion = 1
        let filteredRun = try runCLI(["clean", "--path", shallowLib.path, "--event", "Two", "--json"])
        #expect(filteredRun.exit == 0, "\(filteredRun.stderr)")
        let filteredJSON = try #require(try JSONSerialization.jsonObject(with: Data(filteredRun.stdout.utf8)) as? [String: Any])
        #expect(filteredJSON["schemaVersion"] as? Int == 1)
        let plan = try #require(filteredJSON["plan"] as? [String: Any])
        let entries = try #require(plan["entries"] as? [[String: Any]])
        #expect(entries.count == 1)

        // 2) --max-depth 1 只发现直属库 Shallow，不进入深层 Level1/Level2
        let depthRun = try runCLI(["scan", "--path", shallowDir.path, "--max-depth", "1", "--json"])
        #expect(depthRun.exit == 0, "\(depthRun.stderr)")
        let depthJSON = try #require(try JSONSerialization.jsonObject(with: Data(depthRun.stdout.utf8)) as? [String: Any])
        #expect(depthJSON["schemaVersion"] as? Int == 1)
        let libs = try #require(depthJSON["libraries"] as? [[String: Any]])
        #expect(libs.count == 1)
    }
}
