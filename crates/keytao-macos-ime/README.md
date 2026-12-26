# keytao-macos-ime

`keytao-macos-ime` 是 KeyTao 的 macOS IMKit 系统输入法 bundle。它安装到 `/Library/Input Methods/KeyTao.app`，由 macOS 按需启动，并通过 `keytao-core-ffi` 接入通用 librime 层。

跨平台通用契约先看 [输入法通用层实现规范](../../docs/ime-common-layer.md)，完整 macOS 实现细节看 [IMPL.md](IMPL.md)。

## 当前实现逻辑

macOS 入口是 `Sources/KeyTaoIME/main.swift`：

1. 处理输入源注册命令，例如 `--register-input-source`、`--enable-input-source`、`--select-input-source`。
2. 正常启动时创建 `IMKServer`，设置 `NSApplication` 为 accessory app 并进入 run loop。
3. macOS 为每个输入上下文创建 `KeyTaoInputController`。
4. 进程启动时 `KeyTaoRuntime.start()` 声明 UI 能力、注入主题路径，并在后台队列上调用 `keytao_init(userDir, sharedDir)`——只加载 App 已部署的 librime 数据，不在输入法进程中执行部署，也不在 IMK 回调线程上阻塞。
5. 每个 controller 创建独立 `keytao_create_session()`；runtime 尚未就绪时先放行按键，就绪后由通知补建。
6. `handle(_:client:)` 把 `NSEvent` 转成 X11 keysym + Rime modifier mask（文本→keysym 走 `keytao_text_to_keysym()`），bypass 判定走 `keytao_key_policy_should_bypass()`，Enter 走 `keytao_session_process_enter_json()`，其余走 `keytao_session_process_key_json()`。
7. FFI 返回状态 JSON，controller 解成 `KeyTaoImeState`，按顺序提交 `committed`、设置分段 marked text、按 `candidatePanel` / `modeHint` 更新候选窗和中英提示。
8. App 部署后写 `~/Library/keytao/keytao-ime.reload`，输入法用 `DispatchSource` 监听该文件（激活时再兜底检查一次），调用 `keytao_reload_if_stamp_changed()`，由通用 runtime 刷新 session。

## 通用层与 librime 位置

- macOS IMK 入口：`crates/keytao-macos-ime/Sources/KeyTaoIME/main.swift`
- runtime 启动、目录解析、reload 监听：`Sources/KeyTaoIME/EngineInit.swift`
- 状态 JSON 的 Swift DTO 与偏移换算：`Sources/KeyTaoIME/ImeState.swift`
- 按键、preedit、候选状态应用：`Sources/KeyTaoIME/InputController.swift`
- AppKit 候选窗：`Sources/KeyTaoIME/CandidatePanel.swift`
- AppKit 模式提示：`Sources/KeyTaoIME/ModeIndicatorPanel.swift`
- FFI 契约手动冒烟：`Smoke/main.swift` + `smoke.sh`
- C FFI：`crates/keytao-core-ffi/src/lib.rs`，per-session API 复用 `ImeRuntimeSession`
- 通用 librime runtime/wrapper：`crates/keytao-core/src/runtime/` / `crates/keytao-core/src/rime/`
- librime 调用点：`keytao_core::deploy()` 里的 `setup()`、`initialize()`、`full_deploy_and_wait()`，以及 `Engine::process_key_result()` 里的 `session.process_key(KeyEvent::new(...))`

macOS IMK 层只是 AppKit/InputMethodKit adapter：Swift 通过 FFI 创建 session、发送 X11 keysym + Rime modifier mask、接收状态 JSON，不直接访问 librime context/menu/status，也不自己实现候选 label、高亮和翻页可用性。

## Mermaid 简图

```mermaid
flowchart TD
    App["Flutter App<br/>crates/keytao-app-bridge/src/api/core.rs"]
    Stamp["reload stamp<br/>~/Library/keytao/keytao-ime.reload"]
    Main["IMK app entry<br/>Sources/KeyTaoIME/main.swift"]
    TIS["Input source registration<br/>InputSourceInstaller.swift"]
    IMK["IMKServer<br/>ink.rea.inputmethod.keytao_Connection"]
    Controller["KeyTaoInputController<br/>InputController.swift"]
    EngineInit["EngineInit.swift<br/>resolve user/shared dir"]
    FFI["C ABI<br/>crates/keytao-core-ffi/src/lib.rs"]
    Runtime["ImeRuntime / ImeRuntimeSession<br/>keytao-core"]
    Core["通用层 keytao-core<br/>Engine wrapper"]
    Librime["librime dylib<br/>setup / initialize / process_key"]
    State["状态 JSON / ImeState<br/>committed / preedit / candidatePanel / modeHint"]
    CandidatePanel["CandidatePanel.swift<br/>AppKit NSPanel"]
    ModeHint["ModeIndicatorPanel.swift<br/>AppKit HUD"]
    Client["macOS client app<br/>IMKTextInput"]

    App -->|"安装方案 + deploy"| Core
    App -->|"部署后写入"| Stamp
    Main --> TIS
    Main --> IMK
    IMK -->|"每个输入上下文"| Controller
    Controller -->|"KeyTaoRuntime.start"| EngineInit
    EngineInit -->|"keytao_init(user, shared)"| FFI
    FFI --> Runtime
    Runtime --> Core
    Core --> Librime
    Stamp -->|"DispatchSource 文件监听"| EngineInit
    EngineInit -->|"keytao_reload_if_stamp_changed()"| FFI
    Controller -->|"NSEvent -> X11 keysym + modifiers"| FFI
    FFI -->|"keytao_session_process_key_json"| Runtime
    Runtime --> Core
    Librime --> Core
    Core --> FFI
    FFI --> State
    State --> Controller
    Controller -->|"insertText / setMarkedText"| Client
    Controller --> CandidatePanel
    Controller --> ModeHint
```

## 平台职责

| 模块 | 文件 | 职责 |
| --- | --- | --- |
| IMK 入口 | `Sources/KeyTaoIME/main.swift` | 命令行注册入口、创建 `IMKServer`、启动 accessory run loop |
| 输入源管理 | `Sources/KeyTaoIME/InputSourceInstaller.swift` | TIS 注册、启用、选择、禁用旧输入源 |
| engine 初始化 | `Sources/KeyTaoIME/EngineInit.swift` | 解析用户目录/共享目录、后台初始化 runtime、声明 UI 能力、监听 reload stamp |
| 输入控制器 | `Sources/KeyTaoIME/InputController.swift` | 按键转换、session 生命周期、提交文本、marked text、候选选择、Shift 切换 |
| 主题 | `Sources/KeyTaoIME/ImeTheme.swift` | 通过 `keytao-core-ffi` 读取通用主题 JSON，输出候选窗/模式提示样式 |
| 状态 DTO | `Sources/KeyTaoIME/ImeState.swift` | 解码 FFI 状态 JSON（含 `candidatePanel` / `modeHint`）、Unicode 标量 → UTF-16 换算 |
| 候选窗 | `Sources/KeyTaoIME/CandidatePanel.swift` | 把 `CandidatePanelModel` 映射到 AppKit `NSPanel`：候选展示、点击选词、翻页按钮、主题渲染 |
| 模式提示 | `Sources/KeyTaoIME/ModeIndicatorPanel.swift` | 中/英提示和主题渲染 |
| FFI | `crates/keytao-core-ffi/src/lib.rs` | 给 Swift 暴露 per-session C ABI，并复用 `ImeRuntimeSession` |
| 通用层 | `crates/keytao-core/src/` | librime deploy/runtime/session/state wrapper |

## 数据流

```text
NSEvent
  -> KeyTaoInputController
  -> X11 keysym + Rime modifier mask (keytao_text_to_keysym)
  -> keytao_key_policy_should_bypass / keytao_session_process_enter_json / keytao_session_process_key_json
  -> keytao-core::ImeRuntimeSession
  -> keytao-core::Engine
  -> librime session.process_key()
  -> 状态 JSON (ImeState + CandidatePanelModel + ModeHintModel)
  -> KeyTaoImeState
  -> insertText / setMarkedText / CandidatePanel / ModeIndicatorPanel
```

## 主题配置

macOS IME 的候选窗和中英模式提示已经接入配置文件主题：

- 内置默认主题：`crates/keytao-theme/default-theme.yaml`，构建后位于 bundle 的 `Contents/Resources/default-theme.yaml`
- 用户覆盖主题：`~/Library/keytao/theme.yaml`
- 开发调试覆盖：`KEYTAO_IME_THEME_PATH=/path/to/theme.yaml`

用户主题只需要写要覆盖的字段；输入法会调用 Rust 通用主题层先加载内置默认主题，再覆盖用户配置并输出 normalized JSON。主题支持候选窗横向/纵向、背景色、圆角、边框、阴影、padding、gap、字号、字体、候选项选中/hover/comment/label 颜色、翻页按钮、中英模式提示尺寸和持续时间。主题文件变更后，下次候选窗或模式提示刷新会重新读取。

竖排示例：

```yaml
panel:
  orientation: vertical
  maxWidth: 320
candidate:
  maxWidth: 280
  separatorVisible: true
font:
  size: 19
```

## 构建与排查

完整 macOS 发行包从仓库根目录构建：

```sh
scripts/build-macos.sh
scripts/verify-macos-pkg.sh target/keytao-macos-pkg/keytao-app-<version>-macos.pkg
```

产物：

- `target/keytao-macos-pkg/keytao-app-<version>-macos.pkg`
- GitHub Release 发布 `keytao-app-<version>-macos-arm64.dmg`、`keytao-app-<version>-macos-x86_64.dmg`，并为旧更新器保留 universal 的 `keytao-app-<version>-macos.dmg`。运行 `scripts/build-macos.sh --all-archs` 可同时生成三种 DMG 及对应 pkg。

测试安装：

```sh
sudo installer -pkg target/keytao-macos-pkg/keytao-app-<version>-macos.pkg -target /
```

安装后无需注销；打开 KeyTao 手动安装方案并点击“部署”。随后可继续检查：

```sh
test -d "/Applications/KeyTao.app"
test -x "/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME"
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --list-input-sources
open -a KeyTao
```

如果只是单独调试输入法 bundle，可以继续使用开发脚本：

```sh
crates/keytao-macos-ime/build.sh --skip-pkg
crates/keytao-macos-ime/install.sh --release
```

正式发行的 DMG 内含同时安装主 App 和系统输入法 bundle 的 pkg。安装后无需注销。两个 bundle 均保留 `librime`、`rime-plugins` 和 `libjd-engine`，基础 `rime-data` 及其中的 OpenCC 数据由主 App 提供。

常用路径：

- 输入法 bundle：`/Library/Input Methods/KeyTao.app`
- 用户数据目录：`~/Library/keytao`
- 用户主题：`~/Library/keytao/theme.yaml`
- reload stamp：`~/Library/keytao/keytao-ime.reload`
- bundle id：`ink.rea.inputmethod.keytao`
- 主输入源 id：`ink.rea.inputmethod.keytao.Hans`
