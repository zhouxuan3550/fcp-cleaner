// [INPUT]: LibraryStore 的只读范围快照、用户本轮选择的两个目录及 Core 核对结果。
// [OUTPUT]: 可取消的窗口状态、检索索引、带路径和比对范围的 CSV。
// [POS]: 原片核对的独立状态容器，不持有清理请求，不回写扫描结果。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import FCPLibraryCleanerCore
import Observation

struct ReviewScope: Equatable {
    let library: OriginalMediaReview.Library
    let id: UUID
    let generation: UUID
    let lastScan: Date?
    let refreshing: Bool

    @MainActor static func read(_ store: LibraryStore, only: UUID?) -> [Self] {
        store.libraries.compactMap { record in
            guard only.map({ record.id == $0 }) ?? !store.isLibraryIgnored(record) else { return nil }
            return Self(library: .init(record.url, volumeID: record.expectedVolumes[record.volumeURL] ?? record.volumeID), id: record.id,
                        generation: record.eventWatchID, lastScan: record.lastScanned,
                        refreshing: record.isScanning || record.isQueued || record.eventRefreshPending)
        }
    }
}

@MainActor @Observable
final class MediaReviewSession {
    typealias Review = OriginalMediaReview
    private(set) var report: Review.Report?
    private(set) var progress: Review.Progress?
    private(set) var message: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var run = UUID()

    var running: Bool { progress != nil }

    func start(_ libraries: [Review.Library], destination: URL? = nil, originals: URL? = nil) {
        let previous = originals == nil ? nil : report
        stop()
        let token = run
        message = nil
        progress = .inventory(0)
        job = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { [weak self] in
                let scoped = [destination, originals].compactMap { $0 }.filter { $0.startAccessingSecurityScopedResource() }
                defer { for url in scoped { url.stopAccessingSecurityScopedResource() } }
                return try Review.inspect(libraries, destination: destination, originals: originals, matching: previous) { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self, self.run == token, self.running else { return }
                        self.progress = update
                    }
                }
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, self.run == token, !Task.isCancelled else { return }
            self.progress = nil
            self.job = nil
            switch result {
            case .success(let fresh): self.report = fresh
            case .failure(Review.Failure.changedFolder):
                self.message = String(localized: "副本目录或文件已变化，请重新查找。")
            case .failure:
                self.message = String(localized: "无法核对目录，请检查磁盘或权限后重新选择。")
            }
        }
    }

    func stop(_ reason: String? = nil) {
        run = UUID()
        job?.cancel()
        job = nil
        progress = nil
        report = nil
        message = reason
    }

    func invalidate() {
        stop(String(localized: "磁盘或资源库已变化，请重新核对。"))
    }

    deinit { job?.cancel() }
}

extension OriginalMediaReview.Row {
    var libraryName: String { library.deletingPathExtension().lastPathComponent }

    var availabilityText: String {
        switch availability {
        case .online: String(localized: "在线")
        case .offline: isDirectoryLink ? String(localized: "目录离线") : String(localized: "离线")
        case .directory: String(localized: "目录链接")
        case .unknown: String(localized: "无法核实")
        }
    }

    var resultText: String {
        switch result {
        case .unchecked: availabilityText
        case .candidate: String(localized: "同名候选")
        case .ambiguous: String(format: String(localized: "重名 %@"), String(candidates.count))
        case .identical: String(localized: "内容一致")
        case .different: String(localized: "内容不同")
        case .sameFile: String(localized: "同一文件")
        case .notFound: String(localized: "未找到")
        case .uncertain: String(localized: "未核实")
        }
    }
}

enum ReviewFilter: CaseIterable {
    case all, offline, missing, duplicate, different, matching, unverified, outside

    var title: String {
        switch self {
        case .all: String(localized: "全部")
        case .offline: String(localized: "离线")
        case .missing: String(localized: "未找到")
        case .duplicate: String(localized: "重名")
        case .different: String(localized: "内容不同")
        case .matching: String(localized: "内容一致")
        case .unverified: String(localized: "待核实")
        case .outside: String(localized: "目录外")
        }
    }

    func includes(_ row: OriginalMediaReview.Row) -> Bool {
        switch self {
        case .all: true
        case .offline: row.availability == .offline
        case .missing: row.result == .notFound
        case .duplicate: row.result == .ambiguous
        case .different: row.result == .different
        case .matching: row.result == .identical
        case .unverified: row.availability == .unknown || row.isDirectoryLink
            || row.result == .uncertain || row.result == .sameFile || row.result == .candidate
        case .outside: row.outsideDestination == true
        }
    }

    func rows(in report: OriginalMediaReview.Report, query: String) -> [OriginalMediaReview.Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if self == .all && text.isEmpty { return report.rows }
        return report.rows.filter { row in
            guard !Task.isCancelled, includes(row) else { return false }
            return text.isEmpty || row.link.path.localizedCaseInsensitiveContains(text)
                || row.target?.path.localizedCaseInsensitiveContains(text) == true
                || row.candidates.contains { $0.path.localizedCaseInsensitiveContains(text) }
        }
    }
}

extension OriginalMediaReview.Report {
    /// 用户显式导出全部明细。使用稳定列名，防止表格软件把用户文件名解释成公式。
    func csv() throws -> Data {
        var text = "\u{FEFF}library,event,link,target,availability,copy_folder,source_folder,outside_copy_folder,result,candidate,checked_at\r\n"
        let time = finishedAt.ISO8601Format()
        func quote(_ raw: String) -> String {
            let trimmed = raw.drop(while: { $0.isWhitespace })
            let prefix = trimmed.first.map { "=+-@".contains($0) } == true ? "'" : ""
            return "\"" + prefix + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        func append(_ values: [String]) {
            text += values.map(quote).joined(separator: ",") + "\r\n"
        }
        for row in rows {
            try Task.checkCancellation()
            let fields = [row.library.path, row.event ?? "", row.link.path, row.target?.path ?? "",
                          (row.isDirectoryLink && row.availability == .offline ? "offlineDirectory" : row.availability.rawValue), destination?.path ?? "", originals?.path ?? "",
                          row.outsideDestination.map { $0 ? "yes" : "no" } ?? "", row.result.rawValue]
            if row.candidates.isEmpty { append(fields + ["", time]) }
            for url in row.candidates {
                try Task.checkCancellation()
                append(fields + [url.path, time])
            }
        }
        for url in unreadable {
            append(["", "", url.path, "", "unknown", destination?.path ?? "", originals?.path ?? "", "", "unreadable", "", time])
        }
        return Data(text.utf8)
    }
}
