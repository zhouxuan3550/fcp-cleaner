import Foundation
import Testing

@testable import FCPLibraryCleanerApp

struct WorkflowCallbackTests {
    @Test("workflow callback extracts only fcpbundle file paths")

    func extractsLibraryURL() throws {
        let callback = try #require(
            URL(
                string:
                    "fcp-cleaner://library?path=%2FVolumes%2FRAID%2F%E9%A1%B9%E7%9B%AE.fcpbundle"
            ))
        #expect(AppDelegate.workflowCallback(from: callback)?.libraryURL.path == "/Volumes/RAID/项目.fcpbundle")
        #expect(AppDelegate.workflowCallback(from: callback)?.archiveIntent == false)

        #expect(AppDelegate.workflowCallback(from: URL(string: "fcp-cleaner://open")!) == nil)
        #expect(AppDelegate.workflowCallback(from: URL(string: "https://example.com/library.fcpbundle")!) == nil)
        #expect(AppDelegate.workflowCallback(from: URL(string: "fcp-cleaner://library?path=/tmp/file.txt")!) == nil)
    }
}

@Test("workflow callback parses archive intent")

func parsesArchiveIntent() throws {
    let callback = try #require(
        URL(
            string:
                "fcp-cleaner://library?path=%2Ftmp%2Flib.fcpbundle&archive=1"
        ))

    let result = AppDelegate.workflowCallback(from: callback)
    #expect(result?.archiveIntent == true)
    #expect(result?.libraryURL.path == "/tmp/lib.fcpbundle")

    let noArchive = AppDelegate.workflowCallback(from: URL(string: "fcp-cleaner://library?path=%2Ftmp%2Flib.fcpbundle")!)
    #expect(noArchive?.archiveIntent == false)
}
