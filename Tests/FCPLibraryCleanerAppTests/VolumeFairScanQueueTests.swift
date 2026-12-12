// [INPUT]: LibraryScanQueue（卷感知公平调度）。
// [OUTPUT]: P1-3.2 行为验证：每卷限额、跨卷并行、Round-Robin、选中优先、容量与合并、未知卷桶。
// [POS]: App 测试；用 LibraryRecord 纯内存档案（无磁盘访问）。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import Foundation
import Testing

@testable import FCPLibraryCleanerApp

@MainActor
struct VolumeFairScanQueueTests {
    /// 造一个已解析卷身份的记录（纯内存，不触发探测）。
    private func record(onVolume volume: String, named name: String) -> LibraryRecord {
        let url = URL(fileURLWithPath: volume + "/" + name + ".fcpbundle")
        let metadata = VolumeMetadata(
            volumeURL: URL(fileURLWithPath: volume, isDirectory: true), volumeName: volume,
            volumeID: volume, lastActivity: nil)
        let record = LibraryRecord(url: url, prefetched: ValidatedLibraryCandidate(url: url, metadata: metadata))
        #expect(record.hasResolvedVolumeMetadata)
        return record
    }

    private var internalVolume: String { "/" }
    private var externalVolume: String { "/Volumes/LaCie" }

    @Test("每卷限额：机械卷单槽排队时，内置卷槽位照常派发（不再被队头阻塞）")
    func perVolumeLimitUnblocksOtherVolumes() {
        let queue = LibraryScanQueue()
        // 机械卷 3 个库 + 内置卷 1 个库。机械卷每卷 1 槽。
        let raid = (0..<3).map { record(onVolume: externalVolume, named: "raid\($0)") }
        let local = record(onVolume: internalVolume, named: "local")
        for item in raid + [local] {
            queue.enqueue(item, preserveLastCleanup: false, force: false)
        }

        // 队头阻塞回归断言：不 finish 任何任务，一次 drain 内
        // 机械卷只派发 1 个（单槽），内置卷派发 1 个——旧全局 FIFO 会把
        // 前两个槽都给机械卷的库、第三个等机械盘空转。
        var dispatched: [LibraryRecord.ID] = []
        for _ in 0..<4 {
            guard let request = queue.takeNext(preferredID: nil) else { break }
            dispatched.append(request.record.id)
        }
        let raidDispatched = dispatched.filter { id in raid.contains { $0.id == id } }
        let localDispatched = dispatched.filter { $0 == local.id }
        #expect(raidDispatched.count == 1, "机械卷单槽：3 个库只派发 1 个，实际 \(raidDispatched.count)")
        #expect(localDispatched.count == 1, "内置卷不受机械卷阻塞")
        #expect(queue.pendingCount == 2, "机械卷剩余 2 个仍在排队")
    }

    @Test("单卷完成后放行同卷下一个请求（finish 扣减活跃计数）")
    func finishingFreesTheVolumeSlot() {
        let queue = LibraryScanQueue()
        let raid = (0..<2).map { record(onVolume: externalVolume, named: "raid\($0)") }
        for item in raid { queue.enqueue(item, preserveLastCleanup: false, force: false) }
        #expect(queue.takeNext(preferredID: nil) != nil)
        #expect(queue.takeNext(preferredID: nil) == nil, "同卷单槽：第二个必须等待")
        queue.finish(raid[0])
        #expect(queue.takeNext(preferredID: nil)?.record.id == raid[1].id)
    }

    @Test("Round-Robin：两卷轮流派发，单卷不会连吃多个槽位窗口")
    func roundRobinAcrossVolumes() {
        let queue = LibraryScanQueue(limit: 4)
        let raid = (0..<2).map { record(onVolume: externalVolume, named: "raid\($0)") }
        let locals = (0..<2).map { record(onVolume: internalVolume, named: "local\($0)") }
        // 全部先入机械卷，再入内置卷——同一卷内保持 FIFO。
        for item in raid { queue.enqueue(item, preserveLastCleanup: false, force: false) }
        for item in locals { queue.enqueue(item, preserveLastCleanup: false, force: false) }

        // 每卷 1 槽：一次派发一卷；释放后另一卷的请求才能走。
        var volumes: [String] = []
        var finished: [LibraryRecord.ID] = []
        while let request = queue.takeNext(preferredID: nil) {
            volumes.append(request.record.volumeURL.path)
            queue.finish(request.record)
            finished.append(request.record.id)
            guard finished.count < 8 else { break }
        }
        #expect(finished.count == 4, "四条请求应全部派发：\(finished.count)")
        // 跨卷轮转：相邻两次派发不来自同一卷。
        for (before, after) in zip(volumes, volumes.dropFirst()) {
            #expect(before != after, "派发应跨卷轮转，实际 \(volumes)")
        }
    }

    @Test("选中优先：选中的库若在其卷队首则直取")
    func preferredLibraryJumpsAhead() {
        let queue = LibraryScanQueue(limit: 4)
        let raid = (0..<3).map { record(onVolume: externalVolume, named: "raid\($0)") }
        for item in raid { queue.enqueue(item, preserveLastCleanup: false, force: false) }
        #expect(queue.takeNext(preferredID: raid[2].id)?.record.id == raid[2].id, "选中库优先：即使不在队首也直取")
        queue.finish(raid[2])
        #expect(queue.takeNext(preferredID: nil)?.record.id == raid[0].id, "其余保持 FIFO")
    }

    @Test("全局槽位随活跃卷数放宽；固定 limit 注入时以注入值为准")
    func globalLimitScalesWithVolumes() {
        let fixed = LibraryScanQueue(limit: 1)
        let solo = record(onVolume: externalVolume, named: "solo")
        let other = record(onVolume: internalVolume, named: "other")
        fixed.enqueue(solo, preserveLastCleanup: false, force: false)
        #expect(fixed.takeNext(preferredID: nil) != nil)
        fixed.enqueue(other, preserveLastCleanup: false, force: false)
        #expect(fixed.takeNext(preferredID: nil) == nil, "固定 limit=1：全局槽占满后不再派发")

        // 未注入 limit：两卷各 1 槽同时活跃，全局下限 3 允许两卷并行。
        let fair = LibraryScanQueue()
        for item in [solo, other] { fair.enqueue(item, preserveLastCleanup: false, force: false) }
        fair.finish(solo)
        #expect(fair.takeNext(preferredID: nil) != nil)
    }

    @Test("未知卷桶：卷身份未回填的记录保守单槽派发，回填后进入真实卷桶")
    func unknownVolumeBucketIsConservative() {
        let queue = LibraryScanQueue()
        let unknown = LibraryRecord(url: URL(fileURLWithPath: "/tmp/unknown-\(UUID().uuidString).fcpbundle"))
        #expect(!unknown.hasResolvedVolumeMetadata)
        queue.enqueue(unknown, preserveLastCleanup: false, force: false)
        #expect(queue.takeNext(preferredID: nil) != nil)

        let secondUnknown = LibraryRecord(url: URL(fileURLWithPath: "/tmp/unknown-\(UUID().uuidString).fcpbundle"))
        queue.enqueue(secondUnknown, preserveLastCleanup: false, force: false)
        #expect(queue.takeNext(preferredID: nil) == nil, "未知卷桶同样每卷 1 槽")
    }

    @Test("removePending 从卷桶移除并清空 isQueued；全部移空后 isPending 归零")
    func removePendingCleansUp() {
        let queue = LibraryScanQueue()
        let raid = (0..<2).map { record(onVolume: externalVolume, named: "raid\($0)") }
        for item in raid { queue.enqueue(item, preserveLastCleanup: false, force: false) }
        #expect(queue.removePending(raid[1]))
        #expect(!raid[1].isQueued)
        #expect(queue.removePending(raid[1]) == false, "重复移除是空操作")
        #expect(queue.takeNext(preferredID: nil)?.record.id == raid[0].id)
        queue.finish(raid[0])
        #expect(!queue.isPending)
    }

    @Test("跨卷混编的容量、合并与选中优先（旧行为回归）")
    func legacyCapacityAndMerge() {
        let queue = LibraryScanQueue(limit: 2)
        let first = record(onVolume: externalVolume, named: "first")
        let second = record(onVolume: externalVolume + "2", named: "second")
        let preferred = record(onVolume: internalVolume, named: "preferred")
        for item in [first, second, preferred] { queue.enqueue(item, preserveLastCleanup: false, force: false) }
        queue.enqueue(preferred, preserveLastCleanup: true, force: true)

        let selected = queue.takeNext(preferredID: preferred.id)
        #expect(selected?.record.id == preferred.id)
        #expect(selected?.force == true)
        #expect(selected?.preserveLastCleanup == true)
        #expect(!preferred.isQueued)
    }
}
