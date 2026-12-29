// [INPUT]: LibraryScanResult、LibraryRecord 与设计令牌。
// [OUTPUT]: 详情面板的对应区块视图。
// [POS]: 自 ViewsLibraryDetail.swift 按职责拆分；详见该目录 AGENTS.md。
// [PROTOCOL]: Update this header on change, then check AGENTS.md

import AppKit
import Charts
import FCPLibraryCleanerCore
import SwiftUI

struct LibraryStatusBadge: View {
    let library: LibraryRecord
    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
            Text(
                library.isQueued
                    ? String(localized: "等待扫描")
                    : library.isScanning
                        ? String(localized: "扫描中")
                        : library.accessReport?.mounted == false
                            ? String(localized: "磁盘已断开")
                            : library.scanError != nil
                                ? String(localized: "扫描失败")
                                : library.cleanupError != nil
                                    ? String(localized: "清理受阻")
                                    : library.usedCachedScan ? String(localized: "增量复用") : String(localized: "已就绪")
            )
        }
        .font(AppFont.small(.semibold))
        .foregroundStyle(AppColor.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AppColor.control)
        .clipShape(Capsule())
        .help(library.cleanupError ?? "")
    }

    private var statusDotColor: Color {
        if library.accessReport?.mounted == false || library.scanError != nil || library.cleanupError != nil {
            return AppColor.danger
        }
        if library.isQueued || library.isScanning {
            return AppColor.accent
        }
        return AppColor.success
    }
}

struct QueuedScanView: View {
    let library: LibraryRecord
    let store: LibraryStore
    @ScaledMetric(relativeTo: .largeTitle) private var queuedIconSize: CGFloat = 28
    @ScaledMetric(relativeTo: .title2) private var queuedTitleSize: CGFloat = 19
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "hourglass")
                .font(.system(size: queuedIconSize, weight: .light))
                .foregroundStyle(AppColor.accent)
            Text("等待扫描")
                .font(.system(size: queuedTitleSize, weight: .semibold, design: .rounded))
            Button("取消") { store.cancelScan(library) }
                .buttonStyle(.borderless)
                .foregroundStyle(AppColor.secondaryText)
        }
    }
}

struct ScanningView: View {
    let library: LibraryRecord
    let store: LibraryStore
    @ScaledMetric(relativeTo: .title2) private var scanningTitleSize: CGFloat = 20
    var body: some View {
        VStack(spacing: 20) {
            ProgressView()
                .controlSize(.large)
                .tint(AppColor.accent)
            Text("正在扫描资源库")
                .font(.system(size: scanningTitleSize, weight: .semibold, design: .rounded))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 12)], spacing: 12) {
                ScanCounter(value: library.scanProgress.files.formatted(), label: String(localized: "文件"))
                ScanCounter(value: library.scanProgress.directories.formatted(), label: String(localized: "文件夹"))
                ScanCounter(value: FormatHelpers.bytes(library.scanProgress.allocatedBytes), label: String(localized: "已扫描"))
            }
            if let partial = library.scanPartialResults {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 12)], spacing: 12) {
                    ForEach(CacheCategory.displayCases(in: partial.allocatedByCategory.map(\.key)), id: \.self) { category in
                        ScanCounter(
                            value: FormatHelpers.bytes(partial.allocatedByCategory[category, default: 0]), label: category.chineseName)
                    }
                }
            }
            Button("取消") { store.cancelScan(library) }
                .buttonStyle(.borderless)
                .foregroundStyle(AppColor.secondaryText)
            // 大库扫描是体验的情绪谷底：明确告知不阻塞操作，给用户掌控感
            Text("扫描在后台进行，可继续浏览其他资源库")
                .font(AppFont.small(.medium))
                .foregroundStyle(AppColor.tertiaryText)
        }
    }
}

struct ScanCounter: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: String
    let label: String
    var body: some View {
        VStack(spacing: 4) {
            Text(value)
                .font(AppFont.heading(.semibold, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: value)
            Text(label)
                .font(AppFont.caption())
                .foregroundStyle(AppColor.secondaryText)
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 94, minHeight: 60)
        .background(AppColor.panel)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct ScanErrorView: View {
    let library: LibraryRecord
    let store: LibraryStore
    @ScaledMetric(relativeTo: .largeTitle) private var errorIconSize: CGFloat = 30
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: errorIconSize))
                .foregroundStyle(AppColor.danger)
            Text(library.scanError ?? "尚未扫描")
                .font(AppFont.body())
                .foregroundStyle(AppColor.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            if case .known(.permissionDenied) = library.preflightFailure {
                PreflightRecovery(store: store, record: library)
            } else {
                Button("重新扫描") { store.scan(library) }
                    .buttonStyle(HeaderButtonStyle(emphasized: true))
            }
        }
    }
}
