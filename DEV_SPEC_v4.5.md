# FCP Cleaner v4.5 开发任务书与验收门禁（Agent 交付规范）

> **基线版本**：`4.4.0`（Build `443`，项目路径 `/Users/macstudio/Documents/CodeX/FCP Cleaner`）  
> **目标版本**：`4.5.0`（Build `450`）  
> **交付方式**：按本任务书完成 WP-1 ~ WP-6 开发、全量测试通过、0 编译警告并打包 universal2 DMG，提交给审校 Agent 逐项核验与查收。

---

## 0. 绝对红线与反模式禁令（违反任一条直接退回）

1. **安全红线不可突破**：
   - 清理白名单严格限定在 `FCPStructureRules`，任何新增只读分析（如外链原片检测）**绝不进入清理计划、绝不修改/移动任何原片或数据库**。
   - **禁止跟随符号链接递归**进入库外目录（`Original Media` 外链检测只做 `lstat` / `.isSymbolicLinkKey` + `destinationOfSymbolicLink`，不遍历目标目录）。
   - 任何写入资源库目录的操作（含 Vault 原位还原）必须通过 `LibraryUseDetector().libraryIsInUse(libraryURL)` 校验 FCP 占用，且 **`lsof` 与磁盘遍历一律放后台 `Task.detached`，严禁在 `@MainActor` 同步执行**。
2. **禁止制造“半成品”与回归**：
   - 任何新增设置项或状态开关，必须同时打通：UI 控件 + 持久化 + `ScanResultCache` 缓存隔离 + `Localizable.xcstrings` 英文翻译 + 单元测试。
   - 修改 `CleanupHistoryStore` 内存条目字段（如 `vaultID = nil`）后，**必须保证 `persist()` 发生在赋值之后**。
   - 严禁修改签名配置、Entitlements 或 LICENSE；`release.sh` 必须在**最终代码提交/定稿之后**执行，确保 DMG 与代码 `HEAD` 完全一致。
3. **代码与文档纪律**：
   - 本轮完成后，`Sources/` 下**所有 `.swift` 文件行数严格 ≤ 800 行**。
   - 严禁引入新的编译器警告，且必须清零现有警告（`swift test` 做到 **0 Warning**）。
   - 严禁出现双反斜杠未插值断言（如 `"\\(x)"`）或测试泄漏临时目录（所有临时根目录必须 `defer` 删除）。
   - 新增/拆分/删除文件后，必须同步更新对应目录的 `AGENTS.md`（遵循 `[PROTOCOL]`）。

---

## 1. 工作包详细需求（WP-1 ~ WP-6）

### WP-1：隔离舱（Vault）完整体验闭环
**目标**：让 4.4.0 已落地的 APFS `clonefile` 隔离舱从“隐藏后台功能”升级为“可见、可控、30 秒内可即时撤回”的闭环体验。

1. **Core 层统计与全量清退接口**（`Sources/FCPLibraryCleanerCore/VaultManager.swift`）：
   - 新增只读汇总模型与方法：
     ```swift
     public struct VaultSummary: Sendable, Equatable {
         public let batchCount: Int
         public let estimatedBytes: Int64
     }
     public static func summary(in vaultRoots: [URL]) async -> VaultSummary
     @discardableResult
     public static func purgeAllSnapshots(in vaultRoots: [URL]) async -> Int64
     ```
   - 要求：
     - `summary` 与 `purgeAllSnapshots` 内部均用 `Task.detached(priority: .utility)` 后台执行；
     - `vaultRoots` 去重（按 `standardizedFileURL`），不存在的根目录静默跳过；
     - 清退后清理空的外层 `{stamp}_{library}` 目录（复用 `removeDirectoryIfEmpty`）。
2. **设置页隔离舱可见化与一键释放**（`Sources/FCPLibraryCleanerApp/ViewsSettingsAndHistory.swift`、`CleanupHistoryStore.swift`）：
   - 在「清理安全 → 隔离舱保留期」下方展示当前隔离舱汇总（例如：`当前隔离舱：3 个批次 · 约 18.4 GB`；为 0 时显示 `当前隔离舱：空`）；
   - 打开设置页时异步刷新汇总；当 `batchCount > 0` 时显示「立即释放全部隔离舱」按钮，点击弹出二次确认 Alert，确认后在后台调用 `VaultManager.purgeAllSnapshots`，并把 `CleanupHistoryStore.entries` 中所有 `vaultID` 置空后 `persist()`，最后刷新汇总数字。
3. **清理完成 Toast 浮层增加「原位还原」快捷按钮**（`ViewsCleanupNotice.swift`、`ContentView.swift`、`LibraryStore.swift`、`LibraryStore+Cleanup.swift`）：
   - 给 `CleanupNotice` 增加可选关联字段：`var undoHistoryEntryID: UUID? = nil`（仅单库清理成功且产生了 `vaultID` 时填充）；
   - 当 `notice.undoHistoryEntryID != nil` 时，`CleanupNoticeView` 显示紧凑的「原位还原」按钮（无多余解释文案）；
   - 点击后调用 `store.restoreVaultFromNotice(entryID)`：复用 `cleanupHistory.restoreFromVault(entry)`（保证走后台 `lsof` 与指纹核验），还原成功后触发该库重新扫描，并在通知/状态中反馈结果，避免用户再进历史窗口翻找。
   - **顺带修复**：`ViewsCleanupNotice.swift:120` 的 `categorySummary` 改为使用 `CacheCategory.displayCases(in: Array(notice.categories))`，使低价值缓存模式下的波形/缩略图类目也能正确展示。

---

### WP-2：低价值缓存开关即时生效闭环
**目标**：解决在设置页切换「重构低价值缓存（波形/缩略图）」后，主界面仍停留在旧模式扫描结果、需手动逐个刷新的割裂感。

1. **位置**：`Sources/FCPLibraryCleanerApp/LibraryStore.swift`（`lowValueCacheSplitEnabled.didSet`）
2. **行为规范**：
   - 当 `lowValueCacheSplitEnabled` 值真正发生变化（`oldValue != lowValueCacheSplitEnabled`）且当前不在清理中（`!isCleaning && !isPreflighting`）时：
     - 清空当前 `batchSelectedIDs`（避免勾选集合对应旧模式体积）；
     - 对所有已有 `scanResult != nil` 且当前未忽略的在线资源库调用 `scan(record, preserveLastCleanup: false, force: false)`（因 `ScanResultCache` 已按 `lowValueCacheEnabled` 隔离，旧模式缓存会自动未命中并按新模式重扫；若之前已扫过新模式且磁盘无变化，则可直接复用新模式缓存！）。
   - **注意**：`init` 阶段不触发，仅在运行期值变化时触发；测试注入环境需可控、不引入悬空异步副作用。

---

### WP-3：「归档就绪」外链原始素材只读提示（后期交片防脱机）
**目标**：剪辑师准备冷备归档或移盘交付前，识别 `Original Media` 中指向资源库外部的符号链接（外链素材），只读提醒防止脱机。

1. **Core 层只读检测**（新建或放入 `FCPLibraryCleanerCore`，建议新建 `Sources/FCPLibraryCleanerCore/OriginalMediaLinkAudit.swift`）：
   ```swift
   public struct ExternalOriginalMediaSummary: Codable, Sendable, Equatable {
       /// Original Media 目录下指向库外的符号链接总数
       public let externalSymlinkCount: Int
       /// 指向库外但当前目标不存在的断链数
       public let brokenSymlinkCount: Int
   }
   ```
   - **严格实现约束**：
     - 仅遍历已验证 Event（含 `CurrentVersion.fcpevent`）下的 `Original Media`（以及库根直挂旧布局的 `Original Media`）；
     - 枚举时使用 `options: [.skipsHiddenFiles]` 且**禁止穿透目录符号链接**（遇符号链接时读取 `destinationOfSymbolicLink`，解析相对路径后用 `standardizedFileURL` 判断是否落在 `libraryURL` 外部；不进入链接目标目录）；
     - 挂载到 `LibraryScanResult` 作为可选字段 `public var externalOriginalMedia: ExternalOriginalMediaSummary? = nil`（旧缓存缺字段按 `nil` 解码，不破坏缓存兼容性），并在 `LibraryScanner.performScan` 中顺手统计（复用已有的 Event 列表，开销极低）。
2. **UI 展示**（`ViewsConfirmationSheets.swift`、`ViewsDetailCleanupCards.swift`）：
   - 仅当 `externalSymlinkCount > 0` 时，在单库清理确认弹窗（`SingleCleanConfirmationSheet`）及详情操作区显示一行克制提示（图标 `link` + 柔和警示色）：
     - 若 `brokenSymlinkCount == 0`：`含 %@ 个库外链接原片，归档移盘前建议先在 FCP 中合并媒体`
     - 若 `brokenSymlinkCount > 0`：`含 %@ 个库外链接原片（%@ 个目标离线），归档前请先核对媒体`
   - 当 `externalSymlinkCount == 0` 时完全不显示，保持界面零噪音。

---

### WP-4：详情页外置缓存（`.fcpcache`）一键 Finder 定位
**目标**：当资源库存在外置缓存时，允许剪辑师一键在 Finder 中打开对应的外置缓存根目录排查占用。

1. **位置**：`Sources/FCPLibraryCleanerApp/ViewsLibraryDetail.swift`（查找 `externalCleanableSize > 0` 的外置缓存徽标位置）
2. **实现**：
   - 在外置缓存提示旁提供紧凑的「在 Finder 中定位」文字按钮（或让整行徽标可点击，hover 有明确提示）；
   - 点击时在后台通过 `FCPStructureRules.externalCacheRoot(for: library.url)` 解析目标目录（不阻塞主线程），存在时调用 `NSWorkspace.shared.activateFileViewerSelecting([cacheRoot])`。

---

### WP-5：CLI 多库工作目录批量模式 + 自动化测试纳管
**目标**：让 `fcp-library-scanner` 真正满足影视工作室/NAS 定时巡检与批量清理脚本需求，并纳入 `swift test` 永久防回归。

1. **目录级批量发现**（`Sources/fcp-library-scanner/ScannerCLI.swift`）：
   - 当 `scan` 或 `clean` 的 `--path`（或裸路径）指向**单个 `.fcpbundle`** 时：输出格式与退出码 **100% 保持现有向后兼容**。
   - 当 `--path` 指向**普通目录**（非 `.fcpbundle`）时：
     - 递归发现该目录下所有有效 `.fcpbundle`（复用 `LibraryDiscoveryRules` / 校验含 `CurrentVersion.flexolibrary`，遇 `.fcpbundle` 后立即 `skipDescendants()` 不进入包内部，不穿透符号链接）；
     - `scan --path <dir> [--format json]`：逐库只读扫描，JSON 模式输出结构化批量数组/汇总对象（含 `libraries`、`totalAllocatedSize`、`totalCleanableSize`、`failedPaths`）；
     - `clean --path <dir> [--keep-days N] [--dry-run | --force] [--json]`：默认 Dry-Run；`--force` 顺序逐库走完整 `CleanupEngine` 预检 + 指纹复核 + 移入废纸篓（单库失败不中断其余库，最终有任意失败退出码 `4`，全部预检失败退出码 `3`，无库可清退出码 `0`）。
2. **CLI 纳入自动化测试**：
   - 将 CLI 参数解析提取为纯函数/可测模块，或在 `Tests/FCPLibraryCleanerCoreTests/CLIBehaviorTests.swift` 中通过编译产物 / 参数解析测试覆盖：
     - `scan --path <lib> --format json`
     - `scan --path <parentDir> --format json`（多库聚合）
     - `clean --path <parentDir> --dry-run --json`（磁盘零改动）
     - `clean --path <lib> --keep-days 1`（深层子目录新渲染帧不被误删）
     - 缺参 `--path` / `--keep-days` / 未知 `--format` 统一退出码 `2`

---

### WP-6：零警告治理与超长文件收口（工程健康度）
**目标**：彻底消除编译警告，并完成 `Sources/` 全部文件 ≤ 800 行的架构达标。

1. **零警告清零**：
   - 修复 `Sources/FCPLibraryCleanerApp/LibrarySizeTrend.swift:71`：`let snapshot = all` 转为不可变值后再传入 `persistQueue.async`，消除 Swift 6 `SendableClosureCaptures` 警告；
   - 修复 `Tests/FCPLibraryCleanerCoreTests/SafetyBaselineTests.swift` 中多余的 `try?` / `try` 警告；
   - 运行 `swift test` 验证 **0 警告**。
2. **拆分两个超 800 行的遗留文件**：
   - `Sources/FCPLibraryCleanerApp/LibraryStore.swift`（当前 1,173 行）→ 拆分状态模型/筛选计算/偏好设置扩展（例如 `LibraryStore+Preferences.swift`、`LibraryStore+Filtering.swift`），保证每个文件 **≤ 800 行**；
   - `Sources/FCPLibraryCleanerApp/LibraryStore+Cleanup.swift`（当前 952 行）→ 按单库清理与批量清理或确认/执行阶段拆分为两个高内聚文件（例如 `LibraryStore+BatchCleanup.swift`），保证每个文件 **≤ 800 行**。
3. **同步文档与多语言**：
   - 新增的所有用户可见中文文案必须在 `Sources/FCPLibraryCleanerApp/Localizable.xcstrings` 中补齐完整英文翻译（确保 `LocalizationCatalogTests` 全绿）；
   - 更新根目录 `AGENTS.md`、`Sources/FCPLibraryCleanerCore/AGENTS.md`、`Sources/FCPLibraryCleanerApp/AGENTS.md`、`Tests/FCPLibraryCleanerAppTests/AGENTS.md` 与 `PROJECT_HANDOFF_ZH.md`（版本号升级为 `4.5.0 Build 450`）。

---

## 2. 交付前强制自检门禁（提交前必须逐条跑通）

接手 Agent 在汇报“开发完成”前，必须亲自执行并全部通过以下 8 项检查：

- [ ] **G1 全量测试 0 失败 0 警告**：`swift test` 全部通过，输出中无 `warning:`。
- [ ] **G2 行数检查 100% 达标**：`Sources/` 下无任何 `.swift` 文件超过 800 行。
- [ ] **G3 主线程安全检查**：新增的 `lsof`、Vault 统计/清退、外链枚举、外置缓存路径解析无一在 `@MainActor` 上同步执行。
- [ ] **G4 持久化闭环检查**：`purgeAllSnapshots` 与单条 `purge` 后，历史记录 `vaultID = nil` 均落盘 `persist()`。
- [ ] **G5 缓存模式切换验证**：切换 `lowValueCacheSplitEnabled` 后触发重扫且不命中旧模式 Live/Token 缓存。
- [ ] **G6 CLI 实测验证**：单库与多库目录 `scan` / `clean --dry-run` / `--keep-days` / 缺参退出码 2 全部通过。
- [ ] **G7 本地化与文档同步**：`Localizable.xcstrings` 无漏翻；四处 `AGENTS.md` 与文件清单完全一致（不得登记不存在的文件名）。
- [ ] **G8 最终打包对齐 HEAD**：先完成所有代码与文档提交，最后执行 `./release.sh 4.5.0 450` 生成 `Distribution/FCP-Cleaner-4.5.0-universal.dmg` 并清理 `Distribution/dmg-staging-*` 临时目录。

---

> **查收说明**：开发完成后直接通知审校 Agent，将逐行审阅 `git diff` 并按 G1–G8 门禁执行真机验证与纠错签收。
