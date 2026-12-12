// [INPUT]: 已验证资源库目录（只读读取 Settings.plist，绝不打开 CurrentVersion.flexolibrary）。
// [OUTPUT]: Settings.plist 中声明的非 symlink 外置缓存/媒体存储目录 URL 列表。
// [POS]: Core 只读探测——用于只读展示与消除孤立缓存误报，绝不自动扩大清理白名单。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

/// 非 symlink 外置缓存只读探测器。
///
/// 部分 FCP 配置会将外置 Cache 位置以 bookmark Data 或路径字符串写入 `.fcpbundle/Settings.plist`，
/// 而不一定存在根目录 `.fcpcache` 符号链接。本探测只读解析 `Settings.plist`，绝不打开或修改
/// `CurrentVersion.flexolibrary`，结果仅用于只读提示与孤立缓存去误报，永不直接进入清理白名单。
public enum ExternalCacheBookmarkProbe {
    public static let settingsFileName = "Settings.plist"

    /// 探测资源库 `Settings.plist` 中声明的库外真实缓存目录。
    public static func probeCacheRoots(
        in libraryURL: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        let settingsURL = libraryURL.appendingPathComponent(settingsFileName)
        guard let data = try? Data(contentsOf: settingsURL),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        else { return [] }

        let libraryCanonical = libraryURL.standardizedFileURL.resolvingSymlinksInPath().path
        var discovered: [URL] = []
        var seen = Set<String>()

        func accept(_ rawURL: URL) {
            let resolved = rawURL.standardizedFileURL.resolvingSymlinksInPath()
            let path = resolved.path
            guard path != libraryCanonical,
                !path.hasPrefix(libraryCanonical + "/"),
                !FCPStructureRules.isDangerousCacheRoot(resolved, libraryURL: libraryURL)
            else { return }
            guard let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey]),
                values.isDirectory == true
            else { return }
            if seen.insert(path).inserted {
                discovered.append(resolved)
            }
        }

        func walk(_ node: Any, keyHint: String?) {
            if let dict = node as? [String: Any] {
                for (key, value) in dict {
                    walk(value, keyHint: key)
                }
                return
            }
            if let array = node as? [Any] {
                for element in array {
                    walk(element, keyHint: keyHint)
                }
                return
            }
            guard let hint = keyHint?.lowercased(), hint.contains("cache") else { return }

            if let bookmarkData = node as? Data {
                var stale = false
                if let url = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) {
                    accept(url)
                }
            } else if let pathString = node as? String, !pathString.isEmpty {
                let candidate: URL
                if pathString.hasPrefix("file://"), let parsed = URL(string: pathString) {
                    candidate = parsed
                } else if pathString.hasPrefix("/") {
                    candidate = URL(fileURLWithPath: pathString)
                } else {
                    candidate = URL(fileURLWithPath: pathString, relativeTo: libraryURL)
                }
                accept(candidate)
            }
        }

        walk(plist, keyHint: nil)
        return discovered.sorted { $0.path < $1.path }
    }
}
