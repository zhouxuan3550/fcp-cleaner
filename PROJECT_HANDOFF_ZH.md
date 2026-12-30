# FCP Cleaner 项目开发交接文档

> 本文档用于将项目交给其他 AI 编程工具、IDE Agent 或 macOS 开发人员继续维护。  
> 当前代码和本文档是权威依据；早期需求文档中的部分设想已经被后续产品决策替代。

## 1. 项目概况

| 项目 | 当前值 |
| --- | --- |
| 产品名称 | FCP Cleaner |
| 当前版本 | [5.5.1（Build 551）](https://github.com/zhouxuan3550/fcp-cleaner/releases/tag/v5.5.1) |
| 项目路径 | `/Users/macstudio/Documents/CodeX/FCP Cleaner` |
| 技术栈 | Swift 6、SwiftUI、AppKit、Swift Package Manager、XcodeGen |
| 最低系统 | 主程序 macOS 15.0；Workflow Extension 最低 macOS 15.6 |
| 当前架构 | universal2（arm64 + x86_64） |
| Bundle ID | `com.fcpcleaner.app` |
| 更新框架 | Sparkle exact 2.9.6（feed 已上线） |
| 最新安装包 | [FCP-Cleaner-5.5.1-universal.dmg](https://github.com/zhouxuan3550/fcp-cleaner/releases/download/v5.5.1/FCP-Cleaner-5.5.1-universal.dmg) |
| 自动测试 | 以 `swift test` 与 `python3 Scripts/ci_gates.py` 实测为准（1 项 FSEvents 单次立即回放时序测试按预期禁用） |

产品用途：扫描 Final Cut Pro 的 `.fcpbundle` 资源库，只清理能够明确确认、可由 FCP 重新生成的渲染文件、代理媒体和优化媒体，并将其移动到 macOS 废纸篓。

## 5.5.1 设置标签与键盘操作

- 顶部标签保留键盘焦点和左右键切页，仅关闭三个按钮的系统焦点框。选中页仍用下划线，Tab 移到其他标签时显示局部底色，空格或回车确认。复查时需截取前台活动窗口，单独用 NSView.cacheDisplay 会漏掉系统焦点框。已在中文深色和英文浅色的独立设置窗口验证。
- Xcode 26.0.1 在旧写法中报告独立任务捕获了调用方的 `FileManager`。快照创建现通过 `@concurrent` 在并发执行器上执行，移除不安全的局部别名与额外的独立任务。批次校验、还原和清退继续共用原有互斥锁。
- 发布后补充测试兼容修订。Xcode 26.0.1 已能编译并链接主程序，但 Swift 6.2 拒绝测试中的 `weak let`，新版编译器又对没有重赋值的 `weak var` 报警。扫描队列存活测试改用弱捕获闭包，保持断言不变。三个队列测试与本地全套测试均已通过。用 Xcode 26 运行测试请取此修订或后续源码，5.5.1 安装包和标签保持不变。
- 远端多套件同时运行时，三项 FSEvents 集成测试在建立订阅时收到 nil，本地并发与串行复测均通过。CI 使用 `swift test --no-parallel` 隔离各测试的临时文件活动，保留全部用例、用例内部的并发与原有断言。生产环境的回放失败回退策略不变。
- 5.5.1（551）通用 DMG 的 SHA-256 为 `eb027027b147e76d1c7a4444414086244d4548df59189c4103a4e9c18b0a29f0`。本地测试与原生双架构构建通过，安装包已只读挂载并检查签名。本版沿用 ad-hoc 签名，未经 Apple 公证。

## 5.5.0 原片核对

- 「总览 → 核对原片」检查全部未忽略的资源库。「资源库 → 明细 → 核对原片」只检查当前库。两处共用 MediaReviewSession，不依赖清理勾选或侧栏磁盘。旧的清理保护摘要每库最多保存 200 条断链，继续用于保护，明细导出已改称「导出摘要」。全量交接清单请使用核对窗口的 CSV。
- OriginalMediaReview 只在打开或主动操作时重新读取已识别的 Original Media 符号链接，不遍历目录链接。普通查找只索引指定目录的目标文件名，匹配区分大小写。只有另选原片目录后才分块读取常规原片和唯一同名候选。明确排除资源库包、缓存包和数据库。目录外依赖与内容一致可同时成立，不能据此推断工程已重连或可播放。
- 只校验交付根身份会漏掉索引后替换的子目录。ReviewIndexSnapshot 记录遍历目录和命中文件的身份、大小及时间，比对前和返回前复核。检查结果为完成时的快照，后续手动换文件需重新查找。卷挂载变化或库重扫后旧报告失效。临时授权不持久化，CSV 含完整路径。不得用同名、字节相同或查找结果解除代理保护。
- 回归命令为 `FCP_REVIEW_SCALE=1 swift test --filter 'OriginalMediaReviewTests|MediaReviewSessionTests'`，临时文件模拟 10,000 份交付文件、漏拷、同长错拷、目录替换及跨库断链。功能测试与真实 FCP 重新链接、物理热拔盘和整库交付是不同验收范围。见 [原片核对方案](ORIGINAL_MEDIA_REVIEW.md)。

- 5.5.0（550）通用 DMG 的 SHA-256 为 `3c3ce0cedba91f541d67d6c50345fdd7482a7671781b3bd9df45a76f8f5c3346`。应用使用 ad-hoc 签名，未公证。安装包附带命令行工具和扩展。核对入口在主程序内。

## 1.1 5.4.1 设置窗口

- 分为「扫描与提醒」「清理与恢复」「通用」。旧版外层滚动会带走分类，因此滚动容器放在导航下方。目录列表支持折叠已忽略项。清理和隔离舱说明按需查看，清空操作需单独确认。
- 保留原有偏好键与清理规则。使用隔离偏好验证分类切换、定时扫描、预警阈值、快照、保留期与外观。未对真实资源库执行清空操作。
- 通用 DMG 使用 ad-hoc 签名，未经 Apple 公证。SHA-256 为 `8d359ced5c4994526e121febf37e668ca7f71ee5e5348d955e10e0a3a314d770`。最低系统版本和扩展的共享 App Group 限制与 5.4.0 相同。后续发布时同步核对 README、gh-pages 首页和应用内更新源。

## 1.2 5.4.0 存储管理与剪辑保护

- **容量统计**　按缓存目录实际卷和目录身份建立清单。只读依赖包含原片链接、所在库和外部缓存。相同物理目录被多个库引用时阻断清理并去重。卷使用率取一致口径的已用量与总量，低空间提醒复用清单。历史统计最近 7 天移入废纸篓的字节数。卷可用空间变化包含同期其他写入，隔离舱、克隆与快照可能延迟空间回收。
- **目标与确认**　总览按十进制 GB 指定最终可用容量。推荐按目录重建代价、更新时间、体积和清理后增长排序，只预选非媒体缓存。估值完整时按区间下限累计，缺失时仅以候选大小规划，不能保证达到目标。选择冻结为资源库 ID 与目录 URL 的映射。预检、确认、活跃期筛选、重试必须只缩小范围。界面勾选绑定指纹。用户仍要明确确认。
- **保护边界**　按标准路径保存库与事件剪辑锁。原片不可达时保护相应事件的代理和优化媒体，审计不完整时扩大保护。重新检查原片和计划绑定的卷 UUID。App 保护用于 App 入口，命令行独立于用户界面锁，实际清理同样走 Core 原片检查。未识别的素材依赖无法推断，依赖视图不能作为拔盘许可。
- **界面**　多选默认显示已选清单，保留筛选外的勾选。预检行可直接重新授权、诊断磁盘、查看依赖、重扫或复查。原片依赖与只读缓存入口放在总览的依赖关系页。记录页保留完整趋势，概览只显示主要增长。启动与复扫可查看旧快照，但旧快照不能预检。
- **性能与恢复**　前台为剪辑、合成或转码应用时压低新扫描并发与指纹派发。扫描结果与 FSEvents 观察异步交接，按发生变化的库刷新。重连后先核对身份，身份无法确认时不恢复旧勾选。按库与类别保存最近增长及清理后汇总，口径变化时停止比较。增长并不证明是原文件被重新生成。
- **验证**　隔离 APFS 镜像设置 FCP_PURGE_TEST_VOLUME，可运行系统废纸篓往返和跨盘范围测试。专用跨盘测试要求挂载名以 FCPC54- 开头。FCP_REVIEW_SCREENSHOTS 指定已有的输出目录时，使用虚构数据渲染 SwiftUI 窗口。仍需实机验证 FCP 宿主、物理热插拔和授权签名。使用 xcodegen generate 后执行 Scripts/check_native_build.sh 构建验收副本。
- **5.4.0 发布**　验收镜像仅改文件名，SHA-256 为 `5c35c2a31ffc1df1fcf6c3b9fb9bc2b3b85adf773a2782986ab9cb367080e688`。包内应用采用 ad-hoc 签名，未经 Apple 公证。Sparkle 使用独立的 EdDSA 签名。构建 500、453、451 的增量包在本地还原后与原包逐文件核对。发布前需保留所有历史更新项，通过下载校验后再更新 gh-pages。下次发布时同步更新 README 与 gh-pages/index.html 的版本、链接及截图。publish.sh 仅在主页缺失时创建占位页。CI 曾默认使用 Swift 6.1，现先选择支持 SDK 26 的 Xcode 以满足 Package.swift 的 Swift 6.2 要求。
- **文件系统验证**　`Scripts/fs_matrix.sh` 的原卷标 `FCP-Matrix-ExFAT` 会导致镜像创建失败并跳过测试。缩短卷标后，APFS、HFS+ 和 ExFAT 三种镜像均识别出 3 个清理候选，原始媒体保持在原位。检查日志需区分 PASS 和 SKIP。

## 1.3 5.0.0 后的清理与恢复修订（随 5.4.0 发布）

- **预检与范围**　确认、重试和执行共用裁剪后的计划。指定 Event 不会带上其他 Event 或共享目录。过滤只改变可见列表，计数与体积按全部有效勾选计算。正在扫描或排队的库不可清理。占用和无法判断占用分别提示，两种都拦截。批量逐库列出原因和建议，只有用户确认后才处理通过的子集。
- **按轮次恢复**　同路径再生成的缓存不沿用上一轮完成状态。先将计划和卷身份写入事务日志，逐项移动后立即写回执。历史刷盘后只核销同一轮已完成的项目。写入失败暂停操作。取消、离线和部分失败的剩余项留在历史页，卷重连后再核实。旧日志缺卷身份时禁用直接重建，请重新扫描。任何重试都要重新确认和复核。
- **恢复边界**　普通还原复核库卷、缓存卷、废纸篓根和目录快照，独占改名。缺少身份的旧记录可在 Finder 中查看。清空废纸篓部分成功时保留整批克隆，仅允许还原未清空的项目。只有确认原卷在线、系统废纸篓可访问且原项目确已不存在才提示可释放，操作前再次确认。估算克隆大小与实际可用空间增量分开。
- **隔离舱**　按实际枚举的批次目录、卷 UUID、目录 inode 及清单复核。复制清单、同 ID 歧义、目录读取失败均跳过。每次原位还原后更新剩余清单，兼容旧版还原中途未更新清单的记录。无法验证的批次保留。临时父目录只按空目录移除。
- **持久化**　旧的异步登记可能在立即保存后覆盖新状态。防抖任务现在同步登记并绑定写入身份。日志读取或解码错误禁止覆盖原件。
- **验证边界**　已用独立临时样本验证 Event 选择、占用快照、断盘模拟、旧清单、历史失败和双库系统废纸篓往返。真实外置盘热拔插、突然断电、Final Cut Pro 实际占用及扩展在宿主内跨进程读取仍需实机验证。当前签名配置未声明两端共享 App Group，不能以共享临时文件的单测代替宿主验收。

安装 Workflow Extension SDK 后，可运行 `Scripts/check_native_build.sh "$(mktemp -d)"`。它生成独立的临时签名副本，核对主程序、扩展、CLI、最低系统和签名权限，不触碰 Distribution。CI 缺少该 SDK 时明确提示跳过。

### 5.5.0 发布后的构建兼容修订

GitHub Actions 的 Xcode 26.0.1 在隔离舱代码中找不到 `removefileat` 和 `REMOVEFILE_RECURSIVE`。部分 SDK 提供系统头文件但未导出 `Darwin.C.removefile`。缺少该子模块时，SwiftPM 和 Xcode 通过 `Config/CRemoveFile` 导入 SDK 自带的 `removefile.h`。保留原有目录描述符校验和相对路径调用。不要改用按绝对路径删除。Xcode 26 构建请使用此修订后的源码，已发布的 5.5.0 标签与 DMG 保持不变。

本机用 macOS 15.2 SDK 复现缺少声明。修订后用 15.2 和 27.3 SDK 分别编译、链接 arm64 与 x86_64 的最小调用样例。完整 Swift 测试和 APFS、HFS+、ExFAT 镜像检查通过，原有 FSEvents 时序用例仍按条件跳过。镜像验证不覆盖实盘断连。

## 2. 当前产品原则

以下规则优先级高于任何功能需求。

1. 只清理白名单中确认过的目录结构。
2. 无法 100% 确认的数据一律保留。
3. 常规清理必须使用 `FileManager.trashItem()`。永久删除仅限用户另行确认的本次废纸篓项目。隔离舱副本按保留期或明确确认单独清退。
4. 不删除原始媒体、外链媒体、数据库、Timeline、Event、Project 或元数据。
5. 分析文件目前只识别、统计和保护，不参与清理。
6. 清理前检查资源库占用、磁盘在线状态、只读状态和文件变化。
7. 执行移动前再次计算完整指纹，防止扫描后内容发生变化。
8. 单个资源库可清理空间低于固定的 200 MB 时自动跳过（沿革见第 4 节）。

禁止清理的典型内容：

- `CurrentVersion.flexolibrary`
- `CurrentVersion.fcpevent`
- `CurrentVersion.fcpproject`
- `Original Media`
- Event、Project、Timeline、Keyword、Role、Marker 数据
- Multicam、Compound Clip、Sync Clip 数据
- XML 和任何未知数据库
- 符号链接指向的原始媒体
- 结构无法确认的目录

## 3. 当前已实现功能

### 3.1 资源库发现与导入

- 自动使用 Spotlight 搜索本机 `.fcpbundle`。
- 设置一个或多个工作目录后，只递归扫描这些目录。
- 支持 `NSOpenPanel` 多选资源库。
- 支持拖放 `.fcpbundle`。
- 支持双击空白区域选择资源库。
- Finder 右键服务：`使用 FCP Cleaner 扫描`。
- 支持系统“打开方式”将资源库交给 FCP Cleaner。
- 使用安全作用域书签保存资源库和工作目录权限。

### 3.2 扫描与分类

当前允许清理的分类只有：

- Render Files / 渲染文件
- Proxy Media / 代理媒体
- Optimized Media / 优化媒体

当前精确白名单路径：

```text
Library.fcpbundle/
├── Shared Render Files
├── Shared Proxy Media
├── Shared Optimized Media
└── Event Name/
    ├── CurrentVersion.fcpevent
    ├── Render Files
    ├── Transcoded Media/Proxy Media
    ├── Transcoded Media/High Quality Media
    └── Optimized Media
```

只有包含 `CurrentVersion.fcpevent` 的目录才被视为有效 Event。

分析文件的以下位置会被识别，但始终受到保护：

```text
Event Name/Analysis Files
Event Name/Audio Analysis Files
```

### 3.3 外置缓存

- 只通过资源库根目录的 `.fcpcache` 符号链接定位外置缓存。
- `.fcpcache` 必须解析为资源库外部的真实目录。
- 只识别与已验证 Event 同名目录下的白名单路径。
- 不会因为目录名称中出现 `Render Files` 就进行清理。
- 清理前会再次验证 `.fcpcache` 指向没有改变。

### 3.4 增量扫描

- 扫描结果保存在用户缓存目录。
- 使用 Library 数据库快照和已确认生成目录指纹判断缓存是否仍然有效。
- 自动扫描和普通刷新优先复用有效缓存。
- 设置中提供“完整重新扫描”。
- 3.0.1 开始，文件指纹在扫描阶段写入 `CacheItem`，点击清理不再重新遍历大型目录。

### 3.5 批量选择和清理

- 支持资源库多选、全选和取消全选。
- 支持按磁盘切换资源库列表。
- 资源库按钮同时承担当前详情切换和批量选择。
- 批量按钮显示：`正在检查 x/y`、`正在清理 x/y`。
- 批量清理按资源库顺序执行，不并发移动同一外置盘的数据。
- 所有移动完成后才统一排队重新扫描，避免与清理争抢磁盘 I/O。

### 3.6 风险检测

确认前进行轻量预检：

- 资源库是否存在。
- 资源库和清理目录所在卷是否在线。
- 卷是否只读。
- 父目录是否可写。
- 资源库结构是否仍然匹配白名单。
- FCP 是否正在使用目标资源库。
- Library/Event 数据库是否发生变化。

预检拦截后保留具体错误，详情页显示对应处理方式。资源库或缓存变化、磁盘重连等情况提供完整重新扫描；FCP 占用、只读或权限问题在用户处理后可重新检查。已有清理记录不得盖住新的错误。侧栏“清理受阻”悬停显示具体原因。预检不参与最终删除授权，执行每项前仍须复核。

4.5.2 本地预检提示验收包：`Distribution/FCP-Cleaner-4.5.2-preflight-review-universal.dmg`（Build 454，ad-hoc 签名，未公证）。`swift test` 共 197 项通过（Core 101、App 96）；Debug 与 Release 构建成功。DMG 已通过校验和、只读挂载和包内签名检查，主程序与 Workflow 扩展均包含 arm64、x86_64，最低系统分别为 macOS 15.0、15.6。截图仅显示状态词，无法反推用户现场的具体拦截原因；真实资源库清理及 FCP 占用现场尚未验收。

执行每个清理项目之前：

- 再次检查磁盘和资源库状态。
- 再次检查 FCP 占用。
- 再次检查核心数据库。
- 重新计算完整目录指纹并和扫描结果比较。
- 只有全部通过才调用 `trashItem()`。

FCP 占用检测使用 `NSRunningApplication` 和 `/usr/sbin/lsof`，只阻止 FCP 当前实际打开的目标资源库，不会因为 FCP 打开其他 Library 就全部阻止。

### 3.7 其他功能

- 30、90、180 天未使用资源库筛选。
- 可调磁盘剩余空间预警，默认 100 GB。
- 每 15 分钟检查磁盘，低空间时最多每 6 小时触发一次增量扫描。
- 系统清理完成通知和低空间通知。
- 菜单栏显示可清理空间，提供打开、扫描、清理和退出。
- 清理历史最多保留 200 条。
- 历史记录支持在废纸篓中显示和恢复。
- 恢复前检测 FCP 占用、目标路径冲突和写入权限。
- 外置盘热插拔：挂载自动入队该卷资源库的增量扫描并重新发现工作目录；卸载保留记录与 lastKnownCleanableSize 兜底，卷诊断联动显示"磁盘已断开"。
- 忽略与稍后：单库"7 天内不再提醒"（ignoredUntil 随书签持久化）与目录级忽略集（UserDefaults `ignoredLibraryDirectories`，仅拦自动发现，手动添加不受限）；「已忽略」筛选与恢复入口；忽略状态绝不进入清理链路。
- 定时检查：关闭/每天/每周（`scheduledCheckFrequency`），到点自动发现 + 全库增量扫描，完成后仅发通知，绝不自动清理；错过后下次启动补跑，清理进行中退避 5 分钟重试。
- 空间趋势：每库每日一个体积采样（`librarySizeSamplesV1`，上限 90 点），详情页"周增长"徽标（基线窗口 6–14 天），列表突出周增长最快者。
- Shortcuts：三个只读 AppIntent（扫描工作目录 / 扫描资源库 / 查看可清理空间），无清理类意图；Shortcuts 发现依赖构建期元数据提取，见 QUICK_ACTION_EVALUATION.md §5。
- 清理事务中断恢复：确认的计划先落盘 `CleanupTransaction.json`，崩溃/断电后重启依据日志与清理历史差集重建待清计划，历史页提供"重建待清计划"入口，重建仍走完整预检 + 用户确认。
- 诊断包：菜单「导出诊断信息…」输出 zip（近 1h 应用日志 / 卷诊断全量 / 书签状态 / 最近失败原因 / 系统信息），主目录前缀统一脱敏。
- 中文深色紧凑界面。
- 应用图标使用用户提供的紫色三星扫帚图，页眉使用独立矢量清理标记。

## 4. 历史决策与已取消需求

其他开发工具不要按照早期文档重新实现以下内容：

- 不再提供 Safe、Standard、Maximum 多档模式。
- 当前只有一套“最大安全清理”标准。
- 不提供分类复选框，确认的三个分类全部参与清理（4.2 起确认弹窗内支持按 Event 勾选，只缩不放大）。
- 不清理 Analysis Files、Optical Flow、Stabilization、Thumbnail 或 Waveform。
- 不主动永久删除文件；4.2 起历史页提供**确认后的定向永久删除**，仅限本应用移入废纸篓且有身份快照的条目（快照校验 + 中断日志），默认链路仍是 `FileManager.trashItem()`。
- 不显示大量介绍性文案。
- 产品名称已经从 `FCP Library Cleaner` 改为 `FCP Cleaner`。
- 最小可清理门槛 2026-08 由 500 MB 下调至 200 MB（产品决策）。
- P4-1（卷挂载监听）、P4-3（定时检查）、P4-4（体积趋势）、P4-6（Shortcuts 意图）、P4-7（事务日志）、P4-8（诊断导出）为 4.1 轮编号，对应功能已全部落地，编号仅具历史意义。

如需扩大白名单，必须先取得真实 FCP 目录样本、增加精确结构规则、执行前校验和对应自动测试。禁止仅凭目录名称扩展清理范围。

## 5. 项目结构

```text
FCPLibraryCleaner/
├── Package.swift
├── Package.resolved
├── Assets/
│   ├── FCP-Cleaner-Icon-1024.png
│   ├── FCP-Cleaner-Icon-Full-1024.png
│   ├── FCP-Cleaner-Pen-Logo-Crop.png
│   ├── FCP-Cleaner.iconset/
│   └── FCP-Cleaner.icns
├── Sources/
│   ├── FCPLibraryCleanerCore/
│   ├── FCPLibraryCleanerApp/
│   └── fcp-library-scanner/
├── Tests/
│   ├── FCPLibraryCleanerCoreTests/
│   └── FCPLibraryCleanerAppTests/
├── Benchmarks/
└── Distribution/
    ├── FCP Cleaner.app/
    └── FCP-Cleaner-4.2.1-universal.dmg
```

`Sources/fcp-library-scanner/` 是独立 CLI（SPM target `fcp-library-scanner`）：支持单库或目录批量。`scan` 只读，`clean` 默认预演，仅显式 `--force` 才执行。空路径、空 Event 及 `--force` 与 `--dry-run` 同传均退出 2。`--low-value-only` 仅选波形与缩略图，`--keep-days` 跳过时间未知项。CLI 不写 App 历史、不自动清退隔离舱。执行报告的 `vaultID` 和 `vaultEstimatedBytes` 对应批次与估算大小，`freedBytes` 仅代表移入废纸篓的大小。Release 包含 `Contents/Helpers/fcp-cleaner`。`Benchmarks/ScannerBenchmark.swift` 是 4.2 轮的一次性性能基准脚本（不在任何构建目标内，需手工编译），`Benchmarks/RESULTS.md` 保留其三盘实测数据与限制说明。

### 5.1 Core 模块

| 文件 | 作用 |
| --- | --- |
| `Models.swift` | 扫描结果、缓存分类、错误和快照模型 |
| `FCPStructureRules.swift` | 内部和外置缓存的精确白名单规则 |
| `CacheClassifier.swift` | 根据规则定位候选目录 |
| `LibraryScanner.swift` | 只读扫描、体积统计、指纹和进度 |
| `CleanupPlan.swift` | 从扫描结果生成不可变清理计划 |
| `CleanupEngine.swift` | 预检、最终复核和移入废纸篓 |
| `LibraryUseDetector.swift` | 使用 `lsof` 检查目标资源库占用 |
| `LibraryInspector.swift` | 生成安全检查目录树 |
| `ScanControl.swift` | 扫描取消控制 |
| `OriginalMediaLinkAudit.swift` | 只读审计 Original Media 库外符号链接（不穿透、不入计划） |
| `VaultManager.swift` / `VaultStorage.swift` | APFS clonefile 隔离舱：批次克隆/原位还原/过期清退/汇总与一键清退 |

### 5.2 App 模块

| 文件 | 作用 |
| --- | --- |
| `FCPLibraryCleanerApp.swift` | SwiftUI App、菜单命令和菜单栏入口 |
| `ContentView.swift` | 主界面骨架、完成通知浮层与拖放 |
| `ViewsSidebar.swift` | 侧栏列表、筛选、批量操作条（MainWorkspace） |
| `ViewsLibraryDetail.swift` | 详情面板：指标卡、趋势图、清理操作卡 |
| `ViewsConfirmationSheets.swift` | 清理确认/批量确认/完成摘要弹窗 |
| `ViewsSettingsAndHistory.swift` | 设置窗口，分组显示扫描与提醒、清理与恢复、通用 |
| `ViewsHeader.swift` | 顶栏（品牌、Finder、历史、设置、自动扫描） |
| `DesignTokens.swift` | AppColor/AppFont/LayoutMetrics/FormatHelpers 设计令牌 |
| `APFSSnapshotGuard.swift` | 清理前 APFS 本地快照（内置卷，可关） |
| `DashboardView.swift` | 总览仪表盘：汇总、卷压力、Top 3 推荐 |
| `LibraryStore.swift` | 存储属性、初始化（书签恢复）与自动发现入口（主体拆入下列扩展） |
| `LibraryStoreModels.swift` | 资源库记录、清理通知（含 undoHistoryEntryID）等状态模型 |
| `LibraryStore+Filtering.swift` | 筛选/排序枚举、派生列表与批量选择状态 |
| `LibraryStore+Preferences.swift` | 外观模式、计划类别集合与低价值拆分模式切换重扫 |
| `LibraryStore+BatchCleanup.swift` | 批量清理请求、确认与逐库执行 |
| `LibraryStore+Discovery.swift` | 发现：Spotlight / 工作目录 / 手动添加与候选校验 |
| `LibraryStore+Scanning.swift` | 扫描队列执行与缓存复用 |
| `LibraryStore+Cleanup.swift` | 清理请求、中断恢复、预检、执行与通知原位还原 |
| `LibraryStore+LiveCache.swift` | FSEvents 实时失效、低空间监控、定时检查、卷热插拔 |
| `LibraryStore+Orphans.swift` | 忽略/稍后、孤儿缓存清理、诊断导出、存档 |
| `ScanResultCache.swift` | 增量扫描结果缓存（schema v5） |
| `LibraryScanQueue.swift` | 扫描队列（最多 3 并发、优先选中库） |
| `CleanupCoordinator.swift` | 预检、执行、逐项回执和历史提交 |
| `HistoryVaultAccess.swift` / `TrashRestoreService.swift` | 核验克隆批次、原卷、废纸篓与恢复目标 |
| `FSEventsCheckpoint.swift` / `FSEventsLiveLease.swift` / `FSEventsHistoryProbe.swift` | FSEvents 检查点、实时租约与历史重放 |
| `TrashPurgeService.swift` / `TrashPurgeJournal.swift` | 历史页定向永久删除与中断日志（红线内） |
| `OrphanCacheDiscovery.swift` | 疑似孤立缓存的只读发现与测体积 |
| `SecurityScopedBookmarkManager.swift` | 权限书签和最近资源库 |
| `CleanupHistoryStore.swift` | 清理历史、废纸篓定位、恢复与隔离舱关联（vaultID 置 nil 必须落盘） |
| `NotificationController.swift` | 系统通知（含定时检查完成通知） |
| `FinderServiceProvider.swift` | Finder 服务和系统打开文件处理 |
| `UpdateController.swift` | Sparkle 更新入口 |
| `VolumeMountMonitor.swift` | 外置卷挂载/卸载监听（P4-1） |
| `ScheduledCheckController.swift` | 日/周定时检查循环（P4-3） |
| `LibrarySizeTrend.swift` | 每日体积采样与周增长计算（P4-4） |
| `CleanupTransactionJournal.swift` | 清理事务日志与中断恢复摘要（P4-7） |
| `DiagnosticsExporter.swift` | 诊断包收集、脱敏与打包（P4-8） |
| `AppIntents.swift` | Shortcuts 三个只读意图（P4-6） |

## 6. 核心数据流

```text
发现/选择 .fcpbundle
        ↓
LibraryStore 加入扫描队列（最多 3 个并发）
        ↓
ScanResultCache 检查 LibraryChangeToken
        ↓
缓存有效：复用结果
缓存无效：LibraryScanner 完整扫描
        ↓
CacheItem 保存体积、规则、存储位置和 FileFingerprint
        ↓
用户单选或多选，点击清理
        ↓
CleanupPlan 直接复用扫描指纹，不重新遍历目录
        ↓
CleanupEngine 轻量预检
        ↓
用户确认移入废纸篓
        ↓
每个条目执行最终完整指纹验证
        ↓
FileManager.trashItem()
        ↓
保存历史、通知、批量结束后重新扫描
```

## 7. 关键模型约束

### `CacheItem`

必须包含：

- URL
- 分类
- 分配大小和逻辑大小
- 检测置信度
- 规则 ID
- `.library` 或 `.external` 存储类型
- 扫描时计算的 `FileFingerprint`

### `FileFingerprint`

当前由以下数据组成：

- 分配大小
- 逻辑大小
- 文件条目数量
- 路径、大小、修改时间和 inode 的稳定签名

它不是密码学哈希，目标是判断同一清理计划中的目录是否发生变化。

### `CleanupPlan`

- 必须由已完成的 `LibraryScanResult` 创建。
- 只能包含 `.confirmed` 且位于白名单分类中的条目。
- 计划创建不得重新遍历大型目录。
- 重试计划只能保留没有成功移入废纸篓的条目。

## 8. 状态和持久化

| 数据 | 存储位置 |
| --- | --- |
| 最近资源库书签 | `UserDefaults`：`recentLibraryBookmarks` |
| 工作目录书签 | `UserDefaults`：`workDirectoryBookmarks` |
| 通知开关 | `UserDefaults`：`notificationsEnabled` |
| 磁盘预警阈值 | `UserDefaults`：`lowSpaceWarningGB` |
| 扫描缓存 | `~/Library/Caches/com.fcpcleaner.app/ScanResults/` |
| 清理历史 | `~/Library/Application Support/com.fcpcleaner.app/CleanupHistory.json` |
| 清理事务日志 | `~/Library/Application Support/com.fcpcleaner.app/CleanupTransaction.json`（按已提交的移动回执缩小，全部完成或明确忽略后清除） |
| 目录级忽略集 | UserDefaults：`ignoredLibraryDirectories` |
| 定时检查 | UserDefaults：`scheduledCheckFrequency` / `scheduledCheckLastRun` |
| 体积采样 | UserDefaults：`librarySizeSamplesV1`（每库每日一点，路径哈希作键） |
| 定时吞吐预估 | UserDefaults：`cleanupThroughputIndexV2` |

修改 `CacheItem`、`LibraryScanResult` 或指纹结构后，旧扫描缓存可能无法解码。当前策略是缓存失效后自动完整重扫，不迁移危险的旧结构。

## 9. UI 和交互要求

- 所有用户界面使用简体中文，产品名除外。
- 保持深色、紧凑、低文字密度。
- 设置窗口的旧版外层滚动会带走导航。由 `AppSettings` 固定顶部分类，仅滚动当前页。清理选项与隔离舱说明收进问号，永久清空仍需单独确认。切换缓存拆分会重扫和清除批量勾选，预检或清理时禁用该开关。
- 不增加大段功能介绍和营销文案。
- 主流程按钮必须有明确状态，不能表现为无响应。
- 批量准备显示 `正在检查 x/y`。
- 批量执行显示 `正在清理 x/y`。
- 错误通知必须显示第一条真实 `localizedDescription`，不能只显示“1 项失败”。
- 已清理并低于 200 MB 的资源库应从“待清理”列表移除。
- 磁盘摘要按钮必须可以切换，并保持其他磁盘按钮可见。
- 应用图标不得重新生成或替换用户提供的图案。

## 10. 构建和测试

### 开发构建

```bash
cd "/Users/macstudio/Documents/CodeX/FCP Cleaner"
swift build
```

### 运行测试

```bash
swift test
```

5.5.1 构建时 Swift Testing 的 Core 和 App 两组分别报告 148 和 205 项，均无失败。其中 1 项 FSEvents 时序测试按预期跳过。

测试重点包括：

- 只识别确认过的 Event 路径。
- 永不跟随 Original Media 外链。
- 外置 `.fcpcache` 只识别有效 Event。
- 外置链接变化会使清理失败。
- 扫描后候选目录或数据库变化会被阻止。
- FCP 使用其他资源库不会阻止目标清理。
- FCP 在预检后打开目标资源库会停止清理。
- 离线资源库返回明确错误。
- 清理计划直接复用扫描阶段指纹。
- 成功移动后能够获得真实废纸篓路径。

### 发布构建

```bash
./release.sh <版本号> <构建号>
```

发布脚本通过 XcodeGen 生成 `FCPLibraryCleaner.xcodeproj`，再用 Xcode 构建完整 universal2 App：

1. 运行 108 项 Swift 测试。
2. 构建 arm64 + x86_64 主程序和 Workflow Extension。
3. 验证 `.appex` 与 `Metadata.appintents` 已嵌入。
4. 按嵌套组件、扩展、主 App 的顺序签名并保留扩展 entitlements。
5. 创建带 Applications 软链接的 DMG。
6. 生成 Sparkle appcast。

本地调试构建：

```bash
xcodegen generate --spec project.yml
xcodebuild -project FCPLibraryCleaner.xcodeproj -scheme FCP-Cleaner build
```

版本通过 `release.sh` 参数传入 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`，不再修改源码 plist。

## 11. Sparkle 状态

- App 已配置 `SUFeedURL = https://zhouxuan3550.github.io/fcp-cleaner/appcast.xml`，该地址已可访问并含 EdDSA 签名条目。
- 更新分发走 GitHub Releases（仓库 `zhouxuan3550/fcp-cleaner`），appcast.xml 部署在该仓库的 `gh-pages` 分支根目录。
- 私钥由 Sparkle 工具存储在本机钥匙串中，不要把私钥写入代码或文档。
- 发布新版本时：`release.sh` 构建 DMG → 创建同名 Git tag 与 GitHub Release 并挂载 DMG → 用 `generate_appcast --download-url-prefix https://github.com/zhouxuan3550/fcp-cleaner/releases/download/v<版本>/` 生成条目 → 合入 gh-pages 的 appcast.xml 推送。

## 12. 当前限制和技术债务

1. 当前使用 ad-hoc 签名，没有 Apple Developer ID 公证。
2. Xcode 工程由 `project.yml` 和 XcodeGen 生成，修改 Target 配置后必须同步修改 `project.yml`，不要只改生成的 pbxproj。
3. 没有完整 SwiftUI 自动化测试，现有测试主要覆盖 Core 安全逻辑，App 层状态机测试待 `LibraryStore` 抽取后补充。
4. Finder 功能使用 macOS Services，不是独立 Finder Sync Extension。
5. FCP 没有公开的单资源库锁 API，占用检测依赖 `lsof`。
6. 外置缓存结构目前只支持 `.fcpcache` 明确链接，不猜测其他目录。
7. Library 总大小只表示资源库包自身大小，外置缓存会单独计入可清理空间。
8. 大型资源库完整扫描和最终指纹复核仍然需要遍历文件元数据，这是安全要求，不能简单移除。
9. 项目已是独立 Git 仓库，远程为 `github.com/zhouxuan3550/fcp-cleaner`；历史构建产物仅本地保留于 `Distribution/archive/`。
10. Workflow Extension 依赖 Final Cut Pro 提供的公开 `ProExtension.framework` 运行时；扩展只识别当前 `.fcpbundle` 并打开主程序，清理仍由主程序执行完整预检。

## 13. 发布验收清单

每次交付前必须完成：

- [ ] `swift test` 全部通过。
- [ ] 单选清理确认框正常出现。
- [ ] 多选和全选后，批量确认框正常出现。
- [ ] 批量准备和执行显示进度。
- [ ] FCP 打开目标资源库时清理被阻止并显示具体原因。
- [ ] FCP 只打开其他资源库时不误阻止。
- [ ] 外置盘在线、可写和废纸篓移动正常。
- [ ] 磁盘切换后列表可点击。
- [ ] 清理历史和恢复入口正常。
- [ ] Finder 服务已注册。
- [ ] 菜单栏入口存在。
- [ ] App 版本号和 Build 号正确。
- [ ] Sparkle Framework 存在且 rpath 正确。
- [ ] `codesign --verify --deep --strict` 通过。
- [ ] DMG 能以只读方式挂载。
- [ ] 包内可执行文件为预期架构。

## 14. 给其他 AI 编程工具的启动提示词

可以将下面内容连同本文件一起提供给其他开发工具：

```text
你正在维护一个原生 macOS SwiftUI 应用 FCP Cleaner。

项目路径：/Users/macstudio/Documents/CodeX/FCP Cleaner

开始工作前请完整阅读 PROJECT_HANDOFF_ZH.md，并检查当前源码，不要仅依据早期需求文档开发。

最高优先级是数据安全：只允许清理 FCPStructureRules 中精确白名单匹配、confidence 为 confirmed 的 Render Files、Proxy Media 和 Optimized Media。禁止删除 Original Media、数据库、分析文件和未知结构。所有清理必须使用 FileManager.trashItem()，并在执行前检查 FCP 占用、磁盘状态、数据库快照和完整文件指纹。

当前 UI 必须保持简体中文、深色、紧凑，不要增加大量说明文字。应用图标必须继续使用 Assets 中用户提供的紫色三星扫帚图。

修改前先运行 swift test。完成后补充对应测试，确保全部测试通过，再构建 App 和 DMG。不要触碰工作区同级其他项目的无关文件。
```

## 15. 建议的后续工程化工作

按优先级建议：

1. 配置 Developer ID、Hardened Runtime 和 Apple Notarization。
2. 增加 LibraryStore 和 SwiftUI 批量清理 UI 自动化测试。
3. 增加真实外置 APFS、HFS+、ExFAT 卷的集成测试矩阵。
4. 在 Intel macOS 26 真机验证 universal2 安装包。

## 16. 4.2 开发中的安全边界

- `PROC_PIDLISTFDS` 只覆盖文件描述符；进程内占用检测还检查当前/根目录及内存映射，并校验进程身份。任一检查不完整或无法确认时回退 `lsof`，两者均失败则按占用处理。已对本机运行中的 Final Cut Pro 做只读验证，确认能识别其打开的资源库；未对真实项目执行清理。
- 扫描缓存新写入二进制 plist，并检查格式版本；v5 会令旧缓存重扫一次以取得空间估算，复用前仍需要校验完整变更令牌。
- 清理执行时，资源库存储和核心数据库快照最多每秒复核一次；每个条目仍独立检查占用、所在卷和完整指纹。节流只在两项检查都成功后更新计时。
- 扫描中按已完成的缓存目录显示分类体积。`ScanPartialResults` 仅供显示，不能用于构建清理计划；旧扫描、取消扫描及乱序回调会被丢弃。
- 旧历史记录没有废纸篓文件身份信息，不能仅凭记录路径安全地永久删除；新记录的定向永久删除已验证确认界面及隔离临时样本，未对真实项目执行永久删除。
- FSEvents 快速路径必须涵盖库本身和所有外置缓存所在卷，并处理扫描期间的事件、历史丢失与卷替换；无法证明完整性时回退指纹验证。
- `FSEventsCheckpoint` 在扫描前记录库和外置缓存的日志 UUID、inode、卷内相对路径及事件 ID，并拒绝网络卷、ExFAT 和失效缓存链接；自指向库的合法内部链接由库根目录覆盖。持久缓存包含可选检查点；历史回放无法验证时回退完整指纹，旧缓存经完整校验后升级。
- 隔离实测中，刚写入的文件可能在 `HistoryDone` 和 `FSEventStreamFlushSync` 之后才收到通知，因此复用缓存时保持所有根目录的事件流持续监听：迟到事件会使显示结果失效并排队完整重扫。单次回放的即时可见性测试仍禁用，另有实时事件与紧接写入的测试；事件送达之前界面可能短暂显示旧结果，清理前每项完整指纹复核仍是最终安全边界。内置卷加外置 SSD 的两根监听已通过临时样本检查，长期监听及 UI 行为仍需验证。
- 批量遍历使用 `getattrlistbulk` 和 `openat`，按目录身份拒绝遍历中替换，符号链接不跟随；不支持的属性回退 Foundation。Foundation 的 `fileAllocatedSize` 对应数据分支分配大小，不能直接替换为包含资源分支的 `ATTR_FILE_ALLOCSIZE`；遍历器同时读取两者。指纹哈希沿用原路径和元数据语义；三种磁盘的隔离样本测量及限制见 `Benchmarks/RESULTS.md`。
- APFS 独占空间估算在扫描指纹的同一轮遍历读取 `ATTR_CMNEXT_PRIVATESIZE` 和硬链接数量；硬链接的下限按零计算，缺少属性或非 APFS 时返回未知。界面显示的范围针对永久删除，不代表移入废纸篓后磁盘已释放；永久删除后记录卷可用空间变化，该变化包含其他磁盘活动，不能当作精确归因。
- 清理时在移入废纸篓前后采集目录树身份快照并比较；快照涵盖目录、文件、符号链接及其身份和时间戳，不跨挂载点；不匹配或读取失败时只保留普通废纸篓记录，旧记录没有可信快照。快照批量读取支持的元数据，不支持时回退逐项读取，并已与参考实现及外置盘样本对照。历史页提供确认后的定向永久删除：校验系统废纸篓位置和快照后，同目录独占改名并再次校验；单项日志及跨进程锁用于中断恢复，原名被占用则保存新位置。空间读数是操作期间卷可用空间变化，可能受其他程序影响，不是精确归因。真实项目清理、异常断电和多进程交互仍未实测。
- 扫描遍历按物理设备共享并发额度：网络、机械和未知设备保守串行，内置盘和 SSD 保持原有并发；外置缓存使用自身所在卷的额度。挂载点和文件系统标识用于缓存设备分类，避免逐目录反复查询设备；移除资源库时也会取消等待中的遍历及增量校验。已在本机外置 SSD 和 LaCie 机械阵列做只读分类检查；尚需网络卷与真实扫描性能验证。
- 工作目录发现阶段同时识别符合 FCP 缓存命名结构的目录，排除已知资源库链接引用后，在设置中只读列为“疑似孤立缓存”；显示的大小是识别出的缓存子目录之和，并非整个文件夹大小，也不能证明其他目录中的资源库没有引用。大小统计共用每卷并发额度。此功能不参与清理，需要真实项目样本和界面验证。
- 永久删除的中断日志记录卷 UUID；重启或挂载通知会尝试恢复，磁盘离线或同路径换盘时保留日志等待原卷。日志仍需并发进程和异常断电条件的进一步审查。
- 百度网盘同步可能在源码目录短暂产生隐藏的 `*.baiduyun.uploading.cfg`；XcodeGen 源目录配置显式排除这类文件，避免误当资源后在构建时因文件消失失败。
- 扫描请求队列已抽到 `LibraryScanQueue`，单库与批量清理共用 `CleanupCoordinator`。隔离界面检查覆盖资源库载入、清理确认、疑似缓存列表和历史记录二次确认；没有对真实项目执行清理或永久删除。

## 17. 扫描结果界面交互

- 详情页的清理按钮和可清理合计固定在滚动区底部；批量选择时隐藏单库操作栏，避免覆盖批量操作条。按钮继续调用 `LibraryStore.requestClean`，保留完整预检和确认弹窗。
- “最大安全清理”按体积从大到小展示各类候选目录。每类默认展示前 10 项，可展开全部；展开其他类时恢复默认数量。
- 侧栏扫描行在已知 `ScanPartialResults` 总目录数后显示完成比例；未知总量时只显示等待轨道。该进度仅供展示，不参与清理计划。
- 显式的 `snappy` 与侧栏悬停动画尊重系统“减少动态效果”。新增文案在 `Localizable.xcstrings` 中提供英文翻译。
- 点击侧栏资源库后，列表获得键盘焦点，可用方向键逐库移动；⌘1–4 切换四个筛选，⌘N 切换当前库的批量勾选。搜索输入期间，方向键由输入框处理。并列大小按路径排序，避免界面顺序在刷新后变化。
- Event 行可启动原有单库预检，并在确认弹窗中只预勾选同名 Event 的候选目录；共享目录和“其他 Event”汇总行不直接触发清理。确认前用户仍可调整勾选，执行阶段照旧逐项复核。
- 清理完成通知顺序展示，单库执行按钮显示逐项进度。占用图例悬停显示精确字节；空间估算与清理门槛保持原语义。
- 浅色空类目行不再整体降低透明度；英文长 Event 名称使用弹性标签宽度，确认弹窗缩短英文计数并提高未选项数字对比度。已用隔离的临时资源库检查浅色英文主界面、设置、空历史、固定操作栏、Event 预选确认、方向键和搜索焦点。最小窗口宽度仍待单独验收。
- 4.3.1 将设置迁至系统设置窗口，历史迁至独立窗口；主详情用概览、明细、记录三段显示，记录段按资源库路径匹配历史，恢复与清空操作仍在全局历史窗口。已用隔离资源库和模拟历史记录检查中文深色主界面、三段切换、两条单库记录、设置及有数据的历史窗口；未在真实资源库执行清理或永久删除。
- 4.3.1 本地验收包：`swift test` 通过（73 个测试、21 个测试套件）；Release universal2 构建成功。`Distribution/FCP-Cleaner-4.3.1-review-universal.dmg` 已通过 `hdiutil verify`、只读挂载及包内 `codesign --verify --deep --strict`；主程序与 Workflow 扩展均为 arm64 + x86_64，最低系统分别为 macOS 15.0 与 15.6。SHA-256：`7aa6b25ac2744262ba1efbc8db2bbd39e535f1057e0ac31733d5a46ee90ddd07`。此包使用 ad-hoc 签名，未公证，也未发布到 GitHub。
- 4.5.0（Build 450）按 DEV_SPEC_v4.5.md 完成六个工作包：WP-1 隔离舱闭环（Core 只读汇总 `VaultSummary`/`summary(in:)`/`purgeAllSnapshots(in:)`；设置页批次汇总行与「立即释放全部隔离舱」确认清退；清理完成通知「原位还原」按钮，成功后自动重扫；通知类别摘要改用 displayCases）；WP-2 低价值拆分开关真正生效（切换时清空批量勾选并对已扫描库强制重扫，清理/预检期间延迟）；WP-3 Original Media 库外链接原片只读审计（`OriginalMediaLinkAudit`，不穿透符号链接、不入清理计划；确认弹窗与详情操作区仅在存在库外链接时显示柔和提示）；WP-4 外置缓存徽章「在 Finder 中定位」（后台解析缓存根）；WP-5 CLI 目录批量（`--path` 指向目录时递归发现全部合法 `.fcpbundle`，批量 scan/clean JSON 报告，单库行为 100% 向后兼容，退出码 0/1/2/3/4）；WP-6 工程收口（LibraryStore 按职责拆分至 ≤800 行、LibrarySizeTrend Sendable 修正、全部新增文案英文翻译、四份 AGENTS.md 与本文档同步）。`swift test` 192 项通过（Core 100 + App 92）、零警告；新增 CLIBehaviorTests 以真实进程验证 CLI 行为。
