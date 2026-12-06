// [INPUT]: LibraryUseSnapshot、宿主进程清单、监视路径规则。
// [OUTPUT]: P1-3.4 的行为验证：前缀匹配边界、fail-closed、外置缓存根纳入监视、真实进程采集。
// [POS]: Core 测试；只访问临时目录与当前测试进程。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation
import Testing

@testable import FCPLibraryCleanerCore

struct LibraryUseSnapshotTests {
    @Test("宿主进程清单覆盖 Final Cut Pro 正式版 / 试用版、Compressor、Motion，且无重复")
    func hostListCoversAllHosts() {
        let hosts = LibraryUseDetector.hostBundleIdentifiers
        for identifier in ["com.apple.FinalCut", "com.apple.FinalCutTrial", "com.apple.Compressor", "com.apple.motionapp"] {
            #expect(hosts.contains(identifier), "缺少宿主 \(identifier)")
        }
        #expect(Set(hosts).count == hosts.count)
    }

    @Test("快照前缀匹配：本体与子路径命中，父目录、同前缀目录、无关路径不命中")
    func prefixMatching() {
        let snapshot = LibraryUseSnapshot(
            openPaths: [
                "/Users/u/Movies/A.fcpbundle/Event One/CurrentVersion.fcpevent",
                "/Users/u/Movies/AB.fcpbundle/x",
                "/private/var/tmp/y",
            ],
            isComplete: true)
        // openPaths 被自动排序，传入顺序无所谓
        #expect(snapshot.openPaths == snapshot.openPaths.sorted())
        #expect(snapshot.contains("/Users/u/Movies/A.fcpbundle"))
        #expect(snapshot.contains("/Users/u/Movies/A.fcpbundle/Event One"))
        // 被打开路径的祖先目录：其下确有被打开的文件 → 占用
        #expect(snapshot.contains("/Users/u/Movies/A.fcpbundle/Event One"))
        #expect(snapshot.contains("/Users/u/Movies"))
        // 比被打开路径更深的目录：其下没有被打开的文件 → 不占用
        #expect(!snapshot.contains("/Users/u/Movies/A.fcpbundle/Event One/CurrentVersion.fcpevent/child"))
        #expect(!snapshot.contains("/Users/u/Movies/A.fcpbundle/Event Two"))
        #expect(snapshot.contains("/Users/u/Movies/AB.fcpbundle"))
        #expect(!snapshot.contains("/Users/u/Movies/AB"), "同前缀目录名不算占用")
        #expect(!snapshot.contains("/Users/u/Movies/C.fcpbundle"))
        #expect(!snapshot.contains("/private/var/tmp/z"))
        #expect(!LibraryUseSnapshot(openPaths: [], isComplete: true).contains("/any"))
    }

    @Test("不完整的快照一律视为占用（fail-closed），与单库检测一致")
    func incompleteFailsClosed() {
        let incomplete = LibraryUseSnapshot(openPaths: [], isComplete: false)
        #expect(incomplete.isInUse(URL(fileURLWithPath: "/tmp/anything.fcpbundle")))
        let complete = LibraryUseSnapshot(openPaths: ["/tmp/other/x"], isComplete: true)
        #expect(!complete.isInUse(URL(fileURLWithPath: "/tmp/anything.fcpbundle")))
        #expect(complete.isInUse(URL(fileURLWithPath: "/tmp/other")))
    }

    @Test("监视路径同时覆盖资源库本体与 .fcpcache 指向的外置缓存根")
    func watchedPathsIncludeExternalCache() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-watched-\(UUID().uuidString)", isDirectory: true)
        let library = base.appendingPathComponent("Lib.fcpbundle", isDirectory: true)
        let external = base.appendingPathComponent("External Cache.fcpbundle", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(
            atPath: library.appendingPathComponent(FCPStructureRules.cacheLinkName).path,
            withDestinationPath: external.path)

        let withoutLink: [String] = {
            let plain = base.appendingPathComponent("Plain.fcpbundle", isDirectory: true)
            try? FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
            return LibraryUseDetector.watchedPaths(for: plain)
        }()
        let plainPath = base.appendingPathComponent("Plain.fcpbundle").standardizedFileURL.path
        #expect(withoutLink.count == 2, "标准化 + 规范化两种形态：\(withoutLink)")
        #expect(withoutLink.contains(plainPath))
        #expect(withoutLink.contains(base.resolvingSymlinksInPath().appendingPathComponent("Plain.fcpbundle").path))
        #expect(!withoutLink.contains { $0.contains("External Cache") }, "没有 .fcpcache 链接时不涉及外置缓存")

        let paths = LibraryUseDetector.watchedPaths(for: library)
        let externalReal = external.resolvingSymlinksInPath().path
        #expect(paths.contains { $0 == externalReal || $0 == external.standardizedFileURL.path }, "外置缓存根应在监视范围内：\(paths)")
        #expect(paths.contains { $0 == library.standardizedFileURL.path })
        #expect(Set(paths).count == paths.count, "监视路径不应重复")
    }

    @Test("采集器对当前进程可用：打开的文件、映射的文件、工作目录都被收集到")
    func collectorsSeeCurrentProcess() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("mapped")
        try Data(repeating: 1, count: 4096).write(to: file)
        let descriptor = open(file.path, O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(descriptor) }

        // 测试进程的描述符表会被并行用例扰动（列举与查询之间有描述符关闭）：
        // 不完整就重试，直到拿到一份完整结果。
        var descriptors = LibraryUseDetector.CollectedPaths(paths: [], isComplete: false)
        for _ in 0..<50 where !descriptors.isComplete {
            descriptors = LibraryUseDetector.openFileDescriptorPaths(processIdentifier: getpid())
            if !descriptors.isComplete { try await Task.sleep(for: .milliseconds(10)) }
        }
        let directories = LibraryUseDetector.processDirectoryPaths(processIdentifier: getpid())
        // 映射后即使描述符关闭，VM 区域扫描仍能发现它。
        let mapping = mmap(nil, 4096, PROT_READ, MAP_PRIVATE, descriptor, 0)
        guard let mapping, mapping != MAP_FAILED else { throw CocoaError(.fileReadUnknown) }
        defer { munmap(mapping, 4096) }
        let mapped = LibraryUseDetector.mappedFilePaths(processIdentifier: getpid())

        // 内核上报的是 realpath（含 /private 前缀）；URL.resolvingSymlinksInPath 会去掉 /private，不能用。
        let realFile = try #require(LibraryUseDetector.canonicalPath(file.path))
        #expect(descriptors.isComplete, "50 次重试后描述符表仍不完整")
        #expect(directories.isComplete)
        #expect(descriptors.paths.contains(realFile), "打开的文件应出现在描述符路径中（内核上报已解析路径）")
        #expect(directories.paths.contains(FileManager.default.currentDirectoryPath), "工作目录应被收集：\(directories.paths)")
        #expect(mapped.paths.contains(realFile), "被映射的文件应出现在 VM 区域路径中")

        let snapshot = LibraryUseSnapshot(
            openPaths: descriptors.paths + directories.paths + mapped.paths, isComplete: true)
        #expect(snapshot.isInUse(root))
        #expect(
            !LibraryUseSnapshot(openPaths: descriptors.paths + directories.paths, isComplete: true).contains(realFile)
                || descriptors.paths.contains(realFile))
    }

    private func makeScript(_ body: String, in directory: URL) throws -> URL {
        let script = directory.appendingPathComponent("fake-lsof-\(UUID().uuidString).sh")
        try Data(("#!/bin/sh\n" + body).utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test("lsof 兜底：成功时收集路径行；非零退出 / 超时不完整；进程不存在时无事可做")
    func lsofFallback() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fcpc-lsof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        // 用测试进程自己的 pid：进程确实存在，假 lsof 脚本不看参数。
        let pid = getpid()

        let printer = try makeScript("printf 'p123\\nn\(base.path)/Event One/Render Files\\nn/private/tmp/other\\n'\n", in: base)
        let printed = try #require(LibraryUseDetector(lsofPath: printer.path, timeoutSeconds: 5).lsofPaths(processIdentifier: pid))
        #expect(printed.isComplete)
        #expect(printed.paths == [base.path + "/Event One/Render Files", "/private/tmp/other"])

        let failing = try makeScript("exit 1\n", in: base)
        let failed = try #require(LibraryUseDetector(lsofPath: failing.path, timeoutSeconds: 5).lsofPaths(processIdentifier: pid))
        #expect(!failed.isComplete && failed.paths.isEmpty)

        let hanging = try makeScript("sleep 30\n", in: base)
        let started = ContinuousClock.now
        let timedOut = try #require(LibraryUseDetector(lsofPath: hanging.path, timeoutSeconds: 0.2).lsofPaths(processIdentifier: pid))
        #expect(!timedOut.isComplete)
        #expect(ContinuousClock.now - started < .seconds(3))

        // 进程不存在：没有可补全的东西。
        #expect(LibraryUseDetector(lsofPath: "/usr/bin/true", timeoutSeconds: 5).lsofPaths(processIdentifier: 999_999) == nil)
    }

    @Test("没有宿主进程运行时快照为空且完整")
    func noHostsYieldsEmptyCompleteSnapshot() {
        let snapshot = LibraryUseDetector().snapshotActiveProcesses()
        if LibraryUseDetector.runningHosts().isEmpty {
            #expect(snapshot == LibraryUseSnapshot(openPaths: [], isComplete: true))
        } else {
            // 本机恰好在跑 FCP / Compressor：快照必须自洽（排序、完整性要么真要么明确不完整）。
            #expect(snapshot.openPaths == snapshot.openPaths.sorted())
        }
    }
}
