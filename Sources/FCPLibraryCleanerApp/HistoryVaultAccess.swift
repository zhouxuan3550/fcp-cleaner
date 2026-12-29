// [INPUT]: 清理历史、已核实的卷和隔离舱批次、系统废纸篓位置。
// [OUTPUT]: 可释放批次及实际清退结果。不能访问的目录保留原关联。
// [POS]: 历史恢复与清退共用的后台校验，测试只注入临时目录。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import FCPLibraryCleanerCore
import Foundation

struct HistoryVaultAccess: Sendable {
    var root: @Sendable (URL) -> URL? = { VaultManager.vaultRoot(for: $0) }
    var trash: @Sendable (URL) throws -> URL = {
        try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: $0, create: false)
    }

    func record(_ entry: CleanupHistoryEntry) -> VaultRecord? {
        guard let id = entry.vaultID, let vaultRoot = root(entry.libraryURL),
            let record = VaultManager.loadRecord(id: id, in: vaultRoot),
            record.libraryURL.standardizedFileURL == entry.libraryURL.standardizedFileURL
        else { return nil }
        if let expected = entry.volumes?[entry.libraryURL.path], CleanupRun.volume(entry.libraryURL) != expected { return nil }
        return record
    }

    func orphanSize(_ entry: CleanupHistoryEntry) -> Int64? {
        guard !entry.trashedItems.isEmpty, let record = record(entry), !record.entries.isEmpty else { return nil }
        let originals = Set(entry.trashedItems.map(\.originalURL))
        guard record.entries.allSatisfy({ originals.contains($0.originalURL) }) else { return nil }
        for item in entry.trashedItems {
            let parent = item.trashURL.deletingLastPathComponent().standardizedFileURL
            guard let expected = entry.volumes?[item.originalURL.path],
                CleanupRun.volume(parent) == expected,
                let actual = try? trash(parent),
                actual.standardizedFileURL.resolvingSymlinksInPath() == parent.resolvingSymlinksInPath()
            else { return nil }
            let descriptor = open(parent.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var info = stat()
            guard fstatat(descriptor, item.trashURL.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == -1,
                errno == ENOENT
            else { return nil }
        }
        return record.estimatedBytes
    }

    /// 只允许清退本次全部成功、且每一份克隆都明确包含在用户确认范围内的批次。
    func removeAfterPurge(_ entry: CleanupHistoryEntry, outcome: TrashPurgeOutcome) -> Bool {
        guard let id = entry.vaultID, outcome.failedCount == 0, outcome.relocated.isEmpty,
            !outcome.removed.isEmpty, outcome.removed == Set(entry.trashedItems),
            let record = record(entry)
        else { return false }
        let removed = Set(outcome.removed.map(\.originalURL))
        guard record.entries.allSatisfy({ removed.contains($0.originalURL) }) else { return false }
        return VaultManager.removeBatch(id: id, in: root(entry.libraryURL))
    }
}
