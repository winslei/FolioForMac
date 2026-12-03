# Folio For Mac

Folio 是一款原生 macOS 阅读器。用透明置顶窗口阅读本地 TXT 和 EPUB，通过全局快捷键翻页、隐藏或恢复阅读窗。

Folio is an open-source macOS reader for local TXT and EPUB books, with a transparent always-on-top window and global keyboard shortcuts.

**[下载 Folio DMG / Download for macOS](https://github.com/winslei/FolioForMac/releases/latest)** · macOS 14+ · Apple Silicon / Intel

- **悬浮阅读**：阅读窗保持置顶，可调整背景透明度，也可以只显示正文。
- **全局快捷键**：用 **⌘⌥←** 和 **⌘⌥→** 翻页，用 **⌘⌥X** 显示或隐藏阅读窗。
- **离线书架**：导入本地 TXT 和 EPUB，支持目录、内嵌图片和阅读进度恢复。

![Folio 正文窗口显示原创 TXT 示例《雾散之前》](docs/images/folio-reader.jpg)

## 安装与开始阅读

1. 从最新的 GitHub Release 下载 DMG，打开后将 Folio 拖到「应用程序」。当前发布版使用临时签名，首次打开时可能被 macOS 拦截。
2. 启动 Folio 后，从菜单栏的 Folio 菜单打开书架。点击「导入书籍」，或将 TXT、EPUB 拖到书架窗口。
3. 用鼠标或触控板滚动，也可以用方向键、Page Up / Page Down 或全局快捷键翻页。打开「目录」可直接定位到当前章节。

## 阅读窗口与排版

- 正文默认连续滚动。关闭「整本书连续滚动」即可按章阅读并使用 EPUB 原有样式。连续模式使用统一排版，并保留 EPUB 内嵌图片。
- 在「阅读设置 → 排版」调整字体、字号、行间距、段落间距、文字颜色、背景颜色和背景不透明度。
- 「只显示正文」模式隐藏窗口标题和工具栏。正文区域隐藏滚动条，文字无法选中，方便拖动阅读窗。

## 快捷键与翻页

| 操作 | 默认全局快捷键 |
| --- | --- |
| 向前翻一屏 | `⌘⌥←` |
| 向后翻一屏 | `⌘⌥→` |
| 显示或隐藏阅读窗 | `⌘⌥X` |

按住翻页键可连续翻页。要更换快捷键，在「阅读设置 → 全局快捷键」点击对应操作，再按下新的组合键。

按章阅读时可以开启「滚轮逐页翻动」。在「阅读设置 → 翻页 → 定时翻页」可以按固定间隔自动翻页。

在「阅读设置 → 翻页 → 无操作自动隐藏」可设定多久没有手动翻页或滚动就隐藏正文，默认关闭。

## 会话与数据

Folio 会恢复上次的书籍、阅读位置和窗口布局。启动时只打开一个窗口，优先显示按配置应当打开的阅读窗。阅读窗默认恢复退出前的显隐状态，可在「阅读设置 → 窗口 → 启动时阅读窗」改为每次显示或每次隐藏。

书架、导入的书籍副本及阅读进度保存在 `~/Library/Application Support/Folio` 中。EPUB 支持离线正文、目录、样式和内嵌图片。单文件导入上限为 128 MiB。

## 构建与测试

安装完整的 Xcode（需要 macOS 14 SDK 的 Xcode 15 或更新版本）。用 Xcode 打开 `Folio.xcodeproj`，选择 `Folio` scheme，即可编译、运行和调试；Release 配置的 Archive 也可用。

也可以从命令行构建、测试和打包：

```sh
xcrun swift test          # SwiftPM 测试
Scripts/package.sh        # Xcode Release 构建并生成 app / dmg
```

脚本会自动使用 `xcode-select -p` 选中的 Xcode；如果 Xcode 不在默认位置，先用 `xcode-select -s` 指向它。

`Package.swift` 用于 SwiftPM 测试；正式的 `.app` 由 `Folio.xcodeproj` 的 macOS App target 构建。渲染测试需要能启动 WebKit 辅助进程的 macOS 图形会话。打包输出为 `dist/Folio.app` 和 `dist/Folio.dmg`，应用包含 arm64 和 x86_64。默认使用临时签名，供本地试用。

## 分发

将 Xcode 的 `MARKETING_VERSION`（Debug 和 Release）改为同一个新版本（例如 `1.0.1`）并合入默认分支。GitHub Actions 检测到版本号变化后会构建通用版 `Folio.dmg`，创建指向该次构建提交的 `v1.0.1` 标签，再生成带更新说明和 DMG 的 Release 草稿。已有同名标签指向其他提交时，工作流会报错。

工作流沿用临时签名，便于试用，无需配置 Apple 证书或 GitHub Secrets。只合入工作流文件或修改其他构建设置不会创建草稿。

在 GitHub 的 **Actions** 查看构建结果，再到 **Releases** 审阅草稿中的说明和 DMG，确认后手动发布。首次发布可补充主要功能和已知问题。

在仓库 **Settings → General → Releases** 中启用 **Enable release immutability** 后，新 Release 发布时会锁定版本标签和附件。后续修复通过提高版本号发布。

使用自己的 Developer ID Application 证书、已配置的 notarytool 钥匙串配置和适用的正式 Bundle ID，再生成签名公证版本：

```sh
SIGN_IDENTITY='Developer ID Application: …' NOTARY_PROFILE='…' Scripts/package.sh
```

本工程面向 Developer ID 直接分发，不上架 App Store。当前未启用 App Sandbox，并为透明阅读窗和拖动防节流使用了两处 WebKit 私有接口；如果需要上架 App Store，需要替换为公开 API，并补充沙盒、应用图标和商店元数据。

发布前需在 macOS 14 及试用者使用的较新系统上，验证 Apple Silicon 和 Intel 安装、从其他应用触发快捷键、在多桌面与全屏应用中显示置顶阅读窗，以及断开外接屏后恢复窗口。
