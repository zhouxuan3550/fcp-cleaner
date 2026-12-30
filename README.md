<p align="center">
  <img src="./Assets/readme/hero.svg" width="100%" alt="FCP Cleaner 按磁盘整理 Final Cut Pro 可重建缓存，交付前只读核对外链原片与副本">
</p>

<p align="center">
  <a href="https://github.com/zhouxuan3550/fcp-cleaner/releases/download/v5.5.1/FCP-Cleaner-5.5.1-universal.dmg"><strong>下载 5.5.1 DMG</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/zhouxuan3550/fcp-cleaner/releases/tag/v5.5.1">版本说明</a>
  &nbsp;·&nbsp;
  <a href="#原片核对">原片核对</a>
  &nbsp;·&nbsp;
  <a href="#按盘腾空间">按盘腾空间</a>
  &nbsp;·&nbsp;
  <a href="#安装">安装</a>
  &nbsp;·&nbsp;
  <a href="#安全边界">安全边界</a>
  &nbsp;·&nbsp;
  <a href="https://space.bilibili.com/14118553">调色师手册</a>
</p>

**FCP Cleaner** 是一款原生 macOS 应用，帮你按磁盘整理 Final Cut Pro 缓存，保护正在剪辑的项目。交付前，还能核对外链原片和交付盘上的副本。

支持 macOS 15.0 及以上版本，兼容 Apple Silicon 和 Intel。安装与使用须先取得[书面授权](LICENSE)。

**5.5.1 更新**　点击设置标签时，当前页只显示紫色下划线。用 Tab 移动焦点后，按空格或回车即可打开对应页面。

## 原片核对

原工作盘还连着时，项目能正常播放，交付盘却可能少了文件。在「总览 → 核对原片」检查所有未忽略的资源库，或从单个库的「明细」进入。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./Assets/readme/originals-dark.png">
  <img width="100%" alt="原片核对示例，海边日落有两份同名副本，海岸线的副本与原片内容不同" src="./Assets/readme/originals-light.png">
</picture>

*示例使用模拟素材。「海边日落」有两个同名文件，需人工核对。「海岸线」的文件名和大小相同，比对后发现内容不同。*

1. **查找副本**　选交付目录，按链接目标的文件名查找，区分大小写。重名时可逐个在 Finder 中定位。
2. **比对内容**　再选原片目录，逐字节比对在线原片与唯一同名副本。即使内容一致，「目录外」仍会列出指向交付目录以外的链接。
3. **导出交接清单**　「导出全部 CSV」保留全部记录和完整路径，不受筛选或旧版断链摘要 200 条上限影响。

核对只查看已识别的 `Original Media` 符号链接。它不会修改资源库或解除清理保护。需要重新链接时，请在 Final Cut Pro 中完成。

## 按盘腾空间

剪辑盘还剩 **20 GB**，希望剪辑前有 **100 GB** 可用？在「总览 → 按盘腾空间」选中这块盘，把「目标可用」填成 **100**。应用会按 **80 GB** 的缺口推荐缓存组合，即使资源库放在另一块盘上，也能找到这块盘上的缓存。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./Assets/readme/storage-dark.png">
  <img width="100%" alt="按盘腾空间示例，三组渲染缓存可选，剪辑中的 24 GB 代理媒体已锁定" src="./Assets/readme/storage-light.png">
</picture>

*示例使用模拟数据。批量清理前可在[已选清单](Assets/readme/selection.png)核对所有勾选。*

1. 点「推荐组合」，查看建议清理的目录。代理和优化媒体需要手动勾选。
2. 点「检查所选」，按库查看结果。遇到阻碍时，按提示重新授权、检查磁盘或重新扫描。
3. 核对资源库、Event 和目录后再确认。批量操作时，可以只确认通过检查的项目。

**移入废纸篓后，文件仍占用磁盘空间。** 清空对应项目后，APFS 克隆和快照仍可能保留部分数据。总览分别显示近期移入废纸篓的大小和磁盘可用空间，推荐值仅供估算。

<details>
<summary>设置与提醒</summary>

选中顶部标签后，按 ← 或 → 直接切页。用 Tab 移动焦点时，淡紫色底纹标出即将打开的标签，原页面保持不变。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./Assets/readme/settings-general-dark.png">
  <img width="100%" alt="FCP Cleaner 5.5.1 设置窗口，紫色下划线标出当前的通用页" src="./Assets/readme/settings-general-light.png">
</picture>

- **扫描与提醒**　添加工作目录、恢复已忽略的目录，设置扫描频率、低空间预警和系统通知。
- **清理与恢复**　单独列出波形和缩略图、设置 APFS 快照与隔离舱保留期。点「？」查看说明，清空隔离舱仍需单独确认。
- **通用**　切换外观、复制命令行工具安装命令、查看版本并检查更新。

</details>

## 剪辑与归档

| 需要做什么 | 在哪里操作 |
| --- | --- |
| 保留正在剪的项目 | 锁定资源库或 Event。它仍参与扫描，App 会在全选、重试和执行时排除受保护项目。 |
| 查明外置盘上有哪些素材 | 在「总览 → 依赖关系」查看已识别的原片链接、资源库和外置缓存。疑似孤立缓存只供查看。 |
| 批量处理多个资源库 | 切换筛选后打开「已选清单」，核对筛选外的勾选和受阻项目。 |
| 找到反复增长的缓存 | 在资源库概览查看增长较快的 Event 和类别，到「记录」查看完整趋势。 |
| 找回误选的缓存 | 在清理历史中定位项目。原卷在线且文件身份校验通过时，可尝试原位还原。 |

## 安全边界

- 自动扫描只负责发现和分析。应用仅在你确认后移动符合规则的目录，保留原始媒体、分析文件、数据库和未知目录。
- 检测到原片链接失效时，保护相关代理和优化媒体。多个库共用的缓存只统计一次，归属不明的目录不会进入清理计划。
- 移动前复核占用状态、磁盘身份、写入权限、数据库和文件指纹。无法确认时跳过相关项目。中断或重连后，未完成的清理需重新确认。
- 历史中的永久删除仅针对对应批次中可核实的废纸篓项目，需要再次确认，操作不可撤销。

## 安装

1. 获得授权后下载 [FCP Cleaner 5.5.1 通用安装包](https://github.com/zhouxuan3550/fcp-cleaner/releases/download/v5.5.1/FCP-Cleaner-5.5.1-universal.dmg)，打开 DMG，把应用拖入「应用程序」。
2. 在「设置」添加工作目录，或直接添加一个 `.fcpbundle` 资源库。首次操作建议先检查清单。
3. 如需在 Final Cut Pro 内使用 Workflow Extension，扩展要求 macOS 15.6 及以上版本。主程序可以独立使用。

> 当前版本采用 ad-hoc 签名，未经 Apple 公证。macOS 可能阻止首次启动。可在[版本说明](https://github.com/zhouxuan3550/fcp-cleaner/releases/tag/v5.5.1)中核对 SHA-256。此签名配置未启用共享 App Group，扩展中的跨进程摘要尚未在 FCP 内验证。

<details>
<summary>English · FCP Cleaner 5.5.1</summary>

FCP Cleaner scans Final Cut Pro libraries and groups caches by the drive that stores them. Set a target for free space, review the suggested render files, and confirm which folders to move to the Trash. Select proxy and optimized media manually. You can protect a library or an Event while editing.

**Settings in 5.5.1**　A purple underline marks the current tab. Use the arrow keys to switch tabs, or press Tab to move focus and Space or Return to open the focused tab.

Open **Review Originals** from the dashboard or a library’s details. Choose the delivery folder to find copies by exact, case-sensitive filename. Choose the originals folder to compare online originals with unique matches byte by byte. Review duplicate names and links that still point outside the delivery folder. Export all results as CSV, including full paths. This read-only check covers known Original Media symlinks. Relink files in Final Cut Pro.

Emptying the relevant Trash items may be necessary to reclaim space. APFS clones and snapshots can still retain data. The app checks for files in use, missing originals, disk changes and modified folders before moving anything.

The [universal DMG](https://github.com/zhouxuan3550/fcp-cleaner/releases/download/v5.5.1/FCP-Cleaner-5.5.1-universal.dmg) supports Apple Silicon and Intel Macs running macOS 15.0 or later. The optional Workflow Extension requires macOS 15.6 or later. This build is ad-hoc signed and has no Apple notarization. [Prior written permission](LICENSE) is required to install or use it.

</details>

<details>
<summary>命令行与本地开发</summary>

安装包内附 `Contents/Helpers/fcp-cleaner`。以下命令仅生成预览。命令行工具独立运行，不读取 App 中的剪辑锁，也不写入 App 的清理历史。

```bash
"/Applications/FCP Cleaner.app/Contents/Helpers/fcp-cleaner" clean \
  --path "/Volumes/Edit/Project.fcpbundle" --dry-run --json
```

获得授权后，可使用 Swift、Xcode 和 XcodeGen 进行本地开发。构建扩展前请先安装 [Workflow Extension SDK](https://developer.apple.com/download/all/?q=WorkflowExtensions)。

```bash
swift test
xcodegen generate --spec project.yml
xcodebuild -project FCPLibraryCleaner.xcodeproj -scheme FCP-Cleaner build
```

使用 `./release.sh <版本号> <构建号>` 生成 universal2 安装包。详见[开发交接文档](PROJECT_HANDOFF_ZH.md)。

</details>

## 许可证

本项目为**源码可见（Source Available）**，不是 OSI 定义的开源软件。除 GitHub 公开仓库服务条款及适用法律不可排除的权利外，未经版权所有者事先明确书面授权，不得编译、运行、使用、复制、修改、分发、商用或创建衍生作品。

申请授权请通过本仓库联系版权所有者。完整条款见 [FCP Cleaner Source Code License 1.0](LICENSE)。该协议自 `4.0.0` 起适用；此前已按 MIT 发布的版本仍遵循各自随附的原协议，已经授予的旧版本许可不会被本协议追溯撤销。
