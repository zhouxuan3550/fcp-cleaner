// [INPUT]: 当前库或总览范围、临时目录授权、MediaReviewSession 只读快照。
// [OUTPUT]: 原片核对窗口、跨库搜索、候选明细、Finder 定位和显式导出。
// [POS]: 总览与资源库明细共用的独立工具，无清理及自动重连操作。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import FCPLibraryCleanerCore
import SwiftUI
import UniformTypeIdentifiers

struct MediaReviewButton: View {
    let store: LibraryStore
    var only: UUID? = nil
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label("核对原片", systemImage: "doc.text.magnifyingglass")
                .font(AppFont.body(.medium))
                .frame(maxWidth: only == nil ? .infinity : nil, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(only == nil ? String(localized: "核对所有未忽略资源库的原片") : String(localized: "核对当前资源库的原片"))
        .sheet(isPresented: $showing) { MediaReviewSheet(store: store, only: only) }
    }
}

struct MediaReviewSheet: View {
    let store: LibraryStore
    let only: UUID?
    @State private var session: MediaReviewSession

    init(store: LibraryStore, only: UUID?, session: MediaReviewSession = MediaReviewSession()) {
        self.store = store
        self.only = only
        _session = State(initialValue: session)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var exportError: String?
    @State private var saving = false
    @State private var showIssues = false
    @State private var saveTask: Task<Void, Never>?
    private var scope: [ReviewScope] { ReviewScope.read(store, only: only) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .foregroundStyle(AppColor.settingsHighlight).font(.title2)
                Text("原片核对").font(.title3.weight(.semibold))
                if let report = session.report {
                    Text(String(format: String(localized: "%@ 个库 · %@ 条外链"),
                                String(report.libraries.count), String(report.rows.count)))
                        .foregroundStyle(AppColor.secondaryText).monospacedDigit()
                    Text(report.finishedAt, style: .time).foregroundStyle(AppColor.secondaryText)
                }
                Spacer()
                Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).disabled(session.running || saving || scope.isEmpty)
                    .help("重新核对").accessibilityLabel("重新核对")
            }.padding(.horizontal, 20).padding(.vertical, 15)
            Divider()
            if let report = session.report {
                if !report.unreadable.isEmpty {
                    Button {
                        showIssues.toggle()
                    } label: {
                        Label(String(format: String(localized: "核对不完整 · %@ 处无法读取"), String(report.unreadable.count)),
                              systemImage: "exclamationmark.triangle")
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.plain).foregroundStyle(AppColor.warning)
                    .padding(.horizontal, 20).padding(.vertical, 9)
                    .popover(isPresented: $showIssues) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(report.unreadable.indices, id: \.self) { i in
                                    Text(verbatim: report.unreadable[i].path).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.padding()
                        }.frame(width: 440, height: 210)
                    }
                }
                if !report.rows.isEmpty {
                    MediaReviewResults(report: report, choose: choose).id(report.finishedAt)
                        .disabled(saving)
                } else {
                    placeholder(report.unreadable.isEmpty ? String(localized: "未识别到外链原片") : String(localized: "请检查磁盘或访问权限"))
                }
            } else if let progress = session.progress {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(progressTitle(progress)).monospacedDigit()
                    Button("取消核对") { session.stop(String(localized: "已取消核对")) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                placeholder(session.message ?? String(localized: "暂无可核对的资源库"))
            }
            Divider()
            HStack(spacing: 12) {
                if let report = session.report, !report.rows.isEmpty || !report.unreadable.isEmpty {
                    Button { export(report) } label: {
                        Label("导出全部 CSV…", systemImage: "square.and.arrow.up")
                    }.help("包含完整路径").disabled(saving)
                }
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Text("仅核对外链，重连请在 FCP 中完成。")
                    .font(.callout).foregroundStyle(AppColor.secondaryText)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).padding(.vertical, 13)
        }
        .frame(width: 842, height: 532)
        .background(AppColor.workspace)
        .foregroundStyle(AppColor.primaryText)
        .onAppear { refresh() }
        .onDisappear { session.stop(); saveTask?.cancel() }
        .onChange(of: scope) { _, _ in invalidate() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in invalidate() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in invalidate() }
        .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好") { exportError = nil }
        } message: { Text(verbatim: exportError ?? "") }
    }

    private func invalidate() {
        showIssues = false
        saveTask?.cancel()
        session.invalidate()
    }

    private func refresh() {
        guard !scope.isEmpty else { session.stop(); return }
        session.start(scope.map(\.library))
    }

    private func placeholder(_ title: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "link").font(.largeTitle).foregroundStyle(AppColor.secondaryText)
            Text(title).font(.headline)
            if !scope.isEmpty { Button("重新核对") { refresh() } }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func progressTitle(_ progress: OriginalMediaReview.Progress) -> String {
        switch progress {
        case .inventory(let n): String(format: String(localized: "正在核对外链 · %@"), String(n))
        case .searching(let n): String(format: String(localized: "正在查找副本 · %@ 个文件"), String(n))
        case .reading(let n, let total, let read, let size):
            String(format: String(localized: "正在比对内容 · %@/%@"), String(n), String(total))
                + "   " + FormatHelpers.bytes(read) + " / " + FormatHelpers.bytes(size)
        case .comparing(let n, let total): String(format: String(localized: "正在比对内容 · %@/%@"), String(n), String(total))
        }
    }

    private func choose(_ compare: Bool) {
        guard let report = session.report else { return }
        let panel = NSOpenPanel()
        panel.title = compare ? String(localized: "选择原片目录") : String(localized: "选择副本目录")
        panel.prompt = compare ? String(localized: "比对内容") : String(localized: "查找副本")
        panel.message = compare
            ? String(localized: "逐字节读取此目录内的在线原片及唯一同名副本。")
            : String(localized: "按目标文件名查找，不读取文件内容。")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url, session.report?.finishedAt == report.finishedAt else { return }
        session.start(report.libraries, destination: compare ? report.destination : url, originals: compare ? url : nil)
    }

    private func export(_ report: OriginalMediaReview.Report) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "FCP-Original-Media.csv"
        panel.message = String(localized: "导出所有核对记录，包含完整路径。")
        guard panel.runModal() == .OK, let url = panel.url, session.report?.finishedAt == report.finishedAt else { return }
        saving = true
        saveTask = Task {
            defer { saving = false }
            let job = Task.detached(priority: .utility) {
                let data = try report.csv()
                try Task.checkCancellation()
                try data.write(to: url, options: .atomic)
            }
            do { try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() } }
            catch is CancellationError { }
            catch { exportError = error.localizedDescription }
        }
    }
}

// MARK: - 结果列表

struct MediaReviewResults: View {
    typealias Review = OriginalMediaReview
    let report: Review.Report
    let choose: (Bool) -> Void
    @State private var query = ""
    @State private var filter: ReviewFilter = .all
    @State private var selected: URL?
    @State private var counts: [ReviewFilter: Int] = [:]
    @State private var filtered: [Review.Row]?
    @State private var filtering = false
    private struct Criteria: Equatable {
        let query: String
        let filter: ReviewFilter
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { choose(false) } label: {
                    Label("查找副本…", systemImage: "folder.badge.magnifyingglass")
                }.buttonStyle(.borderedProminent).tint(AppColor.accent)
                if let destination = report.destination {
                    Text(verbatim: destination.path).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(AppColor.secondaryText).help(destination.path)
                    Button("比对内容…") { choose(true) }
                        .disabled(report.searchIncomplete || !report.rows.contains(where: { $0.availability == .online && $0.candidates.count == 1 }))
                        .help("选择原片目录，逐字节比对唯一同名副本")
                }
                Spacer(minLength: 4)
                if filtering { ProgressView().controlSize(.small) }
                TextField("搜索文件、资源库或路径", text: $query)
                    .textFieldStyle(.roundedBorder).frame(width: 205)
            }.padding(.horizontal, 18).padding(.top, 13)
            ScrollView(.horizontal) {
                filters
            }.scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true)
            Divider()
            results
        }
        .task {
            let input = report
            counts = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: ReviewFilter.allCases.map { f in
                    (f, input.rows.count(where: f.includes))
                })
            }.value
        }
        .task(id: Criteria(query: query, filter: filter)) {
            let input = report, choice = filter, search = query
            filtering = true
            if !search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            }
            let job = Task.detached(priority: .userInitiated) { choice.rows(in: input, query: search) }
            let matches = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            filtered = matches
            selected = matches.first?.id
            filtering = false
        }
    }

    private var filters: some View {
        HStack(spacing: 4) {
            ForEach(ReviewFilter.allCases, id: \.self) { value in
                let count = counts[value] ?? (value == .all ? report.rows.count : 0)
                if count > 0 {
                    Button { filter = value } label: {
                        HStack(spacing: 5) {
                            Text(value.title)
                            Text(verbatim: String(count)).monospacedDigit()
                        }
                        .font(.callout.weight(.medium)).padding(.horizontal, 8).padding(.vertical, 5)
                        .foregroundStyle(filter == value ? AppColor.settingsHighlight : AppColor.secondaryText)
                        .background(filter == value ? AppColor.settingsHighlight.opacity(0.13) : .clear, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == value ? .isSelected : [])
                }
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var results: some View {
        let rows = filtered ?? report.rows
        let active = rows.first(where: { $0.id == selected }) ?? rows.first
        return HStack(spacing: 0) {
            List(rows, selection: Binding(get: { active?.id }, set: { selected = $0 })) { row in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: row.name).font(.body.weight(.medium))
                        Text(verbatim: [row.libraryName, row.event].compactMap { $0 }.joined(separator: "  ·  "))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(row.resultText).font(.callout).lineLimit(1).fixedSize()
                        .foregroundStyle(active?.id == row.id ? Color.primary : row.statusColor)
                }
                .frame(height: 43).contentShape(Rectangle()).tag(row.id)
            }
            .listStyle(.inset).scrollContentBackground(.hidden).frame(width: 335)
            .background(AppColor.panel)
            .accessibilityLabel("外链原片")
            Divider()
            if let active {
                ReviewDetail(row: active, originals: report.originals).id(active.id)
            } else {
                Text("没有匹配的原片").foregroundStyle(AppColor.secondaryText).frame(maxWidth: .infinity)
            }
        }
    }
}

private extension OriginalMediaReview.Row {
    var statusColor: Color {
        switch result {
        case .notFound, .different: AppColor.settingsDestructive
        case .identical: AppColor.success
        case .ambiguous, .sameFile, .uncertain: AppColor.warning
        default: availability == .online ? AppColor.secondaryText : AppColor.warning
        }
    }
}

private struct ReviewDetail: View {
    let row: OriginalMediaReview.Row
    let originals: URL?
    @State private var copied: URL?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 13) {
                HStack {
                    Image(systemName: "film").foregroundStyle(AppColor.settingsHighlight)
                    Text(verbatim: row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                        .help(row.name)
                    Spacer()
                    Text(row.resultText).foregroundStyle(row.statusColor).fixedSize()
                }
                Text(verbatim: [row.library.lastPathComponent, row.event, row.link.lastPathComponent].compactMap { $0 }.joined(separator: "  /  "))
                    .font(.callout).foregroundStyle(AppColor.secondaryText)
                    .lineLimit(2).truncationMode(.middle).help(row.link.path).textSelection(.enabled)
                Divider()
                HStack {
                    Text("链接目标").fontWeight(.semibold)
                    if row.result != .unchecked { Text(row.availabilityText).foregroundStyle(AppColor.secondaryText) }
                    Spacer()
                    if row.outsideDestination == true {
                        Label("指向副本目录外", systemImage: "arrow.up.right").foregroundStyle(AppColor.warning)
                    }
                }
                if let target = row.target { path(target, reveal: row.availability == .online) }
                if !row.candidates.isEmpty {
                    Divider()
                    Text(row.candidates.count > 1 ? String(localized: "同名位置 · 需人工核对") : String(localized: "同名位置"))
                        .fontWeight(.semibold)
                    ForEach(row.candidates, id: \.self) { url in path(url, reveal: true) }
                }
                if let originals, row.result == .candidate, row.availability == .online {
                    Text("原片不在所选目录内").foregroundStyle(AppColor.warning).help(originals.path)
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func path(_ url: URL, reveal: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: url.path).font(.system(.callout, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path, forType: .string)
                copied = url
            } label: { Image(systemName: copied == url ? "checkmark" : "doc.on.doc") }
            .accessibilityLabel("复制路径").help("复制路径")
            if reveal {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Image(systemName: "magnifyingglass")
                }.accessibilityLabel("在 Finder 中定位").help("在 Finder 中定位")
            }
        }.buttonStyle(.borderless)
    }
}
