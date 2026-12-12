// [INPUT]: 扫描结果、清理计划与批量执行结局。
// [OUTPUT]: 人类可读报告、带 schemaVersion 的 JSON 报告模型与按 Event 过滤辅助函数。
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

/// 与 App 保持一致的计划类别集：lowValueOnly 启用时纳入波形/缩略图候选。
func cliPlanCategories(lowValueOnly: Bool) -> Set<CacheCategory> {
    var categories = Set(CacheCategory.cleanableCases)
    if lowValueOnly {
        categories.formUnion([.waveform, .thumbnails])
    }
    return categories
}

/// 按 Event 名称子串过滤计划（大小写不敏感，只缩减范围，绝不扩大白名单）。
func filterPlan(_ plan: CleanupPlan, eventPattern: String?) -> CleanupPlan {
    guard let pattern = eventPattern?.trimmingCharacters(in: .whitespacesAndNewlines), !pattern.isEmpty else {
        return plan
    }
    let keep = Set(
        plan.entries.compactMap { entry -> URL? in
            guard let location = FCPStructureRules.candidateLocation(for: entry.item.url, ruleID: entry.item.ruleID),
                let eventName = location.eventName,
                eventName.localizedStandardContains(pattern)
            else { return nil }
            return entry.item.url
        }
    )
    return plan.filtering(keeping: keep)
}

struct DryRunReport: Codable {
    let schemaVersion: Int
    let scan: LibraryScanResult
    let plan: CleanupPlan

    init(scan: LibraryScanResult, plan: CleanupPlan) {
        self.schemaVersion = 1
        self.scan = scan
        self.plan = plan
    }
}

struct CleanExecutionReport: Codable {
    let schemaVersion: Int
    let moved: Int
    let freedBytes: Int64
    let errors: Int
    let vaultID: String?

    init(moved: Int, freedBytes: Int64, errors: Int, vaultID: String?) {
        self.schemaVersion = 1
        self.moved = moved
        self.freedBytes = freedBytes
        self.errors = errors
        self.vaultID = vaultID
    }
}

// MARK: - 批量报告模型

struct BatchLibraryScanReport: Codable {
    let path: String
    let scan: LibraryScanResult?
    let plan: CleanupPlan?
    let error: String?
}

struct BatchScanReport: Codable {
    let schemaVersion: Int
    let libraries: [BatchLibraryScanReport]
    let totalAllocatedSize: Int64
    let totalCleanableSize: Int64
    let failedPaths: [String]

    init(libraries: [BatchLibraryScanReport], totalAllocatedSize: Int64, totalCleanableSize: Int64, failedPaths: [String]) {
        self.schemaVersion = 1
        self.libraries = libraries
        self.totalAllocatedSize = totalAllocatedSize
        self.totalCleanableSize = totalCleanableSize
        self.failedPaths = failedPaths
    }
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
    let schemaVersion: Int
    let libraries: [BatchLibraryCleanReport]
    let failedPaths: [String]

    init(libraries: [BatchLibraryCleanReport], failedPaths: [String]) {
        self.schemaVersion = 1
        self.libraries = libraries
        self.failedPaths = failedPaths
    }
}

enum CLIJSON {
    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }
}
