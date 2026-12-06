// [INPUT]: 已验证资源库 URL 与 Event 目录列表（只读）。
// [OUTPUT]: Original Media 外链符号链接汇总（库外链接数 / 断链数）。
// [POS]: Core 只读分析——绝不进入清理计划，绝不修改/移动任何原片。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

/// 「归档就绪」只读提示数据：Original Media 中指向资源库外部的符号链接。
public struct ExternalOriginalMediaSummary: Codable, Sendable, Equatable {
    /// Original Media 目录下指向库外的符号链接总数
    public let externalSymlinkCount: Int

    /// 指向库外但当前目标不存在的断链数
    public let brokenSymlinkCount: Int

    public init(externalSymlinkCount: Int, brokenSymlinkCount: Int) {
        self.externalSymlinkCount = externalSymlinkCount
        self.brokenSymlinkCount = brokenSymlinkCount
    }
}

/// 外链原片审计：仅 lstat / destinationOfSymbolicLink 级别的只读探测，
/// 绝不穿透符号链接进入库外目录，绝不触碰链接目标内容。
public enum OriginalMediaLinkAudit {
    public static func audit(
        libraryURL: URL,
        eventURLs: [URL],
        fileManager: FileManager = .default
    ) -> ExternalOriginalMediaSummary {
        let libraryPath = libraryURL.standardizedFileURL.path
        let canonicalLibraryPath = libraryURL.resolvingSymlinksInPath().standardizedFileURL.path
        var externalCount = 0
        var brokenCount = 0
        var mediaRoots = eventURLs.map {
            $0.appendingPathComponent(FCPStructureRules.originalMediaName, isDirectory: true)
        }
        // 旧布局：Original Media 直挂库根。
        mediaRoots.append(libraryURL.appendingPathComponent(FCPStructureRules.originalMediaName, isDirectory: true))

        for root in mediaRoots {
            // Original Media 整体被外置（目录本身是符号链接）：只读链接目标，
            // 计为一条外链后绝不进入目标目录遍历。
            if let values = try? root.resourceValues(forKeys: [.isSymbolicLinkKey]),
                values.isSymbolicLink == true
            {
                if let broken = externalLink(
                    root, libraryPath: libraryPath, canonicalLibraryPath: canonicalLibraryPath, fileManager: fileManager)
                {
                    externalCount += 1
                    if broken { brokenCount += 1 }
                }
                continue
            }
            guard
                let enumerator = fileManager.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
                    values.isSymbolicLink == true
                else { continue }
                // 目录符号链接：禁止穿透，只审计链接本身。
                if values.isDirectory == true { enumerator.skipDescendants() }
                if let broken = externalLink(
                    url, libraryPath: libraryPath, canonicalLibraryPath: canonicalLibraryPath, fileManager: fileManager)
                {
                    externalCount += 1
                    if broken { brokenCount += 1 }
                }
            }
        }
        return ExternalOriginalMediaSummary(
            externalSymlinkCount: externalCount,
            brokenSymlinkCount: brokenCount
        )
    }

    /// 符号链接指向库外时返回是否断链；库内链接返回 nil。
    private static func externalLink(
        _ url: URL,
        libraryPath: String,
        canonicalLibraryPath: String,
        fileManager: FileManager
    ) -> Bool? {
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else { return nil }

        let baseDir = url.deletingLastPathComponent().resolvingSymlinksInPath()

        let resolved = URL(fileURLWithPath: destination, relativeTo: baseDir).standardizedFileURL
        let insideLibrary =
            resolved.path == libraryPath
            || resolved.path.hasPrefix(libraryPath + "/")
            || resolved.path == canonicalLibraryPath
            || resolved.path.hasPrefix(canonicalLibraryPath + "/")
        guard !insideLibrary else { return nil }
        return !fileManager.fileExists(atPath: resolved.path)
    }
}
