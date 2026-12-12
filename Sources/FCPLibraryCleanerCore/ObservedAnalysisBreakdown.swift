// [INPUT]: 已识别的受保护分析目录列表（Analysis Files / Audio Analysis Files）。
// [OUTPUT]: FCP 10.x / 11.x 分析子项的只读细粒度分类明细（Optical Flow / Stabilization / Magnetic Mask 等）。
// [POS]: Core 只读观测——解释受保护分析缓存体积构成，绝不进入清理计划。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

public struct ObservedAnalysisFeature: Sendable, Equatable, Identifiable {
    public let name: String
    public let allocatedSize: Int64

    public var id: String { name }

    public init(name: String, allocatedSize: Int64) {
        self.name = name
        self.allocatedSize = allocatedSize
    }
}

/// FCP 10.x / 11.x 分析缓存（Analysis Files / Audio Analysis Files）的只读细粒度观测器。
/// 仅在展示受保护内容时统计已知子目录（如 Optical Flow、Stabilization、Magnetic Mask、
/// People、Transcribe、Beat Detection 等），绝不修改文件，绝不进入清理白名单。
public enum ObservedAnalysisBreakdown {
    private static let knownFeatureAliases: [(keyword: String, label: String)] = [
        ("magnetic mask", "Magnetic Mask"),
        ("optical flow", "Optical Flow"),
        ("stabilization", "Stabilization"),
        ("transcribe", "Transcribe"),
        ("captions", "Captions"),
        ("people", "People"),
        ("beat", "Beat Detection"),
        ("color", "Color Balance"),
        ("audio", "Audio Analysis"),
    ]

    public static func inspect(
        observedItems: [ObservedCacheItem],
        fileManager: FileManager = .default
    ) -> [ObservedAnalysisFeature] {
        var totalsByFeature: [String: Int64] = [:]

        for item in observedItems {
            guard
                let children = try? fileManager.contentsOfDirectory(
                    at: item.url,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }

            for child in children {
                guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                    values.isDirectory == true, values.isSymbolicLink != true
                else { continue }

                let label = classify(folderName: child.lastPathComponent)
                let size = directoryAllocatedSize(child, fileManager: fileManager)
                guard size > 0 else { continue }
                totalsByFeature[label, default: 0] += size
            }
        }

        return
            totalsByFeature
            .map { ObservedAnalysisFeature(name: $0.key, allocatedSize: $0.value) }
            .sorted { lhs, rhs in
                if lhs.allocatedSize != rhs.allocatedSize {
                    return lhs.allocatedSize > rhs.allocatedSize
                }
                return lhs.name < rhs.name
            }
    }

    static func classify(folderName: String) -> String {
        let lower = folderName.lowercased()
        for (keyword, label) in knownFeatureAliases where lower.contains(keyword) {
            return label
        }
        return folderName
    }

    private static func directoryAllocatedSize(_ directory: URL, fileManager: FileManager) -> Int64 {
        var total: Int64 = 0
        do {
            try BulkDirectoryWalker.walk(directory, stayOnRootDevice: true) { entry in
                if entry.type == UInt32(VREG.rawValue) {
                    total += entry.allocatedSize
                }
            }
            return total
        } catch {
            guard
                let enumerator = fileManager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey],
                    options: []
                )
            else { return 0 }
            var fallback: Int64 = 0
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]),
                    values.isRegularFile == true
                else { continue }
                fallback += Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
            }
            return fallback
        }
    }
}
