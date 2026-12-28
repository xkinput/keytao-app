<h1><img src="packaging/icons/icon.png" width="40" height="40" align="left" alt="">&nbsp;KeyTao 输入法</h1>

KeyTao 是支持 macOS、Windows、Linux、Android 和 iOS 的系统输入法，用同一套配置、主题和方案库在桌面与手机上工作。内置 [Rime](https://github.com/rime/librime) 和 [ime-jd](https://github.com/hronro/ime-jd) 双引擎，可运行音形码、全拼、双拼、整句或自定义方案。

[下载 Releases](https://github.com/xkinput/keytao-app/releases) · [安装页](https://keytao.rea.ink/install) · [主题图鉴](docs/themes/README.md) · [使用说明](docs/usage.md)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase-dark.jpg">
    <img src="docs/images/showcase.jpg" alt="KeyTao 输入法桌面工作台、手机端与候选框预览">
  </picture>
</p>

<p align="center"><sub>截图来自 4.0 预览版 · <a href="docs/images/showcase.jpg">浅色大图</a> · <a href="docs/images/showcase-dark.jpg">深色大图</a> · <a href="docs/images/showcase/">各端原图</a></sub></p>

### 五个系统，同一套体验

macOS、Windows、Linux、Android 和 iOS 共用同一份 Rust 核心、方案管理逻辑与主题格式，换一台设备不必从头重配。各端界面保持一致的深浅色外观，内置 42 套主题（Android 12 及以上另提供跟随系统取色的 Material You，共 43 套），输入方案、皮肤和键盘布局都可以导出后在另一台设备上导入。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/desktop-dark.webp">
    <img src="docs/images/showcase/desktop-light.webp" width="72%" alt="桌面端输入工作台">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/phone-dark.webp">
    <img src="docs/images/showcase/phone-light.webp" width="22%" alt="手机端输入工作台与键盘预览">
  </picture>
</p>

### 主题边改边看

在桌面端的「皮肤与键盘」页可以同时看到桌面候选框和移动端键盘两份实时预览。进入主题编辑器后，可在「PC」与「移动端」之间切换编辑目标，并分别调整浅色和深色外观，修改强调色、圆角、按键阴影、字号或背景图时预览立即刷新。编辑完成的主题可以复制分享串或导出为 JSON 文件，再在手机或另一台电脑上导入使用（Linux GNOME IBus 桌面环境使用系统原生候选栏）。

<p align="center">
  <img src="docs/images/demo/theme-editing.gif" width="740" alt="主题编辑时桌面候选框与移动端键盘同步刷新预览">
</p>

### 按键特效可以叠加

Android 和 iOS 触屏键盘的按键特效分为三层，可以自由组合，在桌面端主题编辑器的「移动端」视图也能直接试按预览。键帽特效有 11 种（下沉、缩放、回弹、果冻、上浮、光晕、闪光、涟漪、描边、字符弹出、变色），叠加特效有 8 种（光环、火花、彩纸、星星、气泡、波纹、墨迹、飞字），邻键特效有 4 种（避让、收缩、多米诺、晃动），另可单独调节特效色、特效时长（0 到 200 ms）与 4 档动效节奏预设。

<p align="center">
  <img src="docs/images/demo/press-effects.gif" width="720" alt="触屏键盘四组键帽特效、叠加特效与邻键特效组合演示">
</p>

### 细到每个键的设置

主题编辑器按平台拆成明确分组：移动端有背景与纹理、全局与按键、字体、功能键、按键细节、动效与特效、候选栏和工具栏共 8 组，PC 有背景与材质、全局与布局、字体、面板、候选、翻页按钮和模式提示共 7 组。五个平台都可以从本机已安装的中文字体里挑选候选框和键盘字体（字重设置生效于 macOS、Android 和 iOS，主题跨系统使用时会自动匹配同类字体）。需要改键位时，键盘布局编辑器支持逐键设置键面文字、输入值、上下提示、Rime 编码值、键宽权重、跨行数、配色分组、长按候选、槽位助记，以及轻按、长按和上下左右四向滑动动作；整盘可调高度、间距、数字行模式、多键盘层和候选工具栏。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/layout-editor-dark.webp">
    <img src="docs/images/showcase/layout-editor-light.webp" width="840" alt="键盘布局编辑器，选中单个按键编辑显示与滑动动作">
  </picture>
</p>

### 引擎和方案自己选

KeyTao 内置 Rime 和 ime-jd 两套引擎。Rime 适合音形码、全拼、双拼和整句方案，支持 Lua 处理器、语法模型、水杉候选重排和 Easy English 英文混输；ime-jd 面向 1 至 6 位小写字母及前置分号编码的码表方案，在 App 内将兼容方案词库转换后即可直接切换。已有自己的 Rime 配置时，可以从「方案库 → 添加方案」导入本地文件夹、ZIP、7z 压缩包或 Git 仓库，多方案包支持勾选要启用的子方案。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/library-dark.webp">
    <img src="docs/images/showcase/library-light.webp" width="840" alt="桌面端方案库">
  </picture>
</p>

### AI 辅助输入

AI 功能默认关闭，需要登录 KeyTao 账号并具备可用额度（试用、订阅或加油包，用完即停，不自动续费）；开启后，最近上屏文字、预编辑候选或输入到工作台的文本会发送到 KeyTao 服务器处理。云端联想与错字纠错支持五个系统，桌面端按 Tab 采纳或原地纠错（macOS 在浏览器与 Electron 应用中需授予辅助功能权限），移动端轻点键盘上方云条胶囊（iOS 需开启「允许完全访问」）。润色（自然、正式、简洁、口语 4 种风格）、8 种语言互译以及边输边译和边输边润色在 macOS 浮窗（`⌃⌥A`、`⌃⌥T`、`⌃⌥P`）和 Android、iOS 键盘内可直接替换原文；Windows 和 Linux 通过状态栏菜单打开 App 工作台，生成结果后点击复制使用。

<p align="center">
  <img src="docs/images/demo/ai.gif" width="720" alt="AI 云端联想、错字修复、边输边译与润色演示">
</p>

## 支持的平台

| 平台 | 系统输入法形态 | Release 产物 |
| --- | --- | --- |
| Linux | `keytao-ime` daemon（Wayland、KDE、GNOME IBus、XIM、IBus） | `keytao-app-<version>-linux-{x64,arm64}.{deb,rpm}` |
| macOS | IMKit，`/Library/Input Methods/KeyTao.app` | `keytao-app-<version>-macos-arm64.dmg`、`keytao-app-<version>-macos-x86_64.dmg`、兼容旧更新器的 `keytao-app-<version>-macos.dmg` |
| Windows | TSF TIP（实验性） | `keytao-app-<version>-windows-x64-setup.exe` |
| Android | `InputMethodService` | `keytao-app-<version>-android-{arm,arm64,x86_64}-release.apk` |
| iOS / iPadOS | `UIInputViewController` 键盘扩展 | `keytao-app-<version>-ios-arm64-unsigned.ipa` |

## 下载与安装

从 [Releases](https://github.com/xkinput/keytao-app/releases) 或 [安装页](https://keytao.rea.ink/install) 下载对应平台的安装包。

- Linux：见 [docs/linux-install.md](docs/linux-install.md)。
- macOS：Apple 芯片下载 `macos-arm64.dmg`，Intel 芯片下载 `macos-x86_64.dmg`。打开 DMG 并运行其中的 pkg，安装后即可在输入法列表中选择 KeyTao。
- Windows：运行 setup.exe，安装包说明见 [packaging/windows/README.md](packaging/windows/README.md)。
- Android：安装 APK；首次打开会先进入系统输入法启用与切换引导，KeyTao 启用并选中后进入主界面。
- iOS / iPadOS：IPA 未签名，签名与安装见 [docs/ios-install.md](docs/ios-install.md)。

App 内置的方案、附加方案、模型和推荐的 Git 方案，以及 App 升级包，都只从 KeyTao 的 CDN `https://dl.keytao.rea.ink` 检查和下载，并按清单校验 SHA-256。用户自行填写的仓库直接访问原地址。

## 输入方案怎么选

在输入首页的「方案库」选择要用的输入法。「顶功」指输入下一个字词的编码时，方案能把前一个字词自动送入正文。习惯连续打完一句再选词，可以从键道6语句流或拼音方案开始。

| 输入方案 | 打法与特点 |
| --- | --- |
| [键道6](https://github.com/xkinput/KeyTao) | 双拼配合笔画形码，常用词可用 630 简码。默认用顶功，也可选择单字、并击或语句流。语句流保留原有字词编码，可以把多个词连起来组成一句。 |
| [星猫键道](https://github.com/hugh7007/xmjd6-rere) | 键道衍生方案，扩充了多字词和简码词。遇到不会读的字，可以拆成两部分反查。下载时可选顶功版或非顶版。 |
| [天行键](https://github.com/wzxmer/rime-txjx) | 侧重日常两字词，默认开启顶功。可在方案配置中开启流式输入并自动调频，也可用全拼或拆字反查。 |
| [键道·我流](https://github.com/pingshunhuangalex/rime-keydo) | 为 Colemak-DH Matrix 键位设计的音形顶功方案，有独立词库和简码规则。手机可选配套的我流键盘。 |
| [冰雪键道](https://github.com/rimeinn/rime-snow-pinyin) | 兼顾单字与词组的音形码，支持三码、四码顶功。冰雪方案包还收录了主打词组的冰雪三拼、四拼，以及并击的一拼和以单字为主的清韵。 |
| [万象拼音](https://github.com/amzxyz/rime-wanxiang) | 可用拼音整句输入。在「版本切换」中可选基础、纯净、精简版，或小鹤、汉心、墨奇、首右、首右+、虎码、五笔、万象、自然码辅助方案，用形码筛选同音字。 |
| [雾凇拼音](https://github.com/iDvel/rime-ice) | 简体全拼和双拼共用持续校订的中英词库，支持中英混输、模糊音和纠错。双拼可选自然码、小鹤、微软、搜狗等键位。 |
| [薄荷拼音](https://github.com/Mintimate/oh-my-rime) | 默认全拼，可选小鹤双拼或全拼与小鹤混输。方案包也收录地球拼音、86 五笔和 98 五笔。 |
| [白霜拼音](https://github.com/gaboolic/rime-frost) | 根据语料重新分词并统计字频、词频，用这些频率排列拼音候选。 |
| [李氏三拼](https://github.com/arsenali/rime-triple-pinyin-lssp) | 用 15 个键按声母、韵母、声调输入一个音节，也可以用笔画筛字，适合手机单手输入。 |
| [Easy English](https://github.com/BlindingDark/rime-easy-en) | 在方案库安装一次，即可单独切换使用，也可在任一 Rime 中文方案中切到英文查找单词候选。切回中文会恢复刚才的方案。 |

要把已安装的方案带到另一台设备，在方案卡片的「…」中选择「导出方案 ZIP」，再在另一台设备上导入。ZIP 包含该方案随包安装的配置、词库和资源。个人输入记录和自造词请使用词库同步或备份。

## 使用

安装方案后点击「部署」即可启用 Rime，或在首页切换至 ime-jd 并转换兼容词库。日常输入、命令行开关、用户数据目录、语法模型参数、水杉候选重排、候选条改词与 Rime Lua 唤起编辑窗口的详细说明见 [docs/usage.md](docs/usage.md)。

## 开发

系统输入法以各平台原生接口实现，Flutter 承担 App 界面，两者共用 `keytao-core` 与同一用户目录。开发环境可用 `nix develop` 或 vendored librime 启动，版本唯一来源是根目录 `Cargo.toml`。架构与目录、环境配置、测试、各平台打包命令与发版流程见 [docs/development.md](docs/development.md)，通用契约见 [docs/ime-common-layer.md](docs/ime-common-layer.md)。

## 文档索引

- 使用与开发：[使用说明](docs/usage.md) · [开发与构建](docs/development.md) · [通用层契约](docs/ime-common-layer.md)
- 皮肤与外观：[主题图鉴](docs/themes/README.md) · [编辑器与本地图片导入](docs/themes/README.md#编辑主题) · [主题文件规范](docs/theme-spec.md)
- 用户与打包：[Linux 安装](docs/linux-install.md)、[iOS 安装](docs/ios-install.md)、[Linux 打包](packaging/linux/README.md)、[Windows 打包](packaging/windows/README.md)
- 平台概览：[Linux IME](crates/keytao-linux-ime/README.md)、[macOS IME](crates/keytao-macos-ime/README.md)、[Windows IME](crates/keytao-windows-ime/README.md)、[主题](crates/keytao-theme/README.md)
- 实现说明：[Linux](crates/keytao-linux-ime/IMPL.md)、[macOS](crates/keytao-macos-ime/IMPL.md)、[Windows](crates/keytao-windows-ime/IMPL.md)、[Android](flutter_app/android/app/IMPL.md)、[iOS](crates/keytao-ios-ime/IMPL.md)

## 许可证

本项目以 [MIT](LICENSE) 许可证发布。第三方组件：

- librime：BSD-3-Clause，见 [crates/librime-sys/LICENSE-librime](crates/librime-sys/LICENSE-librime)。
- Easy English 由 Patrick 与 BlindingDark 开发。KeyTao 通过 CDN 分发上游的方案和词典，支持检查和手动更新，并通过 `easy_en.custom.yaml` 关闭外部分词器。[上游仓库](https://github.com/BlindingDark/rime-easy-en) · [LGPL-3.0 许可证](https://github.com/BlindingDark/rime-easy-en/blob/master/LICENSE)
