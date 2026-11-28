import AppKit

import Foundation



@MainActor

final class FinderServiceProvider: NSObject {

    @objc(scanLibraries:userData:error:)

    func scanLibraries(

        _ pasteboard: NSPasteboard,

        userData: String,

        error: AutoreleasingUnsafeMutablePointer<NSString?>

    ) {

        let urls = (pasteboard.readObjects(

            forClasses: [NSURL.self],

            options: [.urlReadingFileURLsOnly: true]

        ) as? [URL] ?? []).filter { $0.pathExtension.lowercased() == "fcpbundle" }

        guard !urls.isEmpty else {

            error.pointee = String(localized: "请选择 .fcpbundle 资源库") as NSString

            return

        }

        LibraryStore.shared.add(libraryURLs: urls)

        LibraryStore.shared.showMainWindow()

    }

}



@MainActor

final class AppDelegate: NSObject, NSApplicationDelegate {

    private let serviceProvider = FinderServiceProvider()



    func applicationDidFinishLaunching(_ notification: Notification) {

        NSApplication.shared.servicesProvider = serviceProvider

        NSUpdateDynamicServices()

    }



    func application(_ sender: NSApplication, openFiles filenames: [String]) {

        let urls = filenames.map(URL.init(fileURLWithPath:)).filter { $0.pathExtension.lowercased() == "fcpbundle" }

        LibraryStore.shared.add(libraryURLs: urls)

        LibraryStore.shared.showMainWindow()

        sender.reply(toOpenOrPrint: .success)

    }



    func application(_ application: NSApplication, open urls: [URL]) {

        let callbackResults = urls.compactMap(Self.workflowCallback(from:))

        let libraryURLs = callbackResults.map(\.libraryURL)

        if !libraryURLs.isEmpty {

            LibraryStore.shared.add(libraryURLs: libraryURLs)

        }

        // v5.0 4.2：Workflow Extension「归档就绪」意图——扫描完成后自动进入
        // 确认弹窗（绝不绕过预检，用户仍需手动确认）。

        if let archive = callbackResults.first(where: \.archiveIntent)?.libraryURL {

            LibraryStore.shared.pendingArchiveIntent = archive

        }

        LibraryStore.shared.showMainWindow()

    }



    struct WorkflowCallback: Sendable, Equatable {
        let libraryURL: URL
        let archiveIntent: Bool
    }

    nonisolated static func workflowCallback(from callbackURL: URL) -> WorkflowCallback? {

        guard callbackURL.scheme == "fcp-cleaner",

              callbackURL.host == "library",

              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),

              let path = components.queryItems?.first(where: { $0.name == "path" })?.value else {

            return nil

        }

        let url = URL(fileURLWithPath: path).standardizedFileURL

        guard url.pathExtension.lowercased() == "fcpbundle" else { return nil }

        let archive = components.queryItems?.first(where: { $0.name == "archive" })?.value == "1"

        return WorkflowCallback(libraryURL: url, archiveIntent: archive)

    }

}
