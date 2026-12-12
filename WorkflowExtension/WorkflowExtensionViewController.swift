import AppKit
import SwiftUI

@MainActor
final class WorkflowExtensionModel: ObservableObject {
    @Published private(set) var libraryName = String(localized: "未检测到打开的项目")
    @Published private(set) var libraryURL: URL?
    @Published private(set) var hostVersion = "Final Cut Pro"
    @Published private(set) var snapshot: WorkflowLibrarySnapshot?

    func refresh() {
        guard let host = WorkflowHostBridge.hostObject() else {
            libraryName = String(localized: "无法连接 Final Cut Pro")
            libraryURL = nil
            snapshot = nil
            return
        }

        if let name = WorkflowHostBridge.stringValue(host, selector: "name"),
            let version = WorkflowHostBridge.stringValue(host, selector: "versionString")
        {
            hostVersion = "\(name) \(version)"
        }

        guard let library = WorkflowHostBridge.activeLibrary(from: host) else {
            libraryName = String(localized: "时间线中没有打开的项目")
            libraryURL = nil
            snapshot = nil
            return
        }
        libraryName = WorkflowHostBridge.stringValue(library, selector: "name") ?? String(localized: "当前资源库")
        let url = WorkflowHostBridge.urlValue(library, selector: "url")
        libraryURL = url
        snapshot = url.flatMap { WorkflowSnapshotBridge.loadSnapshot(for: $0) }
    }
}

/// 通过 Apple Workflow Extension SDK 的 Objective-C 接口读取当前资源库。
enum WorkflowHostBridge {
    static func hostObject() -> NSObject? {
        ProExtensionHostSingleton() as? NSObject
    }

    static func activeLibrary(from host: NSObject) -> NSObject? {
        guard let timeline = objectValue(host, selector: "timeline"),
            var current = objectValue(timeline, selector: "activeSequence")
        else {
            return nil
        }

        // sequence → project → event → library。限制层数防止异常代理形成循环。
        for _ in 0..<6 {
            if let url = urlValue(current, selector: "url"),
                url.pathExtension.lowercased() == "fcpbundle"
            {
                return current
            }
            guard let container = objectValue(current, selector: "container") else { return nil }
            current = container
        }
        return nil
    }

    static func stringValue(_ object: NSObject, selector: String) -> String? {
        objectValue(object, selector: selector) as? String
    }

    static func urlValue(_ object: NSObject, selector: String) -> URL? {
        objectValue(object, selector: selector) as? URL
    }

    private static func objectValue(_ object: NSObject, selector: String) -> NSObject? {
        let action = NSSelectorFromString(selector)
        guard object.responds(to: action) else { return nil }
        return object.perform(action)?.takeUnretainedValue() as? NSObject
    }
}

@objc(WorkflowExtensionViewController)
final class WorkflowExtensionViewController: NSViewController {
    private let model = WorkflowExtensionModel()

    override func loadView() {
        view = NSHostingView(
            rootView: WorkflowExtensionView(
                model: model,
                openApp: { [weak self] archiveIntent in
                    self?.openContainingApp(archiveIntent: archiveIntent)
                }))
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        model.refresh()
    }

    private func openContainingApp(archiveIntent: Bool = false) {
        var components = URLComponents()
        components.scheme = "fcp-cleaner"
        components.host = model.libraryURL == nil ? "open" : "library"
        if let libraryURL = model.libraryURL {
            components.queryItems = [URLQueryItem(name: "path", value: libraryURL.path)]
            if archiveIntent {
                components.queryItems?.append(URLQueryItem(name: "archive", value: "1"))
            }
        }
        guard let url = components.url else { return }
        extensionContext?.open(url)
    }
}

private struct WorkflowExtensionView: View {
    @ObservedObject var model: WorkflowExtensionModel
    let openApp: (Bool) -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private func formatBytes(_ bytes: Int64) -> String {
        Self.byteFormatter.string(fromByteCount: bytes)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.08, blue: 0.10), Color(red: 0.13, green: 0.10, blue: 0.18)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color(red: 0.50, green: 0.27, blue: 0.94))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("FCP Cleaner")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                        Text(model.hostVersion)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.refresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "刷新当前资源库"))
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text(String(localized: "当前资源库"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(model.libraryName)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                    if let url = model.libraryURL {
                        Text(url.path)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                if let snapshot = model.snapshot {
                    snapshotHealthCard(snapshot)
                }

                Button(action: { openApp(false) }) {
                    Label(String(localized: "在 FCP Cleaner 中打开"), systemImage: "arrow.up.forward.app.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.50, green: 0.27, blue: 0.94))
                .disabled(model.libraryURL == nil)

                // 归档就绪交接：跳转主 App 并预选当前库，扩展本身保持只读不执行清理。
                Button(action: { openApp(true) }) {
                    Label(String(localized: "归档就绪：剥离渲染与代理"), systemImage: "archivebox")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(model.libraryURL == nil)
                .help(String(localized: "打开 FCP Cleaner 并预选当前库的完整清理"))
            }
            .padding(18)
        }
        .preferredColorScheme(.dark)
        .frame(minWidth: 360, minHeight: 320)
    }

    private func snapshotHealthCard(_ snapshot: WorkflowLibrarySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "总大小"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(formatBytes(snapshot.totalAllocatedSize))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(localized: "可安全清理"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(formatBytes(snapshot.cleanableSize))
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.65, green: 0.45, blue: 1.0))
                        .monospacedDigit()
                }
            }

            if snapshot.cleanableSize > 0 {
                GeometryReader { proxy in
                    let total = max(1, Double(snapshot.cleanableSize))
                    let renderW = proxy.size.width * (Double(snapshot.renderBytes) / total)
                    let proxyW = proxy.size.width * (Double(snapshot.proxyBytes) / total)
                    let optW = max(0, proxy.size.width - renderW - proxyW)
                    HStack(spacing: 1) {
                        if snapshot.renderBytes > 0 {
                            Rectangle().fill(Color(red: 0.55, green: 0.34, blue: 0.96)).frame(width: max(2, renderW))
                        }
                        if snapshot.proxyBytes > 0 {
                            Rectangle().fill(Color(red: 0.25, green: 0.68, blue: 0.98)).frame(width: max(2, proxyW))
                        }
                        if snapshot.optimizedBytes > 0 {
                            Rectangle().fill(Color(red: 0.96, green: 0.62, blue: 0.24)).frame(width: max(2, optW))
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)
            }

            if snapshot.externalSymlinkCount > 0 {
                Label(
                    snapshot.brokenSymlinkCount > 0
                        ? String(
                            format: String(localized: "含 %@ 个库外原片（%@ 断链）"),
                            String(snapshot.externalSymlinkCount), String(snapshot.brokenSymlinkCount)
                        )
                        : String(format: String(localized: "含 %@ 个库外原片"), String(snapshot.externalSymlinkCount)),
                    systemImage: "link"
                )
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(snapshot.brokenSymlinkCount > 0 ? .red : .orange)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
