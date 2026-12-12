// [INPUT]: 命令行参数（scan/clean 子命令或裸路径）。
// [OUTPUT]: 单库/批量只读扫描与清理报告；退出码 0/1/2/3/4。
// [POS]: fcp-library-scanner 入口；解析在 CLIParsing，批量在 BatchOperations。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

@main
struct FCPLibraryScannerCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // 子命令路由。无子命令时保持向后兼容（裸路径 = 只读扫描）。
        if arguments.first == "clean" {
            await runClean(Array(arguments.dropFirst()))
            return
        }
        if arguments.first == "scan" {
            await runScan(Array(arguments.dropFirst()))
            return
        }
        await runScan(arguments)
    }

    // MARK: - 只读扫描（支持 scan 子命令与裸路径向后兼容）

    static func runScan(_ arguments: [String]) async {
        let parsed: ScanArguments
        do {
            parsed = try CLIParsing.parseScan(arguments)
        } catch let error as CLIUsageError {
            fputs(error.message + "\n", stderr)
            Foundation.exit(2)
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            Foundation.exit(2)
        }
        if parsed.showHelp || parsed.path == nil {
            print(CLIParsing.scanUsage)
            print(CLIParsing.scanUsageNote)
            return
        }
        guard let path = parsed.path else { return }

        let url = URL(fileURLWithPath: path)
        if BatchOperations.isBatchDirectory(url) {
            let code = await BatchOperations.runScan(
                directory: url,
                json: parsed.json,
                dryRun: parsed.dryRun,
                lowValueOnly: parsed.lowValueOnly,
                eventPattern: parsed.eventPattern,
                maxDepth: parsed.maxDepth
            )
            Foundation.exit(code)
        }
        do {
            let result = try await LibraryScanner().scan(
                libraryURL: url,
                control: ScanControl(),
                onProgress: { _ in },
                lowValueCacheEnabled: parsed.lowValueOnly
            )

            var plan =
                parsed.dryRun
                ? try CleanupPlan(scanResult: result, categories: cliPlanCategories(lowValueOnly: parsed.lowValueOnly))
                : nil
            if let existing = plan {
                plan = filterPlan(existing, eventPattern: parsed.eventPattern)
            }
            if parsed.json {
                if let plan {
                    print(try CLIJSON.encode(DryRunReport(scan: result, plan: plan)))
                } else {
                    print(try CLIJSON.encode(result))
                }
            } else {
                print(HumanReport.render(result, plan: plan))
            }
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            Foundation.exit(1)
        }
    }

    // MARK: - 清理子命令
    //
    // 默认 Dry-Run（绝不落盘）；--force 才执行真实清理，且照常走完整预检
    // （FCP 占用检测 + 逐项指纹复核）。--keep-days 跳过最近修改的候选。
    // 退出码：0 成功 / 2 用法错误 / 3 预检失败 / 4 部分失败。

    static func runClean(_ arguments: [String]) async {
        let parsed: CleanArguments
        do {
            parsed = try CLIParsing.parseClean(arguments)
        } catch let error as CLIUsageError {
            fputs(error.message + "\n", stderr)
            Foundation.exit(2)
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            Foundation.exit(2)
        }
        if parsed.showHelp {
            print(CLIParsing.cleanUsage)
            print(CLIParsing.cleanUsageNote)
            Foundation.exit(0)
        }
        guard let path = parsed.path else {
            fputs("错误：clean 需要 --path <资源库.fcpbundle>\n", stderr)
            Foundation.exit(2)
        }

        let libraryURL = URL(fileURLWithPath: path)
        if BatchOperations.isBatchDirectory(libraryURL) {
            let code = await BatchOperations.runClean(
                directory: libraryURL,
                force: parsed.force,
                keepDays: parsed.keepDays,
                lowValueOnly: parsed.lowValueOnly,
                eventPattern: parsed.eventPattern,
                maxDepth: parsed.maxDepth,
                useVault: parsed.useVault,
                json: parsed.json
            )
            Foundation.exit(code)
        }
        do {
            let result = try await LibraryScanner().scan(
                libraryURL: libraryURL,
                control: ScanControl(),
                onProgress: { _ in },
                lowValueCacheEnabled: parsed.lowValueOnly
            )

            var plan = try CleanupPlan(scanResult: result, categories: cliPlanCategories(lowValueOnly: parsed.lowValueOnly))
            plan = filterPlan(plan, eventPattern: parsed.eventPattern)
            // --keep-days：候选目录在 N 天内有修改则跳过（保护进行中工程）。
            if parsed.keepDays > 0 {
                let cutoff = Date().addingTimeInterval(-Double(parsed.keepDays) * 86_400)
                plan = plan.filtering(
                    keeping: Set(
                        plan.entries.compactMap { entry in
                            // 递归取子树最新 mtime：FCP 渲染帧写入深层目录，不会刷新
                            // 候选顶层目录自身的 mtime（P0-3 缺陷 2）。
                            let latest = latestModificationTime(entry.item.url) ?? .distantPast
                            return latest < cutoff ? entry.item.url : nil
                        }))
            }
            guard !plan.entries.isEmpty else {
                if parsed.json {
                    print("{\"entries\": [], \"schemaVersion\": 1, \"status\": \"nothing-to-clean\"}")
                } else {
                    print("没有可清理的候选目录。")
                }
                Foundation.exit(0)
            }
            // 无 --force 一律 Dry-Run。
            if !parsed.force {
                if parsed.json {
                    print(try CLIJSON.encode(DryRunReport(scan: result, plan: plan)))
                } else {
                    print(HumanReport.render(result, plan: plan))
                    print("Dry-Run：以上为计划。加 --force 执行真实清理。")
                }
                Foundation.exit(0)
            }
            // --force：完整预检（结构校验 + 逐项指纹）后执行。
            let engine = CleanupEngine()  // 默认 init：真实 lsof 占用检测（T-SAFE-04）
            _ = try await engine.preflight(plan: plan, verifyContents: true)

            let vaultRecord: VaultRecord? =
                parsed.useVault
                ? await VaultManager.createVaultSnapshot(for: plan, vaultRoot: VaultManager.vaultRoot(for: libraryURL))
                : nil

            let outcome = try await engine.execute(plan: plan)
            if parsed.json {
                let report = CleanExecutionReport(
                    moved: outcome.movedToTrash.count,
                    freedBytes: outcome.freedAllocatedSize,
                    errors: outcome.errors.count,
                    vaultID: vaultRecord?.id.uuidString
                )
                print(try CLIJSON.encode(report))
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
