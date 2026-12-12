// [INPUT]: 工作目录 URL 与批量扫描/清理参数。
// [OUTPUT]: 逐库只读扫描或顺序清理的批量报告与退出码。
// [POS]: fcp-library-scanner 批量模式；单库失败不中断其余库。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

enum BatchOperations {
    /// 递归发现目录下全部有效 .fcpbundle：遇包即 skipDescendants，
    /// 不穿透符号链接，隐藏目录跳过；支持 maxDepth 限制递归深度。
    static func discoverLibraries(
        in directory: URL,
        maxDepth: Int? = nil,
        fileManager: FileManager = .default
    ) -> [URL] {
        guard
            let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else { return [] }

        let baseComponentsCount = directory.standardizedFileURL.pathComponents.count
        var found: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values.isDirectory == true else { continue }
            let depth = max(1, url.standardizedFileURL.pathComponents.count - baseComponentsCount)
            if url.pathExtension.lowercased() == "fcpbundle" {
                enumerator.skipDescendants()
                if LibraryDiscoveryRules.isValidLibraryBundle(url, fileManager: fileManager) {
                    found.append(url)
                }
                continue
            }
            if let maxDepth, depth >= maxDepth {
                enumerator.skipDescendants()
            }
        }
        return found.sorted { $0.path < $1.path }
    }

    /// 路径是否应走批量模式：普通目录（非 .fcpbundle）且真实存在。
    static func isBatchDirectory(_ url: URL, fileManager: FileManager = .default) -> Bool {
        guard url.pathExtension.lowercased() != "fcpbundle" else { return false }

        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // MARK: - 批量只读扫描

    static func runScan(
        directory: URL,
        json: Bool,
        dryRun: Bool,
        lowValueOnly: Bool = false,
        eventPattern: String? = nil,
        maxDepth: Int? = nil
    ) async -> Int32 {
        let libraries = discoverLibraries(in: directory, maxDepth: maxDepth)

        var reports: [BatchLibraryScanReport] = []
        var failedPaths: [String] = []
        var totalAllocated: Int64 = 0
        var totalCleanable: Int64 = 0
        for library in libraries {
            do {
                let result = try await LibraryScanner().scan(
                    libraryURL: library,
                    control: ScanControl(),
                    onProgress: { _ in },
                    lowValueCacheEnabled: lowValueOnly
                )

                var plan =
                    dryRun
                    ? try CleanupPlan(scanResult: result, categories: cliPlanCategories(lowValueOnly: lowValueOnly))
                    : nil
                if let existing = plan {
                    plan = filterPlan(existing, eventPattern: eventPattern)
                }
                totalAllocated += result.totalAllocatedSize
                totalCleanable += result.confirmedCleanableSize
                reports.append(BatchLibraryScanReport(path: library.path, scan: result, plan: plan, error: nil))
                if !json {
                    print(HumanReport.render(result, plan: plan))
                    print("")
                }
            } catch {
                failedPaths.append(library.path)
                reports.append(BatchLibraryScanReport(path: library.path, scan: nil, plan: nil, error: error.localizedDescription))
                if !json {
                    fputs("扫描失败：\(library.path)（\(error.localizedDescription)）\n", stderr)
                }
            }
        }
        if json {
            let report = BatchScanReport(
                libraries: reports,
                totalAllocatedSize: totalAllocated,
                totalCleanableSize: totalCleanable,
                failedPaths: failedPaths
            )
            print((try? CLIJSON.encode(report)) ?? "{}")
        } else {
            print(
                "批量扫描：\(libraries.count) 个资源库，合计 \(HumanReport.format(totalAllocated))，可清理 \(HumanReport.format(totalCleanable))，失败 \(failedPaths.count) 个。"
            )
        }
        return !libraries.isEmpty && failedPaths.count == libraries.count ? 1 : 0
    }

    // MARK: - 批量清理（默认 Dry-Run）

    static func runClean(
        directory: URL,
        force: Bool,
        keepDays: Int,
        lowValueOnly: Bool = false,
        eventPattern: String? = nil,
        maxDepth: Int? = nil,
        useVault: Bool = true,
        json: Bool
    ) async -> Int32 {
        let libraries = discoverLibraries(in: directory, maxDepth: maxDepth)

        var reports: [BatchLibraryCleanReport] = []
        var failedPaths: [String] = []
        var preflightFailures = 0
        var anyFailure = false
        for library in libraries {
            let report = await cleanOne(
                library: library,
                force: force,
                keepDays: keepDays,
                lowValueOnly: lowValueOnly,
                eventPattern: eventPattern,
                useVault: useVault,
                json: json
            )
            reports.append(report)
            switch report.status {
            case "preflight-failed":
                preflightFailures += 1
                anyFailure = true
                failedPaths.append(library.path)
            case "failed":
                anyFailure = true
                failedPaths.append(library.path)
            default:
                break
            }
        }
        if json {
            print((try? CLIJSON.encode(BatchCleanReport(libraries: reports, failedPaths: failedPaths))) ?? "{}")
        } else {
            let cleaned = reports.filter { $0.status == "cleaned" }
            let moved = cleaned.reduce(0) { $0 + ($1.moved ?? 0) }
            let freed = cleaned.reduce(Int64(0)) { $0 + ($1.freedBytes ?? 0) }
            if force {
                print("批量清理：\(libraries.count) 个资源库，移入废纸篓 \(moved) 项，释放 \(freed) 字节，失败 \(failedPaths.count) 个。")
            } else {
                print("批量 Dry-Run：\(libraries.count) 个资源库，失败 \(failedPaths.count) 个。加 --force 执行真实清理。")
            }
        }
        if libraries.isEmpty { return 0 }
        if preflightFailures == libraries.count { return 3 }
        return anyFailure ? 4 : 0
    }

    private static func cleanOne(
        library: URL,
        force: Bool,
        keepDays: Int,
        lowValueOnly: Bool,
        eventPattern: String?,
        useVault: Bool,
        json: Bool
    ) async -> BatchLibraryCleanReport {
        let result: LibraryScanResult
        var plan: CleanupPlan
        do {
            result = try await LibraryScanner().scan(
                libraryURL: library,
                control: ScanControl(),
                onProgress: { _ in },
                lowValueCacheEnabled: lowValueOnly
            )
            plan = try CleanupPlan(scanResult: result, categories: cliPlanCategories(lowValueOnly: lowValueOnly))
            plan = filterPlan(plan, eventPattern: eventPattern)
        } catch {
            if !json { fputs("错误：\(library.path)（\(error.localizedDescription)）\n", stderr) }
            return BatchLibraryCleanReport(
                path: library.path, status: "failed", moved: nil, freedBytes: nil, errorCount: nil, plan: nil,
                error: error.localizedDescription)
        }
        if keepDays > 0 {
            let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86_400)
            plan = plan.filtering(
                keeping: Set(
                    plan.entries.compactMap { entry in
                        let latest = latestModificationTime(entry.item.url) ?? .distantPast
                        return latest < cutoff ? entry.item.url : nil
                    }))
        }
        guard !plan.entries.isEmpty else {
            if !json { print("\(library.lastPathComponent)：没有可清理的候选目录。") }
            return BatchLibraryCleanReport(
                path: library.path, status: "nothing-to-clean", moved: nil, freedBytes: nil, errorCount: nil, plan: nil, error: nil)
        }
        if !force {
            if !json {
                print(HumanReport.render(result, plan: plan))
                print("")
            }
            return BatchLibraryCleanReport(
                path: library.path, status: "dry-run", moved: nil, freedBytes: nil, errorCount: nil, plan: plan, error: nil)
        }

        let engine = CleanupEngine()
        do {
            _ = try await engine.preflight(plan: plan, verifyContents: true)
        } catch {
            if !json { fputs("预检失败：\(library.path)（\(error.localizedDescription)）\n", stderr) }
            return BatchLibraryCleanReport(
                path: library.path, status: "preflight-failed", moved: nil, freedBytes: nil, errorCount: nil, plan: nil,
                error: error.localizedDescription)
        }
        if useVault {
            _ = await VaultManager.createVaultSnapshot(for: plan, vaultRoot: VaultManager.vaultRoot(for: library))
        }
        do {
            let outcome = try await engine.execute(plan: plan)
            if !json {
                print(
                    "\(library.lastPathComponent)：移入废纸篓 \(outcome.movedToTrash.count) 项，释放 \(outcome.freedAllocatedSize) 字节，\(outcome.errors.count) 项失败。"
                )
                for error in outcome.errors {
                    fputs("失败：\(error.localizedDescription)\n", stderr)
                }
            }
            return BatchLibraryCleanReport(
                path: library.path,
                status: outcome.errors.isEmpty ? "cleaned" : "failed",
                moved: outcome.movedToTrash.count,
                freedBytes: outcome.freedAllocatedSize,
                errorCount: outcome.errors.count,
                plan: nil,
                error: outcome.errors.first?.localizedDescription
            )
        } catch {
            if !json { fputs("错误：\(library.path)（\(error.localizedDescription)）\n", stderr) }
            return BatchLibraryCleanReport(
                path: library.path, status: "failed", moved: nil, freedBytes: nil, errorCount: nil, plan: nil,
                error: error.localizedDescription)
        }
    }
}
