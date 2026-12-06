// [INPUT]: 扫描结果、清理计划与批量执行结局。
// [OUTPUT]: 人类可读报告与 JSON 报告模型。
// [POS]: fcp-library-scanner 的输出层；单库与批量共用。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import FCPLibraryCleanerCore
import Foundation

enum HumanReport {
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
        if let external = result.externalOriginalMedia, external.externalSymlinkCount > 0 {
            lines.append("External original-media symlinks: \(external.externalSymlinkCount) (broken: \(external.brokenSymlinkCount))")
        }
        if let plan {
            lines.append("")
            lines.append("Dry Run: \(plan.entries.count) 项，\(format(plan.spaceToFree))")
            for entry in plan.entries {
                lines.append("  \(entry.item.category.displayName): \(entry.item.url.path)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// 递归取子树最新 mtime；nil = 目录不可读。
func latestModificationTime(_ root: URL, fileManager: FileManager = .default) -> Date? {
    var latest: Date?
    guard
        let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: []
        )
    else { return nil }
    for case let url as URL in enumerator {
        guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { continue }
        if latest == nil || modified > latest! { latest = modified }
    }
    return latest
}

struct DryRunReport: Codable {
    let scan: LibraryScanResult
    let plan: CleanupPlan
}

// MARK: - 批量报告模型

struct BatchLibraryScanReport: Codable {
    let path: String
    let scan: LibraryScanResult?
    let plan: CleanupPlan?
    let error: String?
}

struct BatchScanReport: Codable {
    let libraries: [BatchLibraryScanReport]
    let totalAllocatedSize: Int64
    let totalCleanableSize: Int64
    let failedPaths: [String]
}

struct BatchLibraryCleanReport: Codable {
    let path: String

    /// cleaned / dry-run / nothing-to-clean / preflight-failed / failed
    let status: String
    let moved: Int?
    let freedBytes: Int64?
    let errorCount: Int?
    let plan: CleanupPlan?
    let error: String?
}

struct BatchCleanReport: Codable {
    let libraries: [BatchLibraryCleanReport]
    let failedPaths: [String]
}

enum CLIJSON {
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
