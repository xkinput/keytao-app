<h1><img src="packaging/icons/icon.png" width="40" height="40" align="left" alt="">&nbsp;KeyTao 输入法</h1>

KeyTao 是 macOS、Windows、Linux、Android 和 iOS 的系统输入法。用 [Rime](https://github.com/rime/librime) 运行音形码、拼音或自定义方案，也可以将兼容码表转换后切换到 [ime-jd 引擎](https://github.com/hronro/ime-jd)。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/showcase-dark.jpg">
    <img src="docs/images/showcase.jpg" alt="KeyTao 2.0 工作台与键盘。第三个候选词「支」旁展开了右键菜单，包含修改词条、插入词条、置顶和隐藏。">
  </picture>
</p>

<p align="center"><a href="docs/images/showcase.jpg">浅色大图</a> · <a href="docs/images/showcase-dark.jpg">深色大图</a> · <a href="docs/images/showcase/">查看各端原图</a> · <a href="docs/themes/README.md">浏览主题的日间与夜间效果</a></p>

## 特性

### 日常输入与个性化

| 功能 | 可以怎么用 |
| --- | --- |
| 桌面候选条 | 选择横排、竖排或隐藏，调整候选数量、宽度和嵌入模式。在皮肤编辑器中可开关候选分隔线，设置线条的颜色和不透明度。右键候选词即可编辑，或在它的下一位插入新词。 |
| 手机键盘 | 中文支持标准 26 键、九键拼音和三拼等布局，切到英文时自动使用标准 26 键。启用内置「九键拼音」并选用推荐键盘，输入 64426 即可选「你好」。横滑可浏览本页候选。有后续候选时，点末个候选后的「下一页」继续，点左侧「上一页」返回。 |
| 键位与输入工具 | 从键盘工具菜单切换布局，开启音形助记，编辑按键的长按、滑动动作。九键、三拼和数字布局的常用符号栏支持上下滑动、点击输入，可在布局编辑器调整高度和符号内容。键盘内可打开剪贴板、表情和自定义短语。Android 可用悬浮键盘。iOS 支持竖屏单手或横屏分离布局，点底行的收起键即可隐藏键盘。 |
| 皮肤与背景 | 桌面候选框和手机键盘可分别选内置艺术背景或导入图片。桌面可分别调面板和高亮底色的透明度，手机可调键盘整体、各类按键和候选栏。皮肤和键盘布局都可导入、导出。 |
| 自造词与词库编辑 | 可逐条添加或粘贴 Rime 词表批量添加。在「词库与设置 → Rime 词库」按词或编码查找、拖动调整同码顺序、改码或屏蔽，保存并部署后使用。兼容的键道6方案还可用 `ozz` 加词、用 **Ctrl+Shift+E** 编辑。 |
| 词库同步与贡献 | 登录后可双向同步键道6的个人自造词。希望贡献给公共词库时，可勾选自动创建草稿，符合条件的新词和调序经确认后提交审核。桌面 Rime 另支持按设备和同步目录交换用户数据。 |
| 语法模型 | 支持 Octagram 的桌面和 Android Rime 可选用万象或八股文，各有简体、繁体版。下载后，打开方案卡片的「… → 语法模型」，选择具体输入方案。例如「键道6」和「键道6语句流」可以各自选择模型、调整参数。导入包自带的 `.gram` 可在同一入口查看。可调项目包括强搭配最短长度、搭配查询长度、搭配分、无搭配分、弱搭配分、句尾搭配分、上文联想，以及拼音翻译器的同音候选上限和码表翻译器的同码候选上限。 |
| 水杉候选重排（chinese-ime-lm） | 「语法模型」分别提供 4M 和 25M 下载。4M 适合逐键输入，25M 适合在桌面多候选整句方案上尝试，计算耗时更高。两个规格可以同时安装，每个输入方案可启用其中一个，并与万象或八股文配合。首选为自动组句且有多个完整候选时，水杉结合上文择优，保留精确词典命中的首选。支持多整句的拼音翻译器可调重排范围（1–9，默认 9）和备选整句允许分差。[chinese-ime-lm 的 Rime 集成说明](https://github.com/metasequoiaime/chinese-ime-lm/tree/0b36d3fcdf524fc3388e7713839ec4530ad1304e/integrations/rime) |
| 语音输入 | Android 可选择已安装的语音识别服务，允许录音后长按空格听写。iOS 使用系统键盘的听写入口。 |

### 输入方案怎么选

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

已有自己的 Rime 配置，可以在「方案库 → 添加方案」导入目录、ZIP 或 7z，也可选择「从 Git 添加」。一个包里有多套方案时，可选择要启用的子方案。

要把已安装的方案带到另一台设备，在方案卡片的「…」中选择「导出方案 ZIP」，再在另一台设备上导入。ZIP 包含该方案随包安装的配置、词库和资源。个人输入记录和自造词请使用词库同步或备份。

### 支持的平台

| 平台 | 系统输入法形态 | Release 产物 |
| --- | --- | --- |
| Linux | `keytao-ime` daemon（Wayland、KDE、GNOME IBus、XIM、IBus） | `keytao-app-<version>-linux-{x64,arm64}.{deb,rpm}` |
| macOS | IMKit，`/Library/Input Methods/KeyTao.app` | `keytao-app-<version>-macos-arm64.dmg`、`keytao-app-<version>-macos-x86_64.dmg`、兼容旧更新器的 `keytao-app-<version>-macos.dmg` |
| Windows | TSF TIP（实验性） | `keytao-app-<version>-windows-x64-setup.exe` |
| Android | `InputMethodService` | `keytao-app-<version>-android-{arm,arm64,x86_64}-release.apk` |
| iOS / iPadOS | `UIInputViewController` 键盘扩展 | `keytao-app-<version>-ios-arm64-unsigned.ipa` |

## 下载与安装

从 [Releases](https://github.com/xkinput/keytao-app/releases) 下载对应平台的安装包。

- Linux：见 [docs/linux-install.md](docs/linux-install.md)。
- macOS：Apple 芯片下载 `macos-arm64.dmg`，Intel 芯片下载 `macos-x86_64.dmg`。打开 DMG 并运行其中的 pkg，安装后即可在输入法列表中选择 KeyTao。
- Windows：运行 setup.exe，安装包说明见 [packaging/windows/README.md](packaging/windows/README.md)。
- Android：安装 APK；首次打开会先进入系统输入法启用/切换引导，KeyTao 启用并选中后进入主界面。
- iOS / iPadOS：IPA 未签名，签名与安装见 [docs/ios-install.md](docs/ios-install.md)。

App 内置的方案、附加方案、模型和推荐的 Git 方案，以及 App 升级包，都只从 KeyTao 的 CDN `https://dl.keytao.rea.ink` 检查和下载，并按清单校验 SHA-256。用户自行填写的仓库直接访问原地址。

## 使用

- 使用 **Rime** 时，在 App 中安装方案，再点击“部署”，由 librime 编译并加载配置。
- 使用 **ime-jd** 时，在首页切换引擎，在方案页将兼容方案的词库转换后即可使用。

Easy English 安装后默认用于 Rime 的中英切换。习惯直接输入英文字母时，可在「英文模式」选择 ASCII，安装或更新词库都会保留这个选择。使用 ime-jd 时也可先下载，点方案卡上的「切换至 Rime 使用」即可启用英文候选。

在「输入法」页可以重新部署当前方案，或关闭、开启 Rime 和 ime-jd 共用的「算法引擎」开关。桌面版也支持在终端调用安装后的 App 可执行文件。

- Linux 在桌面会话的终端运行 `keytao-app`，macOS 用 `/Applications/KeyTao.app/Contents/MacOS/KeyTao`，Windows 用安装目录里的 `keytao-app.exe`。
- 加 `--deploy` 重新部署当前引擎，或用 `--disable-engine`、`--enable-engine` 切换开关。Android 和 iOS 在 App 内操作。
- macOS 关闭时会暂时停用 KeyTao 输入源并退出输入法进程。开启后可从系统输入法菜单重新选择 KeyTao。
- Windows 使用独立引擎服务时，关闭会停止服务进程。Windows 的进程内模式、Linux、Android 和 iOS 会释放算法资源，输入组件继续由系统托管。
- Windows 交互式 PowerShell 可用 `(Start-Process .\keytao-app.exe -ArgumentList '--deploy' -Wait -PassThru).ExitCode` 等待完成并读取退出码。

| 平台 | 用户数据目录 |
| --- | --- |
| Linux | `$XDG_DATA_HOME/keytao`，通常是 `~/.local/share/keytao` |
| macOS | `~/Library/keytao` |
| Windows | `%APPDATA%/keytao` |
| Android | `/storage/emulated/0/keytao` |
| iOS / iPadOS | App Group `group.ink.rea.keytao-app` 容器下的 `keytao` |

### 查看导入方案的语法模型

从导入方案卡片的「… → 语法模型」选择具体输入方案。首页显示模型库时，也可以从「语法模型 → 按方案设置」进入。

- 默认引用的 `.gram` 会显示相对路径和大小。如果引用的文件缺失，界面会显示缺少的文件名。
- 包里有模型、当前输入方案没有引用时，默认显示关闭。可展开查看其他随包文件。
- 在支持 Octagram 的平台，可以单独关闭当前输入方案的模型、改用已下载的模型，或选择「跟随方案默认」恢复。iOS 可以查看包内配置和文件。

对于在根节点显式指定 `__patch` 的方案，若要在 App 中覆盖模型设置，须在补丁列表中引入本方案的 `<schema_id>.custom:/patch?`。保存时若发现部署结果没有应用更改，App 会提示原因并恢复原选择。

### 在候选条编辑词条

在桌面上输入编码后，右键点击 KeyTao 候选条中的词。「置顶」把词排到当前编码的第一位，「隐藏」让它从该编码的词表中移除。两项都会保存到本方案并部署；若想撤销整组自定义，可在「词库与设置 → Rime 词库」找到该编码，选择「还原此编码」。

需要改词或改码时选「修改词条」。选「插入词条」会自动填入当前编码，默认位置是所点候选词的下一位。

手机上可长按候选词打开同一组操作。iOS 键盘需开启「允许完全访问」，并在 KeyTao 主 App 内完成编辑。

键道6、键道6单字和键道6语句流使用支持快捷编辑的 Rime 方案版本时，也可选中码表候选词，直接按 **Ctrl+Shift+E** 打开同一编码的编辑窗口。App 的「词库与设置 → Rime 词库」可以直接浏览和编辑词表。

#### 从 Rime Lua 唤起编辑窗口

自定义 Rime 方案可复用键道6的处理器。将 [oboot_processor.lua](https://github.com/xkinput/KeyTao/blob/26bbca45089df840fed3bcf0f4d867e421600218/rime/lua/oboot_processor.lua) 放进方案的 `lua/` 目录。在 `rime.lua` 注册模块：

```lua
oboot_processor = require("oboot_processor")
```

在方案现有的 `engine/processors` 列表中，将 `lua_processor@oboot_processor` 加在 `speller` 以及会提前上屏的处理器之前，然后重新部署。输入编码并选中完整匹配的码表词，按 **Ctrl+Shift+E** 即可验证。

自行实现处理器时，从 `env.engine.schema.schema_id`、`env.engine.context.input` 和当前候选词取得方案、编码、词语。将它们编码为 UTF-8 JSON，先写入 `rime_api.get_user_data_dir()` 下的临时文件，关闭后重命名为 `.keytao-action.json`。例如，编辑编码 `fy` 下的「中」可发送：

```json
{"action":"edit_code_order","schema":"keytao","code":"fy","word":"中"}
```

将 `action` 改为 `insert_code_word` 可在该词之后插入，改为 `add_user_word` 可打开快捷加词窗口。KeyTao 根据请求所在的方案目录定位词库。

## 架构与目录

系统输入法由操作系统加载并运行在独立进程中，必须用各平台原生接口实现；Flutter 只承担 App 界面。两者共用 `keytao-core` 和同一用户目录，部署后通过用户目录下的 reload stamp 刷新输入法 session。通用契约见 [docs/ime-common-layer.md](docs/ime-common-layer.md)。

```text
flutter_app/                 Flutter App（flutter_rust_bridge 配置：flutter_rust_bridge.yaml）
flutter_app/android/app/     Android InputMethodService
crates/keytao-app-core/      App 业务逻辑：方案下载、安装合并、部署、输入法状态
crates/keytao-app-bridge/    flutter_rust_bridge 桥接层
crates/keytao-core/          librime setup、deploy、session、ImeState
crates/keytao-core-ffi/      给 Swift 前端的 per-session C ABI
crates/keytao-ime-ipc/       Shared IME engine IPC protocol
crates/keytao-theme/         theme.yaml 解析与共享 UI model
crates/keytao-schema-logo/   Shared schema logo rendering
crates/librime-sys/          librime 绑定，经 [patch.crates-io] 引入，不是 workspace 成员
crates/keytao-linux-ime/     Linux daemon
crates/keytao-macos-ime/     macOS IMKit bundle（Swift）
crates/keytao-windows-ime/   Windows TSF DLL
crates/keytao-windows-ime-server/ Windows IME engine server
crates/keytao-ios-ime/       iOS 键盘扩展（Swift）
packaging/                   Linux / Windows 打包
scripts/                     构建、打包、校验脚本
```

## 开发环境

`nix develop`，或用 direnv 自动加载（`.envrc` 为 `use flake`）。macOS 上 devShell 不含 Wayland/IBus 等 Linux 专用库：

```bash
direnv allow
```

macOS 不用 nix 时，使用 vendored librime：

```bash
scripts/fetch-librime.sh --platform macos
export RIME_INCLUDE_DIR=$PWD/vendor/librime/macos-universal/include
export RIME_LIB_DIR=$PWD/vendor/librime/macos-universal/lib
```

运行 App：

```bash
cd flutter_app
flutter pub get
flutter run
```

Android 使用 NDK `27.0.12077973`、API 24 和 `ANDROID_STL=c++_shared` 从源码构建 librime runtime。版本读取 `scripts/librime-versions.env` 的 `LIBRIME_VERSION`，可用同名环境变量覆盖；发布 ABI 为 `arm64-v8a`、`armeabi-v7a` 和 `x86_64`：

```bash
scripts/build-android-librime.sh --abi arm64-v8a
# Or build all three release ABIs:
scripts/build-android-librime.sh --all
# Rust environment for one ABI:
source <(scripts/android-librime-runtime.sh env --abi arm64-v8a)
cargo check -p keytao-core --target aarch64-linux-android
```

Android 的 `librime.so` 合并 Lua、grammar、predict 和 levers 模块，不依赖 `libFcitx5*`；随包保留 NDK 的 `libc++_shared.so`。`scripts/patches/librime-android.patch` 固定收录 fcitx5-android/prebuilder 补丁，保留 KeyTao 依赖的 `save_options` 开关持久化和旧配置兼容处理。CI 按 ABI 缓存 runtime，但每次发布重新获取 OpenCC 和基础 `rime-data`。

回滚时可运行 `scripts/android-librime-runtime.sh import-fcitx5-rime --abi arm64-v8a`，再运行 `scripts/android-librime-runtime.sh sync --abi arm64-v8a --assets-dir flutter_app/build/app/generated/keytao/assets`，将 APK runtime 的完整依赖闭包放入 Gradle `jniLibs`，并将 assets 写入 Gradle 使用的生成目录，避免重复打包。此入口默认固定到 env 文件的 `FCITX5_ANDROID_VERSION`，`ANDROID_LIBRIME_EXPECTED` 仅校验该回滚版本，不约束源码构建。

iOS 需要先构建并导入 librime：

```bash
scripts/build-ios-librime.sh --target aarch64-apple-ios
```

## 测试

```bash
cargo test
# On macOS:
DYLD_FALLBACK_LIBRARY_PATH=$RIME_LIB_DIR cargo test
```

`RIME_INCLUDE_DIR` / `RIME_LIB_DIR` 按上一节设置。`keytao-linux-ime` 和 `keytao-windows-ime` 按 `cfg(target_os)` 隔离，只在对应系统上编译实际代码。

- `scripts/check-core-cross.sh`：在 macOS 上用 zig 对 `keytao-app-core` 和 `keytao_app_bridge` 做 Linux / Windows 交叉类型检查，需要 Nix 和 `vendor/librime/{macos-universal,windows-x64}/include`。
- `crates/keytao-ios-ime/test-*.sh`：在宿主工具链上跑 iOS 键盘的 Swift 单元测试；`scripts/verify-ios-ime.sh` 对 iOS 键盘源码做 SDK 类型检查并校验工程与 runtime 布局。
- `ruby scripts/check-release-workflow.rb`：离线检查 Release 工作流契约。
- `scripts/make-android-test-fixture.sh`：重新生成 Android 仪器化测试用的方案 fixture（`flutter_app/android/app/src/androidTest/assets/keytao-schema-fixture.zip`）。

## 打包构建

| 平台 | 命令 | 产物 |
| --- | --- | --- |
| Linux | `scripts/build-linux.sh`（需要 Docker，按 builder 原生架构构建） | `dist/keytao-app-<version>-linux-{x64,arm64}.{deb,rpm}` |
| macOS | `scripts/build-macos.sh --all-archs` | `target/keytao-macos-pkg/` 下的 universal、arm64、x86_64 DMG（均内含对应 pkg） |
| Windows | `powershell -ExecutionPolicy Bypass -File scripts\build-windows-flutter.ps1 -Arch x64` | `target\release\bundle\nsis\keytao-app-<version>-windows-x64-setup.exe` |
| Android | `cd flutter_app && flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64,android-x64` | `flutter_app/build/app/outputs/flutter-apk/app-<abi>-release.apk` |
| iOS | `scripts/build-ios-librime.sh --target aarch64-apple-ios && scripts/build-flutter-ios.sh` | `flutter_app/build/ios/ipa/keytao-app-<version>-ios-arm64-unsigned.ipa` |

各平台发行包都自带 librime、OpenCC 数据和基础 `rime-data`，App 与系统输入法使用同一套 runtime。Linux 在 `ubuntu:24.04` 中通过 `scripts/build-linux-librime.sh` 从源码构建 [版本文件](scripts/librime-versions.env) 固定的 librime，Lua 合并进单个 stripped `librime.so.1`，不使用 Ubuntu apt 的 librime。升级后 daemon 会在独立子进程中重新部署已有方案，成功后自动重载。平台细节：macOS 见 [crates/keytao-macos-ime/README.md](crates/keytao-macos-ime/README.md#构建与排查)，Linux 见 [packaging/linux/README.md](packaging/linux/README.md)，Windows 见 [packaging/windows/README.md](packaging/windows/README.md)。

Android 构建需要 Zig 0.17 和 Android NDK。三种 ABI 的 libjd-engine 均从固定上游源码构建，并按 App 的最低 Android API 链接系统 libc。iOS 设备包将上游 libjd-engine 静态链接到 App 和键盘扩展。

## 发版流程

版本唯一来源是根目录 `Cargo.toml` 的 `[workspace.package].version`。

1. `node scripts/sync-version.mjs --set <version>`，同步更新 `Cargo.toml` 和 `flutter_app/pubspec.yaml`，然后提交。
2. 可选预跑：在分支上手动触发 Release 工作流（`workflow_dispatch`），构建全部平台并运行 `build-nix`，不创建 Release。
3. 撰写本版更新说明，按平台列出用户可见的新功能、修复和兼容性变化。推送 tag `v<version>` 后，在构建完成前用 `gh release create v<version> --draft --verify-tag --notes-file <file>` 保存说明。`release.yml` 会复用该草稿，上传产物并复制到 CDN 后公开发布，带预发布后缀的版本标记为 prerelease；复制到 CDN 失败时版本保持草稿，修复后重跑失败的任务即可。CI 上传产物后会自动在说明末尾添加按系统下载表。
4. Release 附件全部上传后，`release.yml` 自动执行 `scripts/update-nix-release.sh <version>`，更新 `flake.nix` 中的版本与哈希、检查 flake，并将变更提交到 `main`。

`.github/workflows/sync-cdn.yml` 每 4 小时把上游的方案和附加方案同步到 CDN，每周三、六另外同步模型并补齐 App 安装包。某个上游失败时保留它原来的条目，其他条目照常更新。急需时可以手动触发。

`update-nix-release.sh` 用 `nix store prefetch-file` 获取 x64 / arm64 两份 deb 的 SHA-256，全部成功后才更新 `flake.nix` 的版本与哈希；它不更新 `flake.lock`。如需手动恢复同步，可在已安装 Nix 和 Python 3 的环境执行该脚本，再检查并提交 `flake.nix`。`build-nix` 只在 `workflow_dispatch` 时运行，构建 `flake.nix` 固定的已发布 deb 并执行 `nix flake check --no-build`。

## 平台文档索引

- 皮肤与外观：[主题图鉴](docs/themes/README.md) · [编辑器与本地图片导入](docs/themes/README.md#编辑主题) · [主题文件规范](docs/theme-spec.md)
- 用户与打包：[Linux 安装](docs/linux-install.md)、[iOS 安装](docs/ios-install.md)、[Linux 打包](packaging/linux/README.md)、[Windows 打包](packaging/windows/README.md)
- 平台概览：[Linux IME](crates/keytao-linux-ime/README.md)、[macOS IME](crates/keytao-macos-ime/README.md)、[Windows IME](crates/keytao-windows-ime/README.md)、[主题](crates/keytao-theme/README.md)
- 实现说明：[通用层](docs/ime-common-layer.md)、[Linux](crates/keytao-linux-ime/IMPL.md)、[macOS](crates/keytao-macos-ime/IMPL.md)、[Windows](crates/keytao-windows-ime/IMPL.md)、[Android](flutter_app/android/app/IMPL.md)、[iOS](crates/keytao-ios-ime/IMPL.md)

## 许可证

本项目以 [MIT](LICENSE) 许可证发布。第三方组件：

- librime：BSD-3-Clause，见 [crates/librime-sys/LICENSE-librime](crates/librime-sys/LICENSE-librime)。
- Easy English 由 Patrick 与 BlindingDark 开发。KeyTao 通过 CDN 分发上游的方案和词典，支持检查和手动更新，并通过 `easy_en.custom.yaml` 关闭外部分词器。[上游仓库](https://github.com/BlindingDark/rime-easy-en) · [LGPL-3.0 许可证](https://github.com/BlindingDark/rime-easy-en/blob/master/LICENSE)
