# FCP Cleaner

Swift 6 + SwiftUI + AppKit + XcodeGen + Swift Package Manager。当前版本 5.5.1。主程序最低 macOS 15.0，Workflow Extension 最低 macOS 15.6。

<directory>
Sources/FCPLibraryCleanerApp/ - 主程序状态、扫描调度、安全清理与界面；详见该目录的 AGENTS.md。
Sources/FCPLibraryCleanerCore/ - 白名单规则、扫描器、指纹和清理引擎；详见该目录的 AGENTS.md。
Sources/fcp-library-scanner/ - 命令行工具：只读扫描与默认预演的 clean。目录递归发现 .fcpbundle，空路径和空 Event 拒绝执行，--low-value-only 仅选波形和缩略图。
WorkflowExtension/ - Final Cut Pro Workflow Extension。
Tests/ - Core 和 App 层验证；App 测试详见其子目录的 AGENTS.md。
Assets/ - 应用图标与主页素材。
Benchmarks/ - 性能基线及测量说明。
Scripts/ - 构建与发布辅助脚本。check_native_build.sh 在独立目录验证签名构建。
Config/ - 签名与发布配置。CRemoveFile 供旧 SDK 显式导入系统 removefile.h。
</directory>

<config>
project.yml - XcodeGen 工程定义、版本和扩展 SDK 配置。
Package.swift - Swift Package Manager 目标与 Sparkle 精确版本。
PROJECT_HANDOFF_ZH.md - 产品安全边界、发布流程和已知风险。
ORIGINAL_MEDIA_REVIEW.md - 原片核对的任务范围、只读边界与验收。
LICENSE - 项目现有授权；修改授权须先取得用户明确同意。
</config>

总览按候选的实际卷规划。库与 Event 剪辑保护、离线原片保护和共享目录排除同样约束重试。旧快照只供展示。

清理链路只接受 Core 白名单内的确认项。所有扫描展示数据与最终删除决策隔离；清理前必须保持既有预检和指纹复核。按轮次、卷和逐项移动回执恢复任务。历史写入成功后才能核销，未完成项不得自动执行。隔离舱按实际验证的批次清退。界面文案以简体中文为主，并保留英文翻译及 macOS 15 兼容性。

[PROTOCOL]: Update this header on change, then check AGENTS.md
