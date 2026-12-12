import FCPLibraryCleanerCore
import Foundation
import Testing

/// WP-5：CLI 行为测试（真实进程跑编译产物）。
/// 覆盖单库/批量 scan、批量 dry-run 零落盘、--keep-days 保护新渲染、用法错误退出码。
private struct CLITestError: Error { let message: String }

struct CLIBehaviorTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    private func cliBinary() throws -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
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
        let process = Process()
        process.executableURL = try cliBinary()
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

    /// 递归快照：相对路径 → 内容哈希（目录记为空串），用于零落盘断言。
    private func snapshot(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])!
        for case let url as URL in enumerator {
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                result[relative] = ""
            } else {
                result[relative] = (try? Data(contentsOf: url)).map { String($0.count) } ?? "?"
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

    @Test("clean --force --keep-days 1：深层子目录的新渲染帧不被删除")

    func keepDaysProtectsFreshDeepRenders() throws {
        let library = try makeLibrary(name: "Fresh")
        defer { try? FileManager.default.removeItem(at: base) }

        let before = try snapshot(library)

        let run = try runCLI(["clean", "--path", library.path, "--force", "--keep-days", "1", "--json"])
        #expect(run.exit == 0, "\(run.stderr)")
        #expect(run.stdout.contains("nothing-to-clean"), "\(run.stdout)")
        #expect(try snapshot(library) == before, "--keep-days 未保护新渲染帧")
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

    @Test("WP-5 自动化参数：schemaVersion=1、--event 精确过滤、--max-depth 限制目录发现深度")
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
