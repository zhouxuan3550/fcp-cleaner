// [INPUT]: CLI 原始参数字符串数组。
// [OUTPUT]: 纯解析结果（ScanArguments/CleanArguments）或用法错误。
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
    static let scanUsageNote = "只读扫描，不会删除或移动文件。指向目录时批量发现其中全部 .fcpbundle。"
    static let cleanUsage =
        "用法：fcp-library-scanner clean --path <资源库.fcpbundle 或目录> [--keep-days N] [--low-value-only] [--event <名称>] [--max-depth N] [--vault | --no-vault] [--force] [--json]"
    static let cleanUsageNote = "默认 Dry-Run：仅输出计划，绝不落盘。--force 执行真实清理（含完整预检与逐项指纹复核）。"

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
                guard index < arguments.count else {
                    throw CLIUsageError(message: "错误：--path 需要资源库路径")
                }
                result.path = arguments[index]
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
                guard index < arguments.count, !arguments[index].isEmpty else {
                    throw CLIUsageError(message: "错误：--event 需要 Event 名称匹配模式")
                }
                result.eventPattern = arguments[index]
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
                    result.path = arg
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

        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--path":
                index += 1
                result.path = index < arguments.count ? arguments[index] : nil
            case "--force":
                result.force = true
            case "--json":
                result.json = true
            case "--dry-run":
                result.force = false
            case "--low-value-only":
                result.lowValueOnly = true
            case "--vault":
                result.useVault = true
            case "--no-vault":
                result.useVault = false
            case "--event":
                index += 1
                guard index < arguments.count, !arguments[index].isEmpty else {
                    throw CLIUsageError(message: "错误：--event 需要 Event 名称匹配模式")
                }
                result.eventPattern = arguments[index]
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
        return result
    }
}
