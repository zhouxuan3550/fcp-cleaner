// [INPUT]: CLI 原始参数字符串数组。
// [OUTPUT]: 验证路径、Event 和互斥执行选项后的扫描或清理参数，用法说明与用法错误。
// [POS]: fcp-library-scanner 的可测解析层；不做任何文件系统访问。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

struct CLIUsageError: Error, Equatable {
    let message: String
}

struct ScanArguments: Equatable {
    var path: String?
    var json = false
    var dryRun = false
    var lowValueOnly = false
    var eventPattern: String?
    var maxDepth: Int?
    var showHelp = false
}

struct CleanArguments: Equatable {
    var path: String?
    var force = false
    var keepDays = 0
    var lowValueOnly = false
    var eventPattern: String?
    var maxDepth: Int?
    var useVault = true
    var json = false
    var showHelp = false
}

enum CLIParsing {
    static let scanUsage =
        "用法：fcp-library-scanner [scan] [--path] <资源库.fcpbundle 或目录> [--json | --format json] [--plan | --dry-run] [--low-value-only] [--event <名称>] [--max-depth N]"
    private static let planUsageNote = "--low-value-only 仅计划清理波形和缩略图。--event 按名称子串筛选计划，忽略大小写。"
    static let scanUsageNote = "只读扫描，不会删除或移动文件。指向目录时批量发现其中全部 .fcpbundle。\n" + planUsageNote
    static let cleanUsage =
        "用法：fcp-library-scanner clean --path <资源库.fcpbundle 或目录> [--keep-days N] [--low-value-only] [--event <名称>] [--max-depth N] [--vault | --no-vault] [--dry-run | --force] [--json]"
    static let cleanUsageNote = """
        默认 Dry-Run，仅输出计划。--force 经完整预检与逐项指纹复核后移入废纸篓。
        \(planUsageNote)
        --keep-days N 保护最近 N 天有修改或无法确认修改时间的目录，0 表示关闭。
        默认尝试创建同卷隔离舱快照，可能只覆盖部分条目，创建失败仍会继续清理。--no-vault 可关闭。
        CLI 不会自动清退隔离舱快照，也不写入 App 清理历史。快照可能持续占用空间，可由 App 在对应卷上清退。
        创建成功时，JSON 按库返回 vaultID 和克隆估算大小 vaultEstimatedBytes。freedBytes 表示移入废纸篓的大小。--keep-days 不控制快照留存。
        """

    /// 拒绝空值和被误当作值的选项，保留文件名本身的首尾空格。
    private static func requiredValue(_ arguments: [String], at index: Int, for option: String) throws -> String {
        guard index < arguments.count,
            !arguments[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !arguments[index].hasPrefix("--"), arguments[index] != "-h"
        else {
            throw CLIUsageError(message: "错误：\(option) 需要非空的\(option == "--event" ? "Event 名称" : "路径")")
        }
        return arguments[index]
    }

    static func parseScan(_ arguments: [String]) throws -> ScanArguments {
        var result = ScanArguments()

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                result.showHelp = true
            case "--path":
                index += 1
                result.path = try requiredValue(arguments, at: index, for: "--path")
            case "--json":
                result.json = true
            case "--format":
                index += 1
                guard index < arguments.count else {
                    throw CLIUsageError(message: "错误：--format 需要 json 或 text")
                }
                switch arguments[index] {
                case "json": result.json = true
                case "text": result.json = false
                default:
                    throw CLIUsageError(message: "错误：不支持的格式 \(arguments[index])（仅支持 json 或 text）")
                }
            case "--plan", "--dry-run":
                result.dryRun = true
            case "--low-value-only":
                result.lowValueOnly = true
            case "--event":
                index += 1
                result.eventPattern = try requiredValue(arguments, at: index, for: "--event")
            case "--max-depth":
                index += 1
                guard index < arguments.count, let depth = Int(arguments[index]), depth >= 1 else {
                    throw CLIUsageError(message: "错误：--max-depth 需要 >= 1 的整数")
                }
                result.maxDepth = depth
            default:
                if arg.hasPrefix("-") {
                    throw CLIUsageError(message: "错误：未知参数 \(arg)")
                }
                if result.path == nil {
                    result.path = try requiredValue(arguments, at: index, for: "--path")
                } else {
                    throw CLIUsageError(message: "错误：多余的参数 \(arg)")
                }
            }
            index += 1
        }
        return result
    }

    static func parseClean(_ arguments: [String]) throws -> CleanArguments {
        var result = CleanArguments()
        var explicitDryRun = false

        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--path":
                index += 1
                result.path = try requiredValue(arguments, at: index, for: "--path")
            case "--force":
                result.force = true
            case "--json":
                result.json = true
            case "--dry-run":
                explicitDryRun = true
            case "--low-value-only":
                result.lowValueOnly = true
            case "--vault":
                result.useVault = true
            case "--no-vault":
                result.useVault = false
            case "--event":
                index += 1
                result.eventPattern = try requiredValue(arguments, at: index, for: "--event")
            case "--max-depth":
                index += 1
                guard index < arguments.count, let depth = Int(arguments[index]), depth >= 1 else {
                    throw CLIUsageError(message: "错误：--max-depth 需要 >= 1 的整数")
                }
                result.maxDepth = depth
            case "--keep-days":
                index += 1
                guard index < arguments.count else {
                    throw CLIUsageError(message: "错误：--keep-days 需要一个数值参数")
                }
                guard let days = Int(arguments[index]), days >= 0 else {
                    throw CLIUsageError(message: "错误：--keep-days 需要非负整数")
                }
                result.keepDays = days
            case "--help", "-h":
                result.showHelp = true
            default:
                throw CLIUsageError(message: "错误：未知参数 \(arguments[index])")
            }
            index += 1
        }
        guard !(explicitDryRun && result.force) else {
            throw CLIUsageError(message: "错误：--dry-run 与 --force 不能同时使用")
        }
        return result
    }
}
