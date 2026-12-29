// [INPUT]: 资源库 URL、宿主进程（Final Cut Pro / 试用版 / Compressor / Motion）的内核句柄信息。
// [OUTPUT]: 单库占用判定、批量预检用的进程路径快照（LibraryUseSnapshot）。
// [POS]: Core 安全检测；任何失败模式一律 fail-closed（视为占用）。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Darwin
import Foundation

/// Detects whether a Final Cut Pro host currently has the given Library open.
///
/// FCP exposes no public per-Library lock API; its open database handles give a
/// reliable process-level signal without blocking unrelated Libraries merely
/// because FCP is running. Every failure mode — spawn error, non-zero exit, or
/// timeout — fails CLOSED (treated as "in use") so an unprobeable system never
/// waves a cleanup through.
public struct LibraryUseDetector: Sendable {
    /// 可能持有资源库文件句柄的宿主进程：Final Cut Pro 正式版与试用版、Compressor、Motion。
    /// 「发送到 Compressor」的批处理与 Motion 模板都会直接读写资源库媒体——
    /// 只盯正式版 FCP 会漏检这些后台访问者。
    public static let hostBundleIdentifiers: [String] = [
        "com.apple.FinalCut",
        "com.apple.FinalCutTrial",
        "com.apple.Compressor",
        "com.apple.motionapp",
    ]

    private let lsofPath: String
    private let timeoutSeconds: Double

    public init() {
        self.init(lsofPath: "/usr/sbin/lsof", timeoutSeconds: 10)
    }

    /// Injectable for deterministic tests.
    public init(lsofPath: String, timeoutSeconds: Double) {
        self.lsofPath = lsofPath
        self.timeoutSeconds = max(0.1, timeoutSeconds)
    }

    /// 单库实时占用检测。执行每个清理条目前都会调用，保持实时复核。
    public func libraryIsInUse(_ libraryURL: URL) -> Bool {
        blockingError(for: libraryURL) != nil
    }

    public func blockingError(for libraryURL: URL) -> CleanupError? {
        let hosts = Self.runningHosts()
        guard !hosts.isEmpty else { return nil }
        let paths = Self.watchedPaths(for: libraryURL)
        var unknown = false
        for host in hosts {
            switch probe(processIdentifier: host.processIdentifier, watchedPaths: paths) {
            case true: return .libraryInUse
            case false: continue
            case nil: unknown = true
            }
        }
        return unknown ? .usageUnknown : nil
    }

    /// 批量预检用：只扫一遍宿主进程，得到「当前被打开 / 映射的全部路径」。
    /// 之后对每个库的占用判断都是纯内存前缀匹配——N 个库不再各扫一次 FCP 的地址空间。
    /// 这只是预检阶段的建议性判断；真正执行每个计划前仍由 `libraryIsInUse` 实时复核。
    public func snapshotActiveProcesses() -> LibraryUseSnapshot {
        let hosts = Self.runningHosts()
        guard !hosts.isEmpty else { return LibraryUseSnapshot(openPaths: [], isComplete: true) }

        var paths = Set<String>()
        var isComplete = true
        for host in hosts {
            let pid = host.processIdentifier
            guard let start = Self.processStart(pid) else {
                // 扫描途中进程已退出：它不再持有任何文件，不计入不完整。
                if errno != ESRCH { isComplete = false }
                continue
            }
            let descriptors = Self.openFileDescriptorPaths(processIdentifier: pid)
            let directories = Self.processDirectoryPaths(processIdentifier: pid)
            let mapped = Self.mappedFilePaths(processIdentifier: pid)
            paths.formUnion(descriptors.paths + directories.paths + mapped.paths)
            var hostComplete =
                descriptors.isComplete && directories.isComplete && mapped.isComplete
                && Self.processStart(pid) == start
            if !hostComplete {
                // 内核接口给不出完整答案：与单库检测一致，退回 lsof 把这个进程的打开文件补全。
                // 整个批量预检里每个宿主最多退回一次。
                if let fallback = lsofPaths(processIdentifier: pid) {
                    paths.formUnion(fallback.paths)
                    hostComplete = fallback.isComplete && Self.processStart(pid) == start
                }
            }
            if !hostComplete { isComplete = false }
        }
        return LibraryUseSnapshot(openPaths: paths.sorted(), isComplete: isComplete)
    }

    /// lsof 兜底：`-Fn` 输出中以 `n` 开头的路径行。进程不存在时返回 nil（没有可补全的东西）；
    /// 无法启动 / 超时 / 非零退出 → `isComplete == false`。
    func lsofPaths(processIdentifier: pid_t) -> CollectedPaths? {
        guard Self.processStart(processIdentifier) != nil else { return nil }
        let runner = SubprocessRunner(
            executable: lsofPath, arguments: ["-a", "-p", String(processIdentifier), "-Fn"],
            timeout: .seconds(timeoutSeconds)
        )
        let output: SubprocessOutput
        do {
            output = try runner.run()
        } catch {
            return CollectedPaths(paths: [], isComplete: false)
        }
        guard output.exitCode == 0 else { return CollectedPaths(paths: [], isComplete: false) }
        let paths = output.standardOutputText.split(separator: "\n")
            .filter { $0.first == "n" }
            .map { String($0.dropFirst()) }
        return CollectedPaths(paths: paths, isComplete: true)
    }

    static func runningHosts() -> [NSRunningApplication] {
        hostBundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
    }

    /// 占用探测监视的路径：资源库本体 + 外置缓存根（`.fcpcache` 符号链接指向的包）。
    /// 两者各给「标准化」与「规范化（realpath）」两种形态——前者对应用户输入路径，
    /// 后者对应内核上报的已解析路径。
    static func watchedPaths(for libraryURL: URL) -> [String] {
        var roots = [libraryURL.standardizedFileURL]
        if let external = FCPStructureRules.externalCacheRoot(for: libraryURL) {
            roots.append(external)
        }
        var seen = Set<String>()
        return roots.flatMap { [$0.path, canonicalPath($0.path)].compactMap { $0 } }.filter { seen.insert($0).inserted }
    }

    /// Single-process inspection. Internal so tests can drive failure modes
    /// (missing binary, hanging tool) without a live Final Cut Pro instance.
    func detectInUse(processIdentifier: pid_t, libraryPath: String) -> Bool {
        detectInUse(processIdentifier: processIdentifier, watchedPaths: [libraryPath, Self.canonicalPath(libraryPath)].compactMap { $0 })
    }

    func detectInUse(processIdentifier: pid_t, watchedPaths: [String]) -> Bool {
        probe(processIdentifier: processIdentifier, watchedPaths: watchedPaths) ?? true
    }

    private func probe(processIdentifier: pid_t, watchedPaths: [String]) -> Bool? {
        if let result = Self.inspectProcess(processIdentifier: processIdentifier, watchedPaths: watchedPaths) {
            return result
        }
        return probeWithLsof(processIdentifier: processIdentifier, watchedPaths: watchedPaths)
    }

    /// 兜底的成功结论也要求两次检查对应同一进程。
    func probeWithLsof(processIdentifier: pid_t, watchedPaths: [String]) -> Bool? {
        guard let start = Self.processStart(processIdentifier),
            let fallback = lsofPaths(processIdentifier: processIdentifier), fallback.isComplete,
            Self.processStart(processIdentifier) == start
        else { return nil }
        return fallback.paths.contains { path in
            watchedPaths.contains { Self.pathMatches(path, libraryPath: $0) }
        }
    }

    static func canonicalPath(_ path: String) -> String? {
        var resolvedPath = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard path.withCString({ realpath($0, &resolvedPath) }) != nil else { return nil }
        return String(bytes: resolvedPath.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    /// Inspect descriptors, current/root directories and mapped files. A nil
    /// result means the inspection could not establish a complete answer.
    static func inspectProcess(processIdentifier: pid_t, libraryPath: String) -> Bool? {
        inspectProcess(
            processIdentifier: processIdentifier,
            watchedPaths: [libraryPath, canonicalPath(libraryPath)].compactMap { $0 }
        )
    }

    static func inspectProcess(processIdentifier: pid_t, watchedPaths: [String]) -> Bool? {
        guard let start = processStart(processIdentifier) else { return nil }
        let matches: (String) -> Bool = { path in
            watchedPaths.contains { pathMatches(path, libraryPath: $0) }
        }
        // 命中即占用——即使后面的列表不完整。三类信息都完整、且进程在扫描期间没有重启，
        // 才能给出确定性的「未占用」。
        let descriptors = openFileDescriptorPaths(processIdentifier: processIdentifier)
        if descriptors.paths.contains(where: matches) { return true }
        let directories = processDirectoryPaths(processIdentifier: processIdentifier)
        if directories.paths.contains(where: matches) { return true }
        let mapped = mappedFilePaths(processIdentifier: processIdentifier)
        if mapped.paths.contains(where: matches) { return true }
        guard descriptors.isComplete, directories.isComplete, mapped.isComplete,
            let end = processStart(processIdentifier), start == end
        else { return nil }
        return false
    }

    private static func processStart(_ pid: pid_t) -> [UInt64]? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return [info.pbi_start_tvsec, info.pbi_start_tvusec]
    }

    private static func pathMatches(_ path: String, libraryPath: String) -> Bool {
        path == libraryPath || path.hasPrefix(libraryPath + "/")
    }

    private static func decodedPath<T>(_ path: inout T) -> String? {
        withUnsafeBytes(of: &path) { bytes in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes[..<end], encoding: .utf8)
        }
    }

    /// 一次内核采集的结果：`isComplete == false` 表示内核未能给出完整、稳定的答案。
    struct CollectedPaths {
        var paths: [String]
        var isComplete: Bool
    }

    /// 进程的当前目录与根目录路径。
    static func processDirectoryPaths(processIdentifier: pid_t) -> CollectedPaths {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(processIdentifier, PROC_PIDVNODEPATHINFO, 0, &info, size) == size,
            let current = decodedPath(&info.pvi_cdir.vip_path),
            let root = decodedPath(&info.pvi_rdir.vip_path)
        else { return CollectedPaths(paths: [], isComplete: false) }
        return CollectedPaths(paths: [current, root].filter { !$0.isEmpty }, isComplete: true)
    }

    /// 进程内存映射的文件路径。区域数超限、超时或内核未给出完整区域时 `isComplete == false`。
    ///
    /// 区域上限按实测设定：一次重度 Final Cut Pro 会话（RSS 53GB）有 19 万个 VM 区域、
    /// 完整遍历约 305ms（约 1.6µs/区域）。上限放在 100 万以内仍低于 3 秒的时间上限，
    /// 真正的护栏是时间而不是数量。
    static func mappedFilePaths(processIdentifier: pid_t) -> CollectedPaths {
        let started = ContinuousClock.now
        var paths: [String] = []
        var address: UInt64 = 0
        var regions = 0
        while regions < 1_000_000 {
            if regions.isMultiple(of: 64), ContinuousClock.now - started > .seconds(3) {
                return CollectedPaths(paths: paths, isComplete: false)
            }
            var info = proc_regionwithpathinfo()
            let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
            errno = 0
            let bytes = proc_pidinfo(processIdentifier, PROC_PIDREGIONPATHINFO, address, &info, size)
            if bytes == 0, errno == EINVAL, regions > 0 {
                return CollectedPaths(paths: paths, isComplete: true)
            }
            guard bytes == size, let path = decodedPath(&info.prp_vip.vip_path) else {
                return CollectedPaths(paths: paths, isComplete: false)
            }
            if !path.isEmpty { paths.append(path) }
            if path.isEmpty, info.prp_vip.vip_vi.vi_stat.vst_ino != 0 {
                return CollectedPaths(paths: paths, isComplete: false)
            }
            let base = info.prp_prinfo.pri_address
            let length = info.prp_prinfo.pri_size
            let (next, overflow) = base.addingReportingOverflow(length)
            guard length > 0, !overflow, next > address else {
                return CollectedPaths(paths: paths, isComplete: false)
            }
            address = next
            regions += 1
        }
        return CollectedPaths(paths: paths, isComplete: false)
    }

    /// 进程打开的 vnode 描述符路径。有描述符在列举与查询之间关闭 / 变化时 `isComplete == false`。
    static func openFileDescriptorPaths(processIdentifier: pid_t) -> CollectedPaths {
        let elementSize = MemoryLayout<proc_fdinfo>.stride
        let bytesNeeded = proc_pidinfo(processIdentifier, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytesNeeded > 0 else { return CollectedPaths(paths: [], isComplete: false) }
        let capacity = Int(bytesNeeded) / elementSize + 32
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let byteCapacity = capacity * elementSize
        guard byteCapacity <= Int(Int32.max) else { return CollectedPaths(paths: [], isComplete: false) }
        let bytesRead = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(processIdentifier, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard bytesRead > 0, Int(bytesRead) < byteCapacity, Int(bytesRead) % elementSize == 0 else {
            return CollectedPaths(paths: [], isComplete: false)
        }
        var paths: [String] = []
        var incomplete = false
        for descriptor in descriptors.prefix(Int(bytesRead) / elementSize) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var details = vnode_fdinfowithpath()
            let count = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            let read = withUnsafeMutablePointer(to: &details) {
                proc_pidfdinfo(processIdentifier, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, $0, count)
            }
            guard read == count else {
                incomplete = true
                continue
            }
            let path: String? = withUnsafeBytes(of: &details.pvip.vip_path) { bytes in
                guard let end = bytes.firstIndex(of: 0), end > 0 else { return nil }
                return String(bytes: bytes[..<end], encoding: .utf8)
            }
            guard let path else {
                incomplete = true
                continue
            }
            paths.append(path)
        }
        return CollectedPaths(paths: paths, isComplete: !incomplete)
    }

    /// 兼容入口（测试用）：仅凭内存映射判断。
    static func mappedFileMatches(processIdentifier: pid_t, libraryPath: String) -> Bool? {
        guard let canonical = canonicalPath(libraryPath) else { return nil }
        let result = mappedFilePaths(processIdentifier: processIdentifier)
        if result.paths.contains(where: { pathMatches($0, libraryPath: canonical) }) { return true }
        return result.isComplete ? false : nil
    }

    /// 兼容入口（测试用）：仅凭当前目录 / 根目录判断。
    static func processDirectoriesMatch(processIdentifier: pid_t, libraryPath: String) -> Bool? {
        guard let canonical = canonicalPath(libraryPath) else { return nil }
        let result = processDirectoryPaths(processIdentifier: processIdentifier)
        if result.paths.contains(where: { pathMatches($0, libraryPath: canonical) }) { return true }
        return result.isComplete ? false : nil
    }

    /// 兼容入口（测试用）：仅凭描述符判断。
    static func openFileDescriptorMatches(processIdentifier: pid_t, libraryPath: String) -> Bool? {
        guard let canonical = canonicalPath(libraryPath) else { return nil }
        let result = openFileDescriptorPaths(processIdentifier: processIdentifier)
        if result.paths.contains(where: { pathMatches($0, libraryPath: canonical) }) { return true }
        return result.isComplete ? false : nil
    }
}

/// 宿主进程在某一时刻打开 / 映射的全部路径快照（批量预检用）。
public struct LibraryUseSnapshot: Sendable, Equatable {
    /// 已按字典序排序，前缀匹配走二分。
    let openPaths: [String]
    /// false = 至少一个宿主进程无法被完整探测。
    let isComplete: Bool

    public init(openPaths: [String], isComplete: Bool) {
        self.openPaths = openPaths.sorted()
        self.isComplete = isComplete
    }

    /// 任一宿主进程无法被完整探测时一律视为占用（与单库检测的 fail-closed 一致）。
    public func isInUse(_ libraryURL: URL) -> Bool {
        blockingError(for: libraryURL) != nil
    }

    public func blockingError(for libraryURL: URL) -> CleanupError? {
        if LibraryUseDetector.watchedPaths(for: libraryURL).contains(where: { contains($0) }) {
            return .libraryInUse
        }
        return isComplete ? nil : .usageUnknown
    }

    /// 同前缀的相邻目录可能排在子项之前，必须分别找原路径和带分隔符的前缀。
    func contains(_ path: String) -> Bool {
        let exact = lowerBound(path)
        if exact < openPaths.count, openPaths[exact] == path { return true }
        let prefix = path + "/"
        let child = lowerBound(prefix)
        return child < openPaths.count && openPaths[child].hasPrefix(prefix)
    }

    private func lowerBound(_ path: String) -> Int {
        var low = 0
        var high = openPaths.count
        while low < high {
            let mid = (low + high) / 2
            if openPaths[mid] < path { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
