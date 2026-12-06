import FCPLibraryCleanerCore
import Foundation

struct CleanupSummaryLibrary: Identifiable, Sendable {
    let id = UUID()

    let name: String
    let freedSize: Int64
    let itemCount: Int
    let errorMessage: String?
    let succeeded: Bool
}

struct CleanupSummary: Identifiable, Sendable {
    let id = UUID()

    let title: String
    let libraryCount: Int
    let totalFreedSize: Int64
    let totalItemCount: Int
    let categories: Set<CacheCategory>
    let errorCount: Int
    let elapsedSeconds: Double
    let libraries: [CleanupSummaryLibrary]
}
