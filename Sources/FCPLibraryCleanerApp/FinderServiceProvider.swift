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

        let archiveURL = callbackResults.first(where: \.archiveIntent)?.libraryURL

        // v5.0 4.2 P0-4：意图先行——add 之前设置，消除时序竞态。

        if let archiveURL {

            LibraryStore.shared.pendingArchiveIntent = archiveURL

        }

        let libraryURLs = callbackResults.map(\.libraryURL)

        if !libraryURLs.isEmpty {

            LibraryStore.shared.add(libraryURLs: libraryURLs)

        }

        // 目标库已在列表且已有扫描结果：add 不会触发重扫，直接进入确认弹窗

        //（仍走完整预检；无扫描结果则留给扫描完成分支触发）。

        if let archiveURL,

           let existing = LibraryStore.shared.libraries.first(where: {

               $0.url.standardizedFileURL == archiveURL.standardizedFileURL

           }),

           existing.scanResult != nil {

            LibraryStore.shared.pendingArchiveIntent = nil

            LibraryStore.shared.requestClean(existing)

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
