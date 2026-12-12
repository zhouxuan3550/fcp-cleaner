// [INPUT]: Final Cut Pro 自动备份目录（默认 ~/Movies/Final Cut Backups.localized）。
// [OUTPUT]: 按资源库分组的只读备份体积统计与超过 30 天旧备份摘要（FinalCutBackupsSummary）。
// [POS]: Core 只读审计——绝不自动删除任何备份，仅提供空间体检与 Finder 定位信息。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation

public struct BackupLibraryGroup: Sendable, Equatable, Identifiable {
    public let libraryName: String
    public let directoryURL: URL
    public let backupCount: Int
    public let totalAllocatedSize: Int64
    public let staleCountOver30Days: Int
    public let staleBytesOver30Days: Int64
    public let latestBackupDate: Date?

    public var id: URL { directoryURL }

    public init(
        libraryName: String,
        directoryURL: URL,
        backupCount: Int,
        totalAllocatedSize: Int64,
        staleCountOver30Days: Int,
        staleBytesOver30Days: Int64,
        latestBackupDate: Date?
    ) {
        self.libraryName = libraryName
        self.directoryURL = directoryURL
        self.backupCount = backupCount
        self.totalAllocatedSize = totalAllocatedSize
        self.staleCountOver30Days = staleCountOver30Days
        self.staleBytesOver30Days = staleBytesOver30Days
        self.latestBackupDate = latestBackupDate
    }
}

public struct FinalCutBackupsSummary: Sendable, Equatable {
    public let backupsRoot: URL
    public let groups: [BackupLibraryGroup]
    public let totalBackupCount: Int
    public let totalAllocatedSize: Int64
    public let staleCountOver30Days: Int
    public let staleBytesOver30Days: Int64

    public init(
        backupsRoot: URL,
        groups: [BackupLibraryGroup],
        totalBackupCount: Int,
        totalAllocatedSize: Int64,
        staleCountOver30Days: Int,
        staleBytesOver30Days: Int64
    ) {
        self.backupsRoot = backupsRoot
        self.groups = groups
        self.totalBackupCount = totalBackupCount
        self.totalAllocatedSize = totalAllocatedSize
        self.staleCountOver30Days = staleCountOver30Days
        self.staleBytesOver30Days = staleBytesOver30Days
    }
}

/// Final Cut Pro 自动备份目录只读空间审计。
/// 典型结构：`~/Movies/Final Cut Backups.localized/<LibraryName>/<Timestamp>.fcpbundle`。
public enum FinalCutBackupsAudit {
    public static func defaultBackupsRoot(homeDirectory: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Movies", isDirectory: true)
            .appendingPathComponent("Final Cut Backups.localized", isDirectory: true)
    }

    public static func audit(
        backupsRoot: URL = defaultBackupsRoot(),
        now: Date = Date(),
        staleThresholdDays: Int = 30
    ) async -> FinalCutBackupsSummary {
        let root = backupsRoot.standardizedFileURL
        return await Task.detached(priority: .utility) {
            auditSynchronously(backupsRoot: root, now: now, staleThresholdDays: staleThresholdDays)
        }.value
    }

    public static func auditSynchronously(
        backupsRoot: URL,
        now: Date = Date(),
        staleThresholdDays: Int = 30,
        fileManager: FileManager = .default
    ) -> FinalCutBackupsSummary {
        guard
            let libraryFolders = try? fileManager.contentsOfDirectory(
                at: backupsRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return FinalCutBackupsSummary(
                backupsRoot: backupsRoot,
                groups: [],
                totalBackupCount: 0,
                totalAllocatedSize: 0,
                staleCountOver30Days: 0,
                staleBytesOver30Days: 0
            )
        }

        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, staleThresholdDays)) * 86_400)
        var groups: [BackupLibraryGroup] = []
        var totalBackups = 0
        var totalBytes: Int64 = 0
        var staleCount = 0
        var staleBytes: Int64 = 0

        for folder in libraryFolders {
            guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                values.isDirectory == true, values.isSymbolicLink != true
            else { continue }
            guard
                let entries = try? fileManager.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }

            var groupCount = 0
            var groupBytes: Int64 = 0
            var groupStaleCount = 0
            var groupStaleBytes: Int64 = 0
            var latestDate: Date?

            for entry in entries where entry.pathExtension.lowercased() == "fcpbundle" {
                guard
                    let entryValues = try? entry.resourceValues(
                        forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
                    ), entryValues.isDirectory == true, entryValues.isSymbolicLink != true
                else { continue }

                let bytes = allocatedSize(of: entry, fileManager: fileManager)
                let modified = entryValues.contentModificationDate
                groupCount += 1
                groupBytes += bytes
                if let modified {
                    if latestDate == nil || modified > latestDate! {
                        latestDate = modified
                    }
                    if modified <= cutoff {
                        groupStaleCount += 1
                        groupStaleBytes += bytes
                    }
                }
            }

            guard groupCount > 0 else { continue }
            groups.append(
                BackupLibraryGroup(
                    libraryName: folder.lastPathComponent,
                    directoryURL: folder,
                    backupCount: groupCount,
                    totalAllocatedSize: groupBytes,
                    staleCountOver30Days: groupStaleCount,
                    staleBytesOver30Days: groupStaleBytes,
                    latestBackupDate: latestDate
                )
            )
            totalBackups += groupCount
            totalBytes += groupBytes
            staleCount += groupStaleCount
            staleBytes += groupStaleBytes
        }

        groups.sort { lhs, rhs in
            if lhs.totalAllocatedSize != rhs.totalAllocatedSize {
                return lhs.totalAllocatedSize > rhs.totalAllocatedSize
            }
            return lhs.libraryName.localizedStandardCompare(rhs.libraryName) == .orderedAscending
        }

        return FinalCutBackupsSummary(
            backupsRoot: backupsRoot,
            groups: groups,
            totalBackupCount: totalBackups,
            totalAllocatedSize: totalBytes,
            staleCountOver30Days: staleCount,
            staleBytesOver30Days: staleBytes
        )
    }

    private static func allocatedSize(of directory: URL, fileManager: FileManager) -> Int64 {
        var total: Int64 = 0
        do {
            try BulkDirectoryWalker.walk(directory, stayOnRootDevice: true) { entry in
                if entry.type == UInt32(VREG.rawValue) {
                    total += entry.allocatedSize
                }
            }
            return total
        } catch {
            guard
                let enumerator = fileManager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey],
                    options: []
                )
            else { return 0 }
            var fallback: Int64 = 0
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]),
                    values.isRegularFile == true
                else { continue }
                fallback += Int64(values.fileAllocatedSize ?? values.fileSize ?? 0)
            }
            return fallback
        }
    }
}
