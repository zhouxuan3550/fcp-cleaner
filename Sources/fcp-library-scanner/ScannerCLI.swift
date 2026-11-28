import Foundation

import FCPLibraryCleanerCore



@main

struct FCPLibraryScannerCLI {

    static func main() async {

        let arguments = Array(CommandLine.arguments.dropFirst())

        // v5.0 4.1：子命令路由。无子命令时保持向后兼容（裸路径 = 只读扫描）。

        if arguments.first == "clean" {

            await runClean(Array(arguments.dropFirst()))

            return

        }

        if arguments.first == "scan", arguments.count > 1 {

            // v5.0 4.1：scan 子命令（--format json 契约别名）。

            var scanArgs = Array(arguments.dropFirst())

            if let i = scanArgs.firstIndex(of: "--format"), i + 1 < scanArgs.count {

                if scanArgs[i + 1] == "json" { scanArgs[i] = "--json"; scanArgs.remove(at: i + 1) }

                else { scanArgs.remove(at: i + 1); scanArgs.remove(at: i) }

            }

            await runScan(scanArgs)

            return

        }

        await runScan(arguments)

    }

    // MARK: - 只读扫描（向后兼容）

    static func runScan(_ arguments: [String]) async {

        guard let path = arguments.first, !["--help", "-h"].contains(path) else {

            print(String(localized: "用法：fcp-library-scanner <资源库.fcpbundle> [--json] [--plan]"))

            print(String(localized: "只读扫描，不会删除或移动文件。"))

            return

        }



        do {

            let result = try await LibraryScanner().scan(libraryURL: URL(fileURLWithPath: path))

            let dryRun = arguments.contains("--plan") || arguments.contains("--dry-run")

            let plan = dryRun

                ? try CleanupPlan(scanResult: result, categories: Set(CacheCategory.cleanableCases))

                : nil

            if arguments.contains("--json") {

                let encoder = JSONEncoder()

                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

                encoder.dateEncodingStrategy = .iso8601

                if let plan {

                    print(String(decoding: try encoder.encode(DryRunReport(scan: result, plan: plan)), as: UTF8.self))

                } else {

                    print(String(decoding: try encoder.encode(result), as: UTF8.self))

                }

            } else {

                print(HumanReport.render(result, plan: plan))

            }

        } catch {

            fputs(String(format: String(localized: "错误：%@\n"), String(error.localizedDescription)), stderr)

            Foundation.exit(1)

        }

    }

    // MARK: - v5.0 4.1 演播室清理子命令

    //

    // 默认 Dry-Run（绝不落盘）；--force 才执行真实清理，且照常走完整预检

    // （FCP 占用检测 + 逐项指纹复核）。--keep-days 跳过最近修改的候选。

    // 退出码：0 成功 / 2 用法错误 / 3 预检失败 / 4 部分失败。

    static func runClean(_ arguments: [String]) async {

        var path: String?

        var force = false

        var keepDays = 0

        var json = false

        var index = 0

        while index < arguments.count {

            switch arguments[index] {

            case "--path":

                index += 1

                path = index < arguments.count ? arguments[index] : nil

            case "--force": force = true

            case "--json": json = true

            case "--dry-run": force = false  // 显式 Dry-Run（默认已是）

            case "--keep-days":

                index += 1

                guard index < arguments.count else {

                    fputs("错误：--keep-days 需要一个数值参数\n", stderr)

                    Foundation.exit(2)

                }

                keepDays = Int(arguments[index]) ?? -1

                if keepDays < 0 {

                    fputs("错误：--keep-days 需要非负整数\n", stderr)

                    Foundation.exit(2)

                }

            case "--help", "-h":

                print("用法：fcp-library-scanner clean --path <资源库.fcpbundle> [--keep-days N] [--force] [--json]")

                print("默认 Dry-Run：仅输出计划，绝不落盘。--force 执行真实清理（含完整预检与逐项指纹复核）。")

                Foundation.exit(0)

            default:

                fputs("错误：未知参数 \(arguments[index])\n", stderr)

                Foundation.exit(2)

            }

            index += 1

        }

        guard let path else {

            fputs("错误：clean 需要 --path <资源库.fcpbundle>\n", stderr)

            Foundation.exit(2)

        }

        do {

            let libraryURL = URL(fileURLWithPath: path)

            let result = try await LibraryScanner().scan(libraryURL: libraryURL)

            var plan = try CleanupPlan(scanResult: result, categories: Set(CacheCategory.cleanableCases))

            // --keep-days：候选目录在 N 天内有修改则跳过（保护进行中工程）。

            if keepDays > 0 {

                let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86_400)

                plan = plan.filtering(keeping: Set(plan.entries.compactMap { entry in

                    // 递归取子树最新 mtime：FCP 渲染帧写入深层目录，不会刷新

                    // 候选顶层目录自身的 mtime（P0-3 缺陷 2）。

                    let latest = latestModificationTime(entry.item.url) ?? .distantPast

                    return latest < cutoff ? entry.item.url : nil

                }))

            }

            guard !plan.entries.isEmpty else {

                if json {

                    print("{\"entries\": [], \"status\": \"nothing-to-clean\"}")

                } else {

                    print("没有可清理的候选目录。")

                }

                Foundation.exit(0)

            }

            // 无 --force 一律 Dry-Run。

            if !force {

                if json {

                    let encoder = JSONEncoder()

                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

                    encoder.dateEncodingStrategy = .iso8601

                    print(String(decoding: try encoder.encode(DryRunReport(scan: result, plan: plan)), as: UTF8.self))

                } else {

                    print(HumanReport.render(result, plan: plan))

                    print("Dry-Run：以上为计划。加 --force 执行真实清理。")

                }

                Foundation.exit(0)

            }

            // --force：完整预检（结构校验 + 逐项指纹）后执行。

            let engine = CleanupEngine()  // 默认 init：真实 lsof 占用检测（T-SAFE-04）

            _ = try await engine.preflight(plan: plan, verifyContents: true)

            let outcome = try await engine.execute(plan: plan)

            let jsonSummary = "{\"moved\": \(outcome.movedToTrash.count), \"freedBytes\": \(outcome.freedAllocatedSize), \"errors\": \(outcome.errors.count)}"

            if json {

                print(jsonSummary)

            } else {

                print("移入废纸篓 \(outcome.movedToTrash.count) 项，释放 \(outcome.freedAllocatedSize) 字节，\(outcome.errors.count) 项失败。")

                for error in outcome.errors {

                    fputs("失败：\(error.localizedDescription)\n", stderr)

                }

            }

            Foundation.exit(outcome.errors.isEmpty ? 0 : 4)

        } catch let error as CleanupError {

            fputs("预检失败：\(error.localizedDescription)\n", stderr)

            Foundation.exit(3)

        } catch {

            fputs("错误：\(error.localizedDescription)\n", stderr)

            Foundation.exit(1)

        }

    }

}



private enum HumanReport {

    static func render(_ result: LibraryScanResult, plan: CleanupPlan?) -> String {

        var lines = [

            "Library: \(result.libraryURL.lastPathComponent)",

            "Allocated size: \(format(result.totalAllocatedSize))",

            "Confirmed cleanable: \(format(result.confirmedCleanableSize))",

            "",

            "Confirmed candidates (read-only):",

        ]

        if result.cacheItems.isEmpty {

            lines.append("  None")

        } else {

            for item in result.cacheItems {

                lines.append("  \(item.category.displayName): \(format(item.allocatedSize))")

                lines.append("    \(item.url.path)")

                lines.append("    Rule: \(item.ruleID), confidence: \(item.confidence.rawValue)")

            }

        }

        lines.append("Protected entries: \(result.protectedItems.count)")

        lines.append("Scan issues: \(result.issues.count)")

        if let plan {

            lines.append("")

            lines.append(String(format: String(localized: "Dry Run: %@ 项，%@"), String(plan.entries.count), String(format(plan.spaceToFree))))

            for entry in plan.entries {

                lines.append("  \(entry.item.category.displayName): \(entry.item.url.path)")

            }

        }

        return lines.joined(separator: "\n")

    }



    private static func format(_ bytes: Int64) -> String {

        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)

    }

}



/// 递归取子树最新 mtime；nil = 目录不可读。

private func latestModificationTime(_ root: URL, fileManager: FileManager = .default) -> Date? {

    var latest: Date?

    guard let enumerator = fileManager.enumerator(

        at: root,

        includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],

        options: []

    ) else { return nil }

    for case let url as URL in enumerator {

        guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }

        if latest == nil || modified > latest! { latest = modified }

    }

    return latest

}

private struct DryRunReport: Codable {

    let scan: LibraryScanResult

    let plan: CleanupPlan

}
