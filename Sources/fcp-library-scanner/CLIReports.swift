// [INPUT]: 扫描结果、清理计划与批量执行结局。
// [OUTPUT]: 按类别、Event 和保留天数裁剪的计划，人读报告及含可选 vaultID 的 JSON 模型。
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

/// 只有完整遍历且可以确认所有修改时间都早于截止时间时，才允许清理。
/// 顶层目录的时间不能代表深层渲染帧，空目录也没有子项时间可供确认。
private func isOlderThanCutoff(_ root: URL, cutoff: Date, fileManager: FileManager = .default) -> Bool {
    guard let values = try? root.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
        values.isDirectory == true, values.isSymbolicLink == false,
        let modified = values.contentModificationDate, modified < cutoff
    else { return false }

    var failed = false
    guard
        let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            errorHandler: { _, _ in
                failed = true
                return false
            }
        )
    else { return false }

    var hasChildren = false
    for case let url as URL in enumerator {
        guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
            modified < cutoff
        else { return false }
        hasChildren = true
    }
    return hasChildren && !failed
}

/// 单库与批量共用。扫描报告保留全量信息，所有筛选仅缩小 Core 确认过的计划。
func cliCleanupPlan(
    for result: LibraryScanResult,
    lowValueOnly: Bool,
    eventPattern: String?,
    keepDays: Int = 0
) throws -> CleanupPlan {
    let categories: Set<CacheCategory> = lowValueOnly ? [.waveform, .thumbnails] : Set(CacheCategory.cleanableCases)
    let plan = try CleanupPlan(scanResult: result, categories: categories)
    guard eventPattern != nil || keepDays > 0 else { return plan }

    let pattern = eventPattern?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cutoff = keepDays > 0 ? Date().addingTimeInterval(-Double(keepDays) * 86_400) : nil
    let keep = Set(
        plan.entries.compactMap { entry -> URL? in
            let item = entry.item
            if let pattern {
                guard !pattern.isEmpty,
                    let eventName = FCPStructureRules.candidateLocation(for: item.url, ruleID: item.ruleID)?.eventName,
                    eventName.localizedStandardContains(pattern)
                else { return nil }
            }
            if let cutoff, !isOlderThanCutoff(item.url, cutoff: cutoff) { return nil }
            return item.url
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

    let vaultEstimatedBytes: Int64?

    init(moved: Int, freedBytes: Int64, errors: Int, vaultID: String?, vaultEstimatedBytes: Int64?) {
        self.schemaVersion = 1
        self.moved = moved
        self.freedBytes = freedBytes
        self.errors = errors
        self.vaultID = vaultID
        self.vaultEstimatedBytes = vaultEstimatedBytes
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
    var vaultID: String? = nil
    var vaultEstimatedBytes: Int64? = nil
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
