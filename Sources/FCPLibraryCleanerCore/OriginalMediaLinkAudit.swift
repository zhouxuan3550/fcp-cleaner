// [INPUT]: 已验证资源库 URL 与 Event 目录列表（只读）。
// [OUTPUT]: Original Media 外链符号链接汇总、按目录/卷分组、断链明细与 Markdown/CSV 归档报告。
// [POS]: Core 只读分析——绝不进入清理计划，绝不修改/移动任何原片。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

/// 外链原片按目标根目录（卷 / 顶层文件夹）分组统计。
public struct ExternalMediaLocationGroup: Codable, Sendable, Equatable, Identifiable {
    public let rootPath: String
    public let displayName: String
    public let count: Int
    public let brokenCount: Int

    public var id: String { rootPath }

    public init(rootPath: String, displayName: String, count: Int, brokenCount: Int) {
        self.rootPath = rootPath
        self.displayName = displayName
        self.count = count
        self.brokenCount = brokenCount
    }
}

/// 单条断链（离线原片）只读记录。
public struct ExternalMediaBrokenLink: Codable, Sendable, Equatable, Identifiable {
    public let eventName: String
    public let fileName: String
    public let targetPath: String

    public var id: String { "\(eventName)/\(fileName)->\(targetPath)" }

    public init(eventName: String, fileName: String, targetPath: String) {
        self.eventName = eventName
        self.fileName = fileName
        self.targetPath = targetPath
    }
}

/// 归档审计与代理保护共用的只读数据：Original Media 中指向资源库外部的符号链接及分组/断链详情。
public struct ExternalOriginalMediaSummary: Codable, Sendable, Equatable {
    /// Original Media 目录下指向库外的符号链接总数
    public let externalSymlinkCount: Int

    /// 指向库外但当前目标不存在的断链数
    public let brokenSymlinkCount: Int

    /// 按目标卷/顶层目录分组的外链分布（按数量降序）
    public let locationGroups: [ExternalMediaLocationGroup]

    /// 断链明细（最多保留 200 条，避免超大库膨胀扫描缓存）
    public let brokenLinks: [ExternalMediaBrokenLink]
    public var incomplete: Bool = false

    public func protects(_ item: CacheItem) -> Bool {
        guard item.category == .proxyMedia || item.category == .optimizedMedia else { return false }
        if incomplete || brokenSymlinkCount > brokenLinks.count { return true }
        guard brokenSymlinkCount > 0 else { return false }
        guard let event = item.eventName else { return true }
        return brokenLinks.contains { $0.eventName == event || $0.eventName == "(Library)" }
    }

    public init(
        externalSymlinkCount: Int,
        brokenSymlinkCount: Int,
        locationGroups: [ExternalMediaLocationGroup] = [],
        brokenLinks: [ExternalMediaBrokenLink] = []
    ) {
        self.externalSymlinkCount = externalSymlinkCount
        self.brokenSymlinkCount = brokenSymlinkCount
        self.locationGroups = locationGroups
        self.brokenLinks = brokenLinks
    }

    private enum CodingKeys: String, CodingKey {
        case externalSymlinkCount
        case brokenSymlinkCount
        case locationGroups
        case brokenLinks, incomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        incomplete = try container.decodeIfPresent(Bool.self, forKey: .incomplete) ?? false
        self.externalSymlinkCount = try container.decode(Int.self, forKey: .externalSymlinkCount)
        self.brokenSymlinkCount = try container.decode(Int.self, forKey: .brokenSymlinkCount)
        self.locationGroups = try container.decodeIfPresent([ExternalMediaLocationGroup].self, forKey: .locationGroups) ?? []
        self.brokenLinks = try container.decodeIfPresent([ExternalMediaBrokenLink].self, forKey: .brokenLinks) ?? []
    }

    /// 导出可供交接/归档核对的 Markdown 体检报告。
    public func markdownReport(libraryName: String) -> String {
        var lines: [String] = [
            "# 归档原片外链体检报告 — \(libraryName)",
            "",
            "- 库外链接原片总数：\(externalSymlinkCount)",
            "- 断链（离线）原片数：\(brokenSymlinkCount)",
            "",
        ]
        if !locationGroups.isEmpty {
            lines.append("## 外链目标位置分布")
            lines.append("")
            lines.append("| 位置 | 外链数 | 断链数 | 路径 |")
            lines.append("| --- | ---: | ---: | --- |")
            for group in locationGroups {
                lines.append("| \(group.displayName) | \(group.count) | \(group.brokenCount) | `\(group.rootPath)` |")
            }
            lines.append("")
        }
        if !brokenLinks.isEmpty {
            lines.append("## 断链（离线）原片明细")
            lines.append("")
            lines.append("| Event | 原片名 | 失效目标路径 |")
            lines.append("| --- | --- | --- |")
            for link in brokenLinks {
                lines.append("| \(link.eventName) | \(link.fileName) | `\(link.targetPath)` |")
            }
            if brokenSymlinkCount > brokenLinks.count {
                lines.append("")
                lines.append("_仅展示前 \(brokenLinks.count) 条断链，共 \(brokenSymlinkCount) 条。_")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// 导出 CSV 格式清单（兼容表格工具与剪辑制片交接表）。
    public func csvReport() -> String {
        var rows = ["type,event_or_location,file_name,count,broken_count,target_path"]
        for group in locationGroups {
            rows.append(
                [
                    "location_group",
                    csvEscape(group.displayName),
                    "",
                    String(group.count),
                    String(group.brokenCount),
                    csvEscape(group.rootPath),
                ].joined(separator: ","))
        }
        for link in brokenLinks {
            rows.append(
                [
                    "broken_link",
                    csvEscape(link.eventName),
                    csvEscape(link.fileName),
                    "1",
                    "1",
                    csvEscape(link.targetPath),
                ].joined(separator: ","))
        }
        return rows.joined(separator: "\n") + "\n"
    }

    private func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }
}

/// 外链原片审计：仅 lstat / destinationOfSymbolicLink 级别的只读探测，
/// 绝不穿透符号链接进入库外目录，绝不触碰链接目标内容。
public enum OriginalMediaLinkAudit {
    public static let maxRecordedBrokenLinks = 200

    public static func audit(
        libraryURL: URL,
        eventURLs: [URL],
        fileManager: FileManager = .default
    ) -> ExternalOriginalMediaSummary {
        let libraryPath = libraryURL.standardizedFileURL.path
        let canonicalLibraryPath = libraryURL.resolvingSymlinksInPath().standardizedFileURL.path
        var externalCount = 0
        var brokenCount = 0
        var groupCounts: [String: (displayName: String, count: Int, broken: Int)] = [:]
        var brokenLinks: [ExternalMediaBrokenLink] = []

        var mediaRoots: [(eventName: String, url: URL)] = eventURLs.map {
            ($0.lastPathComponent, $0.appendingPathComponent(FCPStructureRules.originalMediaName, isDirectory: true))
        }
        // 旧布局：Original Media 直挂库根。
        mediaRoots.append(("(Library)", libraryURL.appendingPathComponent(FCPStructureRules.originalMediaName, isDirectory: true)))

        func recordExternal(eventName: String, fileName: String, resolvedPath: String, broken: Bool) {
            externalCount += 1
            if broken {
                brokenCount += 1
                if brokenLinks.count < maxRecordedBrokenLinks {
                    brokenLinks.append(
                        ExternalMediaBrokenLink(eventName: eventName, fileName: fileName, targetPath: resolvedPath)
                    )
                }
            }
            let (rootPath, displayName) = locationBucket(for: resolvedPath)
            var current = groupCounts[rootPath] ?? (displayName, 0, 0)
            current.count += 1
            if broken { current.broken += 1 }
            groupCounts[rootPath] = current
        }

        var incomplete = false
        for (eventName, root) in mediaRoots {
            var metadata = stat()
            if lstat(root.path, &metadata) != 0 {
                if errno != ENOENT { incomplete = true }
                continue
            }
            // Original Media 整体被外置（目录本身是符号链接）：只读链接目标，
            // 计为一条外链后绝不进入目标目录遍历。
            if metadata.st_mode & S_IFMT == S_IFLNK
            {
                if let hit = externalLink(
                    root, libraryPath: libraryPath, canonicalLibraryPath: canonicalLibraryPath, fileManager: fileManager)
                {
                    recordExternal(
                        eventName: eventName, fileName: root.lastPathComponent, resolvedPath: hit.resolvedPath, broken: hit.broken)
                }
                continue
            }
            guard
                let enumerator = fileManager.enumerator(
                    at: root,
                    includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles],
                    errorHandler: { _, _ in incomplete = true; return true }
                )
            else { incomplete = true; continue }
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                else { incomplete = true; continue }
                guard values.isSymbolicLink == true else { continue }
                // 目录符号链接：禁止穿透，只审计链接本身。
                if values.isDirectory == true { enumerator.skipDescendants() }
                if let hit = externalLink(
                    url, libraryPath: libraryPath, canonicalLibraryPath: canonicalLibraryPath, fileManager: fileManager)
                {
                    recordExternal(
                        eventName: eventName, fileName: url.lastPathComponent, resolvedPath: hit.resolvedPath, broken: hit.broken)
                }
            }
        }

        let groups = groupCounts.map { rootPath, stats in
            ExternalMediaLocationGroup(
                rootPath: rootPath,
                displayName: stats.displayName,
                count: stats.count,
                brokenCount: stats.broken
            )
        }.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.rootPath < rhs.rootPath
        }

        var summary = ExternalOriginalMediaSummary(
            externalSymlinkCount: externalCount,
            brokenSymlinkCount: brokenCount,
            locationGroups: groups,
            brokenLinks: brokenLinks
        )
        summary.incomplete = incomplete
        return summary
    }

    /// 符号链接指向库外时返回解析目标路径与断链状态；库内链接返回 nil。
    private static func externalLink(
        _ url: URL,
        libraryPath: String,
        canonicalLibraryPath: String,
        fileManager: FileManager
    ) -> (resolvedPath: String, broken: Bool)? {
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else { return (url.path, true) }
        let baseDir = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolved = URL(fileURLWithPath: destination, relativeTo: baseDir).standardizedFileURL
        let insideLibrary =
            resolved.path == libraryPath
            || resolved.path.hasPrefix(libraryPath + "/")
            || resolved.path == canonicalLibraryPath
            || resolved.path.hasPrefix(canonicalLibraryPath + "/")
        let unavailable = !fileManager.isReadableFile(atPath: resolved.path)
        guard !insideLibrary || unavailable else { return nil }
        return (resolved.path, unavailable)
    }

    /// 把外链目标路径归纳到可读的“卷 / 顶层目录”桶。
    static func locationBucket(for targetPath: String) -> (rootPath: String, displayName: String) {
        let url = URL(fileURLWithPath: targetPath).standardizedFileURL
        let parent = url.deletingLastPathComponent()
        let components = parent.pathComponents.filter { $0 != "/" }

        // 外置卷：/Volumes/<Volume>/<TopFolder>/...
        if components.count >= 2, components[0] == "Volumes" {
            let volume = components[1]
            if components.count >= 3 {
                let topFolder = components[2]
                return ("/Volumes/\(volume)/\(topFolder)", "\(volume) / \(topFolder)")
            }
            return ("/Volumes/\(volume)", volume)
        }
        // 用户主目录：/Users/<user>/<TopFolder>/...
        if components.count >= 3, components[0] == "Users" {
            let user = components[1]
            let topFolder = components[2]
            return ("/Users/\(user)/\(topFolder)", topFolder)
        }
        return (parent.path, parent.lastPathComponent.isEmpty ? parent.path : parent.lastPathComponent)
    }
}
