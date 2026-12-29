// [INPUT]: LibraryRecord 的扫描请求（含每卷遍历限额的卷画像）。
// [OUTPUT]: 卷感知的公平调度：按卷分桶、每卷限额、Round-Robin 与选中优先。
// [POS]: App 扫描调度；底层并发仍由 Core 的 VolumeTraversalScheduler 逐卷把守。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Darwin
import Foundation
import Observation

@MainActor
struct ScanRequest {
    let record: LibraryRecord
    var preserveLastCleanup: Bool
    var force: Bool
}

/// Owns queue ordering, deduplication and per-volume scan slots.
///
/// 旧的单一 FIFO + 全局 3 槽存在队头阻塞：外置机械阵列上 100 个库排在前面时，
/// 3 个全局槽全被机械盘占满（每卷限额 1），另外 2 个槽原地空等、内置 NVMe 闲置。
/// 现在按卷分桶：每卷独立限额（内置 SSD 3 / 外置 SSD 2 / 机械盘与网络卷 1），
/// 全局槽位随活跃卷数放宽；同卷请求 Round-Robin，选中资源库优先派发。
@MainActor
@Observable
final class LibraryScanQueue {
    /// 每卷并发上限（与 VolumeScanProfile.limit 的语义对齐，取队列层的保守值）。
    static func volumeSlotLimit(for volumeID: String?) -> Int {
        guard let volumeID, !volumeID.isEmpty else { return 1 }
        // 内置卷数据卷的稳定命名；其余卷按保守值 1 处理，真实画像由底层
        // VolumeTraversalScheduler 解析（队列层宁可少开槽，绝不会超发）。
        return volumeID == "/" ? 3 : 1
    }

    private struct Bucket {
        var requests: [ScanRequest] = []
        var activeCount = 0
    }

    /// 测试与「无卷信息」场景注入的固定限额。
    private let fixedLimit: Int?

    /// 按卷分桶的待发请求；`nil` 键收留卷信息尚未回填的记录。
    private var pendingByVolume: [String?: Bucket] = [:]
    private var active: [LibraryRecord.ID: LibraryRecord] = [:]

    /// 活跃卷数变化时放宽/收紧全局槽位：min(8, max(3, 活跃卷 × 2))。
    var editingActive = false
    private var globalLimit: Int { editingActive ? 1 : (fixedLimit ?? min(8, max(3, pendingByVolume.count * 2))) }

    init(limit: Int? = nil) { self.fixedLimit = limit.map { max(1, $0) } }

    /// 有待发请求或仍有活跃扫描。空桶（只挂 activeCount）不算 pending。
    var isPending: Bool {
        pendingByVolume.values.contains { !$0.requests.isEmpty } || !active.isEmpty
    }

    var pendingCount: Int { pendingByVolume.values.reduce(0) { $0 + $1.requests.count } }

    func enqueue(_ record: LibraryRecord, preserveLastCleanup: Bool, force: Bool) {
        let key = volumeKey(record)
        if var bucket = pendingByVolume[key], let index = bucket.requests.firstIndex(where: { $0.record.id == record.id }) {
            // 同库重复请求合并：force 一经置位不回落。
            bucket.requests[index].force = bucket.requests[index].force || force
            if preserveLastCleanup {
                bucket.requests[index].preserveLastCleanup = true
            }
            pendingByVolume[key] = bucket
        } else if active[record.id] == nil {
            var bucket = pendingByVolume[key] ?? Bucket()
            bucket.requests.append(ScanRequest(record: record, preserveLastCleanup: preserveLastCleanup, force: force))
            pendingByVolume[key] = bucket
            record.isQueued = true
        }
    }

    private func pendingIndex(of record: LibraryRecord, in key: String?) -> Int? {
        pendingByVolume[key]?.requests.firstIndex { $0.record.id == record.id }
    }

    /// 卷分桶键：记录已有卷身份用卷 URL 路径，否则进「未知卷」桶（每卷 1 槽，保守）。
    private func volumeKey(_ record: LibraryRecord) -> String? {
        record.hasResolvedVolumeMetadata ? record.volumeURL.standardizedFileURL.path : nil
    }

    /// 取下一个可派发的请求：选中优先，其余在各活跃卷间 Round-Robin。
    /// 一个卷可派发的前提：该卷活跃数 < 每卷限额，且全局活跃数 < 全局限额。
    func takeNext(preferredID: LibraryRecord.ID?) -> ScanRequest? {
        guard active.count < globalLimit else { return nil }

        // 1) 选中资源库所在卷优先：只要该卷还有空槽，直接派发它桶内的队首
        //（队首即该库自身——入队顺序内它可能在任意位置，逐个跳过它前面的请求
        // 会破坏同卷 FIFO；改为只在「选中库位于队首」时直取，否则走正常轮转）。
        if let preferredID,
            let (key, bucket) = pendingByVolume.first(where: { $0.value.requests.contains { $0.record.id == preferredID } }),
            bucket.activeCount < (fixedLimit ?? Self.volumeSlotLimit(for: key))
        {
            return pop(recordID: preferredID, in: key)
        }

        // 2) Round-Robin：最近派发过的卷沉底（Robin 序号升序），空闲卷轮转。
        let keys = pendingByVolume.keys.sorted { (a, b) in
            robinOrder[a ?? "", default: 0] < robinOrder[b ?? "", default: 0]
        }
        for key in keys {
            guard let bucket = pendingByVolume[key], !bucket.requests.isEmpty else { continue }
            let volumeLimit = fixedLimit ?? Self.volumeSlotLimit(for: key)
            guard bucket.activeCount < volumeLimit else { continue }
            return popFirst(in: key)
        }
        return nil
    }

    /// 取指定卷桶的队首请求并入座（同卷内 FIFO）。
    private func popFirst(in key: String?) -> ScanRequest? {
        guard var bucket = pendingByVolume[key], !bucket.requests.isEmpty else { return nil }
        return seal(bucket.requests.removeFirst(), in: key, bucket: &bucket)
    }

    /// 选中优先：把指定请求从它的卷桶里摘出并派发（同卷内乱序一拍，其余保持 FIFO）。
    private func pop(recordID: LibraryRecord.ID, in key: String?) -> ScanRequest? {
        guard var bucket = pendingByVolume[key],
            let index = bucket.requests.firstIndex(where: { $0.record.id == recordID })
        else { return nil }
        return seal(bucket.requests.remove(at: index), in: key, bucket: &bucket)
    }

    private func seal(_ request: ScanRequest, in key: String?, bucket: inout Bucket) -> ScanRequest {
        bucket.activeCount += 1
        pendingByVolume[key] = bucket
        active[request.record.id] = request.record
        request.record.isQueued = false
        robinCounter += 1
        robinOrder[key ?? ""] = robinCounter
        return request
    }

    private var robinOrder: [String: Int] = [:]
    private var robinCounter = 0

    @discardableResult
    func removePending(_ record: LibraryRecord) -> Bool {
        let key = volumeKey(record)
        guard var bucket = pendingByVolume[key],
            let index = bucket.requests.firstIndex(where: { $0.record.id == record.id })
        else { return false }
        bucket.requests.remove(at: index)
        record.isQueued = false
        if bucket.requests.isEmpty && bucket.activeCount == 0 {
            pendingByVolume.removeValue(forKey: key)
        } else {
            pendingByVolume[key] = bucket
        }
        return true
    }

    func finish(_ record: LibraryRecord) {
        active.removeValue(forKey: record.id)
        let key = volumeKey(record)
        guard var bucket = pendingByVolume[key] else { return }
        bucket.activeCount = max(0, bucket.activeCount - 1)
        if bucket.requests.isEmpty && bucket.activeCount == 0 {
            pendingByVolume.removeValue(forKey: key)
        } else {
            pendingByVolume[key] = bucket
        }
    }
}

extension ScanRequest {
    /// force 一经置位不回落。
    fileprivate mutating func forceMerge(_ force: Bool) {
        self.force = self.force || force
    }
}
