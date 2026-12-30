// [INPUT]: 临时资源库、外链、原片和独立交付目录。
// [OUTPUT]: 全量查找、内容判定、目录与卷边界及取消回归证据。
// [POS]: 只在当前测试创建的目录内读写。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

@testable import FCPLibraryCleanerCore
import Foundation
import Testing

struct OriginalMediaReviewTests {
    typealias Review = OriginalMediaReview
    private let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private let fm = FileManager.default
    private var source: URL { base.appending(path: "原盘") }
    private var copies: URL { base.appending(path: "交付") }

    private func write(_ url: URL, _ data: Data = Data([1])) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func library(_ name: String = "海岸") throws -> URL {
        let root = base.appending(path: name + ".fcpbundle")
        try write(root.appending(path: "CurrentVersion.flexolibrary"))
        try write(root.appending(path: "日落/CurrentVersion.fcpevent"))
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: copies, withIntermediateDirectories: true)
        return root
    }

    private func link(_ library: URL, _ name: String, to target: String) throws {
        let path = library.appending(path: "日落/Original Media/" + name)
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: path.path, withDestinationPath: target)
    }

    @Test("跨库同名事件与相对目标按真实链接分别保留，只遍历一次所选目录")
    func inventory() throws {
        defer { try? fm.removeItem(at: base) }
        let a = try library(), b = try library("山间")
        for lib in [a, b] {
            try link(lib, "别名.mov", to: "../../../原盘/实际.mov")
            try link(lib, "重复.mov", to: source.appending(path: "双机.mov").path)
            try link(lib, "空.mov", to: source.appending(path: "缺.mov").path)
        }
        for item in ["实际.mov", "A/双机.mov", "B/双机.mov", "别名.mov", "不查.fcpcache/缺.mov", "X.fcpbundle/缺.mov", ".隐藏/缺.mov"] {
            try write(copies.appending(path: item))
        }
        try fm.createSymbolicLink(at: copies.appending(path: "缺.mov"), withDestinationURL: copies.appending(path: "实际.mov"))
        try fm.createSymbolicLink(at: copies.appending(path: "旁路"), withDestinationURL: base)
        let report = try Review.inspect([.init(a), .init(b)], destination: copies)
        #expect(report.filesChecked == 4)
        #expect(Set(report.rows.map(\.id)).count == 6)
        #expect(report.rows.allSatisfy { $0.availability == .offline && $0.outsideDestination == true })
        #expect(report.rows.filter { $0.result == .ambiguous && $0.candidates.count == 2 }.count == 2)
        #expect(report.rows.filter { $0.result == .notFound }.count == 2)
        #expect(report.rows.filter { $0.result == .candidate && $0.name == "实际.mov" }.count == 2)
        #expect(try fm.destinationOfSymbolicLink(atPath: a.appending(path: "日落/Original Media/别名.mov").path) == "../../../原盘/实际.mov")
    }

    @Test("独立副本逐块比对、同一文件、权限范围外及同名冲突")
    func comparison() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        var bytes = Data(repeating: 42, count: 1_048_610)
        for name in ["A", "B", "C", "D", "E"] {
            let src = source.appending(path: name)
            try write(src, bytes)
            try link(lib, name, to: src.path)
        }
        try write(copies.appending(path: "A"), bytes)
        bytes[bytes.count - 1] += 1
        try write(copies.appending(path: "B"), bytes)
        try fm.linkItem(at: source.appending(path: "C"), to: copies.appending(path: "C"))
        try write(copies.appending(path: "D"))
        try write(copies.appending(path: "E"))
        try write(copies.appending(path: "x/E"))
        try link(lib, "F", to: copies.appending(path: "A").path)
        let report = try Review.inspect([.init(lib)], destination: copies, originals: source)
        #expect(report.rows.map(\.result) == [.identical, .different, .sameFile, .different, .ambiguous, .candidate])
        #expect(report.rows.first?.outsideDestination == true)
        #expect(report.rows.last?.outsideDestination == false)
        let excluded = try Review.inspect([.init(lib)], destination: copies, originals: copies)
        #expect(excluded.rows.first?.result == .candidate)
        #expect(excluded.rows.last?.result == .sameFile)
        #expect(try Data(contentsOf: source.appending(path: "B")).last == 42)
    }

    @Test("缺失库、卷身份不匹配、目录依赖、目录软链接均不能冒充原片")
    func unavailable() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        #expect(try Review.inspect([.init(lib)]).rows.isEmpty)
        try fm.createSymbolicLink(at: lib.appending(path: "日落/Original Media"), withDestinationURL: source)
        try write(copies.appending(path: "原盘"))
        let report = try Review.inspect([.init(lib), .init(lib, volumeID: "wrong"), .init(copies)], destination: copies)
        #expect(report.rows.count == 1)
        #expect(report.rows.first?.availability == .directory)
        #expect(report.rows.first?.candidates.isEmpty == true)
        #expect(report.unreadable.count == 2)
        let alias = base.appending(path: "别名")
        try fm.createSymbolicLink(at: alias, withDestinationURL: copies)
        for path in [alias, lib, base.appending(path: "不存在")] {
            #expect(throws: Review.Failure.invalidFolder) { try Review.inspect([.init(lib)], destination: path) }
        }
    }

    @Test("501 个实际断链均参与查找，原扫描的保护上限不变")
    func fullInventory() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        for i in 0..<501 { try link(lib, "a\(i).mov", to: source.appending(path: "v\(i).mov").path) }
        try write(copies.appending(path: "v500.mov"))
        let report = try Review.inspect([.init(lib)], destination: copies)
        #expect(report.rows.count == 501)
        #expect(report.rows.filter { $0.result == .candidate }.count == 1)
        let summary = OriginalMediaLinkAudit.audit(libraryURL: lib, eventURLs: [lib.appending(path: "日落")])
        #expect(summary.brokenSymlinkCount == 501 && summary.brokenLinks.count == 200)
    }

    @Test("中间软链接不能掩盖库外原片或把外部文件算进交付目录")
    func intermediateLinks() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        try write(source.appending(path: "原片.mov"))
        try fm.createSymbolicLink(at: lib.appending(path: "日落/桥"), withDestinationURL: source)
        try fm.createSymbolicLink(at: copies.appending(path: "桥"), withDestinationURL: source)
        try link(lib, "库内跳转", to: "../桥/原片.mov")
        try link(lib, "副本跳转", to: copies.appending(path: "桥/原片.mov").path)
        try write(copies.appending(path: "原片.mov"))
        let report = try Review.inspect([.init(lib)], destination: copies, originals: base)
        #expect(report.rows.count == 2)
        #expect(report.rows.allSatisfy { $0.outsideDestination == true && $0.result != .identical })
    }

    @Test("Original Media 目录本身可离线，指向交付根本身时属于范围内")
    func wholeDirectory() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        let media = lib.appending(path: "日落/Original Media")
        let missing = copies.appending(path: "离线")
        try fm.createSymbolicLink(at: media, withDestinationURL: missing)
        try fm.createSymbolicLink(at: lib.appending(path: "Original Media"), withDestinationURL: copies)
        let report = try Review.inspect([.init(lib)], destination: copies)
        #expect(report.rows.count == 2)
        #expect(report.rows.allSatisfy { $0.outsideDestination == false && $0.candidates.isEmpty })
        #expect(report.rows.filter { $0.availability == .offline }.count == 1)
    }

    @Test("选择原片上层目录也不能读取嵌套资源库、缓存包或数据库")
    func excludePackages() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        for path in ["B.fcpbundle/CurrentVersion.flexolibrary", "C.fcpcache/A.mov", "B.fcpbundle/普通.mov", "CurrentVersion.fcpevent"] {
            let original = source.appending(path: path)
            try write(original)
            try write(copies.appending(path: original.lastPathComponent))
            try link(lib, original.lastPathComponent, to: original.path)
        }
        let report = try Review.inspect([.init(lib)], destination: copies, originals: source)
        #expect(report.rows.count == 4)
        #expect(report.rows.allSatisfy { $0.result == .uncertain })
    }

    @Test("不可读子目录不把未知结果判定为未找到或一致")
    func partialSearch() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        let denied = copies.appending(path: "未授权")
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try link(lib, "offline", to: source.appending(path: "找不到.mov").path)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path) }
        guard !fm.isReadableFile(atPath: denied.path) else { return }
        let report = try Review.inspect([.init(lib)], destination: copies)
        #expect(report.searchIncomplete && report.unreadable.count == 1)
        #expect(report.rows.first?.result == .uncertain)
    }

    @Test("查找后交换同名交付目录，拒绝读入新目录继续比对")
    func replacement() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        try write(source.appending(path: "film.mov"))
        try write(copies.appending(path: "film.mov"))
        try link(lib, "film.mov", to: source.appending(path: "film.mov").path)
        let first = try Review.inspect([.init(lib)], destination: copies)
        try fm.moveItem(at: copies, to: base.appending(path: "已挪走"))
        try write(copies.appending(path: "film.mov"))
        #expect(throws: Review.Failure.changedFolder) {
            try Review.inspect([.init(lib)], destination: copies, originals: source, matching: first)
        }
    }

    @Test("子目录在索引后被置换，同名项变化使核对失效")
    func nestedReplacement() throws {
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        let card = copies.appending(path: "卡1"), target = source.appending(path: "A.mov")
        let swapped = base.appending(path: "移出")
        try write(target)
        try link(lib, "A.mov", to: target.path)
        try write(card.appending(path: "A.mov"))
        #expect(throws: Review.Failure.changedFolder) {
            try Review.inspect([.init(lib)], destination: copies, originals: source) { stage in
                guard case .comparing(0, _) = stage else { return }
                let manager = FileManager.default
                try? manager.moveItem(at: card, to: swapped)
                try? manager.createDirectory(at: card.appending(path: "复本"), withIntermediateDirectories: true)
                try? Data([1]).write(to: card.appending(path: "A.mov"))
                try? Data([1]).write(to: card.appending(path: "复本/A.mov"))
            }
        }
        #expect(fm.fileExists(atPath: swapped.appending(path: "A.mov").path))
        let fresh = try Review.inspect([.init(lib)], destination: copies, originals: source)
        #expect(fresh.rows.first?.result == .ambiguous)
    }

    @Test("分块读取中途发生替换，不能提交内容一致")
    func fileChanged() throws {
        defer { try? fm.removeItem(at: base) }
        let a = source.appending(path: "film.mov"), b = copies.appending(path: "film.mov")
        let data = Data(repeating: 3, count: 2_097_152)
        try write(a, data)
        try write(b, data)
        let original = try ReviewFolder(source)
        let destination = try ReviewFolder(copies)
        var replaced = false
        let result = try ReviewComparison.compare(a, b, sources: original, copies: destination) { read, _ in
            if read == 1_048_576 {
                replaced = (try? data.write(to: b, options: .atomic)) != nil
            }
        }
        #expect(replaced && result == .uncertain)
    }

    @Test("取消后不提交半份报告")
    func cancelled() async throws {
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Review.inspect([])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("大目录中缺失、同长错拷与正确交付分别计数")
    func scale() throws {
        guard ProcessInfo.processInfo.environment["FCP_REVIEW_SCALE"] == "1" else { return }
        defer { try? fm.removeItem(at: base) }
        let lib = try library()
        for n in 0..<10_020 {
            let name = "clip-\(n).mov"
            let original = source.appending(path: name)
            try Data([7]).write(to: original)
            if n < 10_000 { try Data([n < 10 ? 8 : 7]).write(to: copies.appending(path: name)) }
            try link(lib, name, to: original.path)
        }
        let start = ContinuousClock.now
        let report = try Review.inspect([.init(lib)], destination: copies, originals: source)
        let counts = Dictionary(grouping: report.rows, by: \.result).mapValues(\.count)
        print("scale: \(report.filesChecked) files, \(counts), \(start.duration(to: .now))")
        #expect(report.unreadable.isEmpty && report.filesChecked == 10_000)
        #expect(counts == [.notFound: 20, .different: 10, .identical: 9990])
    }
}
