<h1><img src="packaging/icons/icon.png" width="40" height="40" align="left" alt="">&nbsp;KeyTao 输入法</h1>

KeyTao 是开源的系统输入法，支持 macOS、Windows、Linux、Android 和 iOS。五个系统用的是同一个 App，方案、主题和键盘布局调好以后，可以带到另一台设备上接着用。

[Rime](https://github.com/rime/librime) 和 [ime-jd](https://github.com/hronro/ime-jd) 两个引擎都已内置，音形码、双拼、全拼和自己写的方案都能用。

[下载 Releases](https://github.com/xkinput/keytao-app/releases) · [安装页](https://keytao.rea.ink/install) · [主题图鉴](docs/themes/README.md) · [使用说明](docs/usage.md)

<p align="center">
  <a href="https://keytao.rea.ink/install"><img src="docs/images/film.webp" width="840" alt="KeyTao 输入法 4.0 介绍视频预览，点击打开完整视频"></a>
</p>

<p align="center"><sub><a href="https://keytao.rea.ink/install">看完整视频</a>（54 秒，有声音）</sub></p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase-dark.jpg">
    <img src="docs/images/showcase.jpg" alt="KeyTao 输入法桌面工作台、手机端与候选框预览">
  </picture>
</p>

<p align="center"><sub><a href="docs/images/showcase.jpg">浅色大图</a> · <a href="docs/images/showcase-dark.jpg">深色大图</a> · <a href="docs/images/showcase/">各端原图</a></sub></p>

## 特性

### 五个系统，同一套体验

电脑和手机上的 App 是同一套界面，只按屏幕大小调整排布。输入方案、主题和键盘布局都能导出，在另一台设备上导入就能用。设置项和主题样式都可以直接按名称搜索跳转。登录后，键道6的自造词可以在设备之间双向同步。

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

改主题时，键盘或候选框就在旁边跟着变。在电脑上可以改手机键盘的样子，在手机上也可以改电脑的候选框，浅色和深色分开设置。

App 内置 13 套主题（分纯色和定制两组，含各系统默认外观与背景图主题），可以挑一套直接用，也可以改成自己的。改好后复制成一段文字或导出成文件，发给别人也行。GNOME 桌面的候选框由系统绘制，不跟随主题。

<p align="center">
  <img src="docs/images/demo/theme-editing.gif" width="760" alt="在主题编辑器中调整强调色、圆角、按键底色、切换 PC 预览并设置背景图">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/skin-dark.webp">
    <img src="docs/images/showcase/skin-light.webp" width="840" alt="桌面端皮肤与键盘页，正在使用「晴空」主题，可同时预览候选框和手机键盘">
  </picture>
</p>

### 按键特效可以叠加

手机键盘的按键特效有三层。键帽特效作用在按下的键上，例如果冻、涟漪和上浮；叠加特效从键上散开，例如烟花、花瓣和灯笼；邻键特效带动旁边的键，例如避让、多米诺和彩虹浪。

三层各选一种搭配起来用，颜色和时长也可以调。现在有 13 种键帽特效、16 种叠加特效和 6 种邻键特效，在编辑器里点按键就能试。

<p align="center">
  <img src="docs/images/demo/press-effects.gif" width="720" alt="触屏键盘六组键帽特效、叠加特效与邻键特效组合演示">
</p>

### 每个键都能改

主题编辑器里，手机键盘有 8 组设置，电脑候选框有 7 组，圆角、阴影、边距和字号都可以单独调。字体可以从系统已安装的字体里选，也可以在五个系统上导入自己的 TTF、OTF、TTC、OTC、WOFF 或 WOFF2 字体文件（单个文件不超过 100 MB）。

键位在布局编辑器里改：每个键显示什么、输入什么，点按、长按和向四个方向滑动各做什么，都由你定。键宽、键盘高度、数字行和候选工具栏也可以改。

内置键盘有标准 26 键、键道6、Colemak DH、T9 键盘、李氏三拼、注音、笔画、手写和日语。有些键盘带变体，比如键道6的 26 键和分号键盘、日语的 12 键和 26 键，在手机键盘左上角的面板里就能切换。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/layout-editor-dark.webp">
    <img src="docs/images/showcase/layout-editor-light.webp" width="840" alt="键盘布局编辑器，正在编辑键道6分号键盘的一个按键">
  </picture>
</p>

### 手写、语音和输入习惯

- **手写**：单字和连写都可以，在手机上识别，不联网。
- **语音输入**：五个系统都能用，下载模型后可以离线识别。
- **输入习惯**：记住你常接着打的词，下次直接推荐，不需要登录，也不需要开 AI。

### 在线市场

主题、方案和键盘都可以分享出来，也可以下载别人的。网页版在 [keytao.rea.ink/market](https://keytao.rea.ink/market)，看中了就在 App 里打开。

### 引擎和方案自己选

方案库里有键道6、星猫键道、雾凇拼音、万象拼音等方案，下载后就能切换。已经有自己的 Rime 配置，可以从文件夹、ZIP、7z 或 Git 仓库导入。

ime-jd 适合键道这类码表方案，兼容的词库在 App 里转换一次，就可以从 Rime 切过去。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase/library-dark.webp">
    <img src="docs/images/showcase/library-light.webp" width="840" alt="桌面端方案库">
  </picture>
</p>

### 跟着键盘学键位

刚换新方案时，编码记不住很正常。「键位编码学习」把一句话拆成词，按你正在用的 Rime 方案显示每个词的编码，并在键盘图上标出下一个键。按错了会告诉你该按哪个，打完一句接着练下一句。

句子可以用内置的，可以从在线句库获取，也可以贴一段自己的文字。

<p align="center">
  <img src="docs/images/demo/learning.gif" width="760" alt="键位编码学习演示，逐键高亮下一步按键并提示误按键位">
</p>

### AI 辅助输入

- 联想：接着刚打的字往下推荐词句，电脑按 Tab 上屏，手机点一下。
- 纠错：找出同音和形近的错字，在原处改正。
- 边输边译：打中文时同步给出译文，支持 8 种语言互译。
- 润色：把一句话改得自然、正式、简洁或口语一些。

在 macOS、Android 和 iOS 上，译文和润色结果可以直接替换原文。Windows 和 Linux 会打开 App 的 AI 页面，结果需要复制。桌面端都有快捷键：macOS 默认 `⌃⌥A`、`⌃⌥T`、`⌃⌥P`，Windows 默认 `Ctrl+Alt+A`、`Ctrl+Alt+T`、`Ctrl+Alt+P`，Linux 默认 `Ctrl+Alt+A`、`Ctrl+Alt+Y`、`Ctrl+Alt+P`，都可以在设置里修改或关闭。

AI 默认关闭，使用时需要登录并有可用额度。开启后，最近输入的文字会发送到 KeyTao 的服务器处理。

<p align="center">
  <img src="docs/images/demo/ai.gif" width="720" alt="AI 联想、纠错、边输边译与润色演示">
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

从 4.0.0 起，安装包可用 GitHub CLI 校验构建出处：`gh attestation verify <file> -R xkinput/keytao-app`。

## 输入方案怎么选

在输入首页的「方案库」选择要用的输入法。「顶功」指输入下一个字词的编码时，方案能把前一个字词自动送入正文。习惯连续打完一句再选词，可以从键道6语句流或拼音方案开始。

| 输入方案 | 打法与特点 |
| --- | --- |
| [键道6](https://github.com/xkinput/KeyTao) | 双拼配合笔画形码，常用词可用 630 简码。默认用顶功，也可选择单字、并击或语句流。语句流保留原有字词编码，可以把多个词连起来组成一句。 |
| [星猫键道](https://github.com/hugh7007/xmjd6-rere) | 键道衍生方案，扩充了多字词和简码词。遇到不会读的字，可以拆成两部分反查。下载时可选顶功版或非顶版。 |
| [天行键](https://github.com/wzxmer/rime-txjx) | 侧重日常两字词，默认开启顶功。可在方案配置中开启流式输入并自动调频，也可用全拼或拆字反查。 |
| [键道·我流](https://github.com/pingshunhuangalex/rime-keydo) | 为 Colemak-DH Matrix 键位设计的音形顶功方案，有独立词库和简码规则。手机可选配套的 Colemak DH 键盘。 |
| [冰雪键道](https://github.com/rimeinn/rime-snow-pinyin) | 兼顾单字与词组的音形码，支持三码、四码顶功。冰雪方案包还收录了主打词组的冰雪三拼、四拼，以及并击的一拼和以单字为主的清韵。 |
| [万象拼音](https://github.com/amzxyz/rime-wanxiang) | 可用拼音整句输入。在「版本切换」中可选基础、纯净、精简版，或小鹤、汉心、墨奇、首右、首右+、虎码、五笔、万象、自然码辅助方案，用形码筛选同音字。 |
| [雾凇拼音](https://github.com/iDvel/rime-ice) | 简体全拼和双拼共用持续校订的中英词库，支持中英混输、模糊音和纠错。双拼可选自然码、小鹤、微软、搜狗等键位。 |
| [薄荷拼音](https://github.com/Mintimate/oh-my-rime) | 默认全拼，可选小鹤双拼或全拼与小鹤混输。方案包也收录地球拼音、86 五笔和 98 五笔。 |
| [白霜拼音](https://github.com/gaboolic/rime-frost) | 根据语料重新分词并统计字频、词频，用这些频率排列拼音候选。 |
| [李氏三拼](https://github.com/arsenali/rime-triple-pinyin-lssp) | 用 15 个键按声母、韵母、声调输入一个音节，也可以用笔画筛字，适合手机单手输入。 |
| [注音](https://github.com/rime/rime-bopomofo) | 按大千键位输入注音符号和声调，词库是带声调的地球拼音。手机可选注音键盘。 |
| [カギロイ](https://github.com/rimeinn/rime-kagiroi) | 日语整句转换。电脑用罗马字输入，手机可选 12 键滑行假名或 26 键罗马字。 |
| [日本語ローマ字](https://github.com/lazyfoxchan/rime-jaroomaji) | 用罗马字输入日语，按词转换，方案包比カギロイ小一半。 |
| [Easy English](https://github.com/BlindingDark/rime-easy-en) | 在方案库安装一次，即可单独切换使用，也可在任一 Rime 中文方案中切到英文查找单词候选。切回中文会恢复刚才的方案。 |

要把已安装的方案带到另一台设备，在方案卡片的「…」中选择「导出方案 ZIP」，再在另一台设备上导入。ZIP 包含该方案随包安装的配置、词库和资源。个人输入记录和自造词请使用词库同步或备份。

## 使用

安装方案后点击「部署」即可启用 Rime，或在首页切换至 ime-jd 并转换兼容词库。日常输入、主题与按键设置明细、键位编码学习、AI 权限与快捷键、命令行开关、用户数据目录、语法模型参数、水杉候选重排、候选条改词与 Rime Lua 唤起编辑窗口的详细说明见 [docs/usage.md](docs/usage.md)。

## 开发

系统输入法以各平台原生接口实现，Flutter 承担 App 界面，两者共用 `keytao-core` 与同一用户目录。开发环境可用 `nix develop` 或 vendored librime 启动，版本唯一来源是根目录 `Cargo.toml`。架构与目录、环境配置、测试、各平台打包命令与发版流程见 [docs/development.md](docs/development.md)，通用契约见 [docs/ime-common-layer.md](docs/ime-common-layer.md)。

## 文档索引

全部文档和开发规则见 [docs/README.md](docs/README.md)。常用的几份：

- 使用：[使用说明](docs/usage.md) · [Linux 安装](docs/linux-install.md) · [iOS 安装](docs/ios-install.md)
- 外观和键盘：[主题图鉴](docs/themes/README.md) · [主题文件规范](docs/theme-spec.md) · [移动端键盘规范](docs/mobile-keyboard-spec.md)
- 开发：[开发与构建](docs/development.md) · [输入法通用层规范](docs/ime-common-layer.md)

## Code signing policy

Windows 安装包正在向 [SignPath Foundation](https://signpath.org/) 申请免费代码签名，通过之前安装包没有签名。

We are applying to the [SignPath Foundation](https://signpath.org/) for free code signing of the Windows packages through [SignPath.io](https://about.signpath.io/). Until the application is approved, these packages are not signed.

- Committers and reviewers: [members of xkinput](https://github.com/orgs/xkinput/people)
- Approvers: [owners of xkinput](https://github.com/orgs/xkinput/people?query=role%3Aowner)
- Builds: every release is built from this repository by [GitHub Actions](.github/workflows/release.yml).
- Privacy: [privacy policy](https://keytao.rea.ink/privacy)

## 许可证

本项目以 [MIT](LICENSE) 许可证发布。第三方组件：

- librime：BSD-3-Clause，见 [crates/librime-sys/LICENSE-librime](crates/librime-sys/LICENSE-librime)。
- Easy English 由 Patrick 与 BlindingDark 开发。KeyTao 通过 CDN 分发上游的方案和词典，支持检查和手动更新，并通过 `easy_en.custom.yaml` 关闭外部分词器。[上游仓库](https://github.com/BlindingDark/rime-easy-en) · [LGPL-3.0 许可证](https://github.com/BlindingDark/rime-easy-en/blob/master/LICENSE)
