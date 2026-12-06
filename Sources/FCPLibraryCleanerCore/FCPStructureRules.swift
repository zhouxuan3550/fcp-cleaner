import Foundation

/// Exact, positional rules. A matching name outside these positions is never a cleanup candidate.
public enum FCPStructureRules {
    public static let libraryDatabaseName = "CurrentVersion.flexolibrary"
    public static let eventDatabaseName = "CurrentVersion.fcpevent"
    public static let originalMediaName = "Original Media"
    public static let cacheLinkName = ".fcpcache"
    public static let externalRulePrefix = "external."

    public struct CandidateRule: Sendable {
        public let id: String
        public let category: CacheCategory
        public let relativePath: [String]

        public init(id: String, category: CacheCategory, relativePath: [String]) {
            self.id = id
            self.category = category
            self.relativePath = relativePath
        }
    }

    public struct ObservationRule: Sendable {
        public let id: String
        public let category: ObservedCacheCategory
        public let relativePath: [String]

        public init(id: String, category: ObservedCacheCategory, relativePath: [String]) {
            self.id = id
            self.category = category
            self.relativePath = relativePath
        }
    }

    /// Rules scoped to an Event directory that itself contains CurrentVersion.fcpevent.
    public static let eventCandidateRules: [CandidateRule] = [
        CandidateRule(id: "event.render-files", category: .renderFiles, relativePath: ["Render Files"]),
        CandidateRule(id: "event.proxy-media", category: .proxyMedia, relativePath: ["Transcoded Media", "Proxy Media"]),
        CandidateRule(id: "event.high-quality-media", category: .optimizedMedia, relativePath: ["Transcoded Media", "High Quality Media"]),
        CandidateRule(id: "event.optimized-media", category: .optimizedMedia, relativePath: ["Optimized Media"]),
    ]

    /// 低价值缓存子目录（实测目录名 2026-11-16）：位于 Render Files 内部，
    /// 生成极快、可放心删除。仅在「低价值重构」开关开启时替代 render-files
    /// 候选参与发现（高代价渲染文件随之保留）。
    public static let eventLowValueCandidateRules: [CandidateRule] = [
        CandidateRule(id: "event.peaks-data", category: .waveform, relativePath: ["Render Files", "Peaks Data"]),
        CandidateRule(id: "event.thumbnail-media", category: .thumbnails, relativePath: ["Render Files", "Thumbnail Media"]),
    ]

    /// 发现用规则集：低价值开关开启时以 Peaks/Thumbnail 两个子目录候选
    /// 替代整个 Render Files（嵌套候选会导致双重计数与嵌套清理事故）。
    /// 发现用规则集：低价值开关开启时以 Peaks/Thumbnail 子目录候选
    /// 替代整个 Render Files（嵌套候选会导致双重计数与嵌套清理事故）。
    public static func eventCandidateRules(lowValueCacheEnabled: Bool) -> [CandidateRule] {
        guard lowValueCacheEnabled else { return eventCandidateRules }
        return eventCandidateRules.filter { $0.id != "event.render-files" } + eventLowValueCandidateRules
    }

    /// 清理复核与 Event 名推导用全量集：结构校验与渲染文件发现模式无关。
    public static var allEventCandidateRules: [CandidateRule] {
        eventCandidateRules + eventLowValueCandidateRules
    }

    /// Shared generated media may live directly under a validated Library root.
    public static let libraryCandidateRules: [CandidateRule] = [
        CandidateRule(id: "library.shared-render-files", category: .renderFiles, relativePath: ["Shared Render Files"]),
        CandidateRule(id: "library.shared-proxy-media", category: .proxyMedia, relativePath: ["Shared Proxy Media"]),
        CandidateRule(id: "library.shared-optimized-media", category: .optimizedMedia, relativePath: ["Shared Optimized Media"]),
    ]

    /// These folders are recognizable, but are deliberately not in the cleanup whitelist.
    public static let eventObservationRules: [ObservationRule] = [
        ObservationRule(id: "event.analysis-files", category: .analysisFiles, relativePath: ["Analysis Files"]),
        ObservationRule(id: "event.audio-analysis-files", category: .analysisFiles, relativePath: ["Audio Analysis Files"]),
    ]

    public struct CandidateLocation: Sendable, Hashable {
        public let eventName: String?
        public let categoryPath: String
    }

    public static func candidateLocation(for url: URL, ruleID: String) -> CandidateLocation? {
        let baseRuleID =
            ruleID.hasPrefix(externalRulePrefix)
            ? String(ruleID.dropFirst(externalRulePrefix.count))
            : ruleID
        if let rule = libraryCandidateRules.first(where: { $0.id == baseRuleID }) {
            return CandidateLocation(eventName: nil, categoryPath: rule.relativePath.joined(separator: " / "))
        }
        guard let rule = allEventCandidateRules.first(where: { $0.id == baseRuleID }) else { return nil }

        var eventURL = url
        for _ in rule.relativePath { eventURL.deleteLastPathComponent() }
        return CandidateLocation(
            eventName: eventURL.lastPathComponent,
            categoryPath: rule.relativePath.joined(separator: " / ")
        )
    }

    public static func matchesConfirmedCandidate(
        _ candidateURL: URL,
        in libraryURL: URL,
        ruleID: String,
        fileManager: FileManager = .default
    ) -> Bool {
        if ruleID.hasPrefix(externalRulePrefix) {
            let baseRuleID = String(ruleID.dropFirst(externalRulePrefix.count))
            guard let cacheRoot = externalCacheRoot(for: libraryURL, fileManager: fileManager) else { return false }
            if let rule = libraryCandidateRules.first(where: { $0.id == baseRuleID }) {
                return candidateURL.standardizedFileURL == url(base: cacheRoot, components: rule.relativePath).standardizedFileURL
            }
            guard let rule = allEventCandidateRules.first(where: { $0.id == baseRuleID }) else { return false }

            var externalEventURL = candidateURL
            for _ in rule.relativePath { externalEventURL.deleteLastPathComponent() }

            let eventName = externalEventURL.lastPathComponent
            let internalEventDatabase =
                libraryURL
                .appendingPathComponent(eventName, isDirectory: true)
                .appendingPathComponent(eventDatabaseName)
            return fileManager.fileExists(atPath: internalEventDatabase.path)
                && candidateURL.standardizedFileURL
                    == url(base: cacheRoot.appendingPathComponent(eventName, isDirectory: true), components: rule.relativePath)
                    .standardizedFileURL
        }

        if let rule = libraryCandidateRules.first(where: { $0.id == ruleID }) {
            return candidateURL.standardizedFileURL == url(base: libraryURL, components: rule.relativePath).standardizedFileURL
        }

        guard let rule = allEventCandidateRules.first(where: { $0.id == ruleID }) else { return false }

        var eventURL = candidateURL
        for _ in rule.relativePath { eventURL.deleteLastPathComponent() }
        // 内部 Event 必须锚定在 libraryURL 之内——与 library/external 分支一致，
        // 防止复用的计划条目把磁盘上任意同构目录当成候选。
        let anchored = eventURL.standardizedFileURL.path
        guard anchored.hasPrefix(libraryURL.standardizedFileURL.path + "/") else { return false }

        let eventDatabase = eventURL.appendingPathComponent(eventDatabaseName)
        guard fileManager.fileExists(atPath: eventDatabase.path) else { return false }
        return candidateURL.standardizedFileURL == url(base: eventURL, components: rule.relativePath).standardizedFileURL
    }

    public static func externalCacheRoot(
        for libraryURL: URL,
        fileManager: FileManager = .default
    ) -> URL? {
        let linkURL = libraryURL.appendingPathComponent(cacheLinkName)
        guard let values = try? linkURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
            values.isSymbolicLink == true,
            let destination = try? fileManager.destinationOfSymbolicLink(atPath: linkURL.path)
        else {
            return nil
        }

        let resolved = URL(
            fileURLWithPath: destination,
            relativeTo: linkURL.deletingLastPathComponent()
        ).standardizedFileURL.resolvingSymlinksInPath()

        let library = libraryURL.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved != library,
            !resolved.path.hasPrefix(library.path + "/"),
            let rootValues = try? resolved.resourceValues(forKeys: [.isDirectoryKey]),
            rootValues.isDirectory == true,
            // 异常 / 恶意链接把整块盘、主目录或系统目录当成缓存根时一律拒绝。
            !isDangerousCacheRoot(resolved, libraryURL: library)
        else { return nil }
        return resolved
    }

    /// 绝不能被当成外置缓存根的位置：文件系统根、系统目录、卷根、用户主目录及其标准子目录，
    /// 以及资源库自身的祖先目录。
    ///
    /// 候选认定是「缓存根 / 与库内 Event 同名的目录 / 规则相对路径」——根一旦落到整块盘或
    /// 主目录上，任何同名目录都会被认领。真实的 Final Cut Pro 外置缓存永远是库外的
    /// 独立包（`<位置>/<库名>.fcpcache`），不会落在这些位置。
    public static func isDangerousCacheRoot(
        _ candidate: URL, libraryURL: URL, homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())
    ) -> Bool {
        let path = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        if path == "/" { return true }

        // 资源库的祖先目录：外置缓存从不以资源库的上级目录为根。
        let libraryPath = libraryURL.standardizedFileURL.resolvingSymlinksInPath().path
        if libraryPath.hasPrefix(path + "/") { return true }

        if dangerousSystemRoots.contains(path) { return true }

        // 卷根：/Volumes/<名>、/home/<名>、/System/Volumes/<名>（系统卷与数据卷的挂载点）。
        for mountParent in volumeMountParents where path.hasPrefix(mountParent + "/") {
            if !path.dropFirst(mountParent.count + 1).contains("/") { return true }
        }

        // 用户主目录本身及其标准子目录（资源库 / 缓存包可以放在它们的下一级，但不能就是它们）。
        let home = homeDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        if path == home { return true }
        if path.hasPrefix(home + "/"),
            path.split(separator: "/", omittingEmptySubsequences: false).count
                == home.split(separator: "/", omittingEmptySubsequences: false).count + 1,
            standardHomeFolders.contains(URL(fileURLWithPath: path).lastPathComponent)
        {
            return true
        }
        return false
    }

    private static let dangerousSystemRoots: Set<String> = [
        "/Applications", "/Library", "/System", "/Users", "/Volumes", "/home", "/private", "/var", "/tmp", "/etc",
        "/usr", "/bin", "/sbin", "/dev", "/opt", "/cores", "/Developer",
    ]

    private static let volumeMountParents = ["/Volumes", "/home", "/System/Volumes"]

    private static let standardHomeFolders: Set<String> = [
        "Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Applications",
    ]

    private static func url(base: URL, components: [String]) -> URL {
        components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}
