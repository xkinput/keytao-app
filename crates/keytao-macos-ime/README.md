# keytao-macos-ime

`keytao-macos-ime` 是 KeyTao 的 macOS IMKit 系统输入法 bundle，安装于 `/Library/Input Methods/KeyTao.app`，由 macOS 按需拉起，通过 `keytao-core-ffi` 接入通用输入引擎（librime 与 `libjd-engine`），并附带离线语音助手 `keytao-voice`。

跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)，协议细节、契约与踩坑记录见 [IMPL.md](IMPL.md)。

## 整体流程

入口在 `Sources/KeyTaoIME/main.swift`：

1. 先处理子命令：输入源管理（`--register-input-source`、`--enable-input-source`、`--select-input-source`、`--disable-legacy-input-sources`、`--list-input-sources`、`--stop-input-method`）、主题刷新（`--refresh-theme`）、辅助功能权限（`--check-accessibility`、`--request-accessibility`），以及隔离部署/预览子进程（`--deploy`、`--reload`、`--preview-candidates`）。
2. 检查输入引擎开关（`keytao_engine_enabled_at`）；关闭时禁用输入源并退出。
3. 正常启动时注册 `IMKServer`，将 `NSApplication` 设为 `.accessory`，启动 `KeyTaoRuntime.shared.start()` 并进入 run loop。
4. `KeyTaoRuntime`（`EngineInit.swift`）声明 UI 能力、注入主题路径，在后台队列调用 `keytao_init(userDir, sharedDir)` 加载已部署数据，不阻塞 IMK 回调线程。
5. macOS 为每个输入上下文创建 `KeyTaoInputController`（`InputController.swift`），按需持有独立 `ImeRuntimeSession`（不活跃的 controller 最多缓存 4 个 session）。
6. 按键经 `NSEvent` 转成 X11 keysym + Rime modifier mask，依次过语音/AI 快捷键、bypass 判定（`keytao_key_policy_should_bypass`）、Enter 路径（`keytao_session_process_enter_json`）或常规按键路径（`keytao_session_process_key_with_panel_json`）。
7. 收到状态 JSON 后解成 `KeyTaoImeState`，按顺序执行提交（含行内纠错）、marked text 更新，以及候选窗、模式提示、云联想/纠错卡渲染。
8. 主 App 部署后写入 `~/Library/keytao/keytao-ime.reload`，`KeyTaoRuntime` 通过 `DispatchSource` 监听变化并调用 `keytao_reload_if_stamp_changed()` 刷新 runtime。

## 架构简图

```mermaid
flowchart TD
    App["Flutter 主 App<br/>crates/keytao-app-bridge/src/api/core.rs"]
    Stamp["reload stamp<br/>~/Library/keytao/keytao-ime.reload"]
    Main["入口<br/>Sources/KeyTaoIME/main.swift"]
    TIS["输入源管理<br/>InputSourceInstaller.swift"]
    IMK["IMKServer<br/>ink.rea.inputmethod.keytao_Connection"]
    Controller["KeyTaoInputController<br/>InputController.swift"]
    RuntimeSwift["KeyTaoRuntime<br/>EngineInit.swift"]
    FFI["C ABI<br/>crates/keytao-core-ffi/src/lib.rs"]
    Core["通用层 keytao-core<br/>ImeRuntime / librime / libjd-engine"]
    Voice["VoiceDictationCoordinator<br/>System Speech / keytao-voice"]
    Panels["AppKit 浮窗<br/>CandidatePanel / ModeIndicator / AiAssistant / VoiceBar"]
    Client["macOS 宿主应用<br/>IMKTextInput"]

    App -->|"部署方案"| Core
    App -->|"部署后写入"| Stamp
    Main --> TIS
    Main --> IMK
    IMK -->|"每上下文"| Controller
    Main --> RuntimeSwift
    RuntimeSwift -->|"keytao_init / reload"| FFI
    Stamp -->|"DispatchSource 监听"| RuntimeSwift
    Controller -->|"keysym + modifiers"| FFI
    FFI --> Core
    Core -->|"状态 JSON + UI Model"| Controller
    Controller -->|"语音快捷键"| Voice
    Controller -->|"insertText / setMarkedText"| Client
    Controller --> Panels
```

## 模块概览

| 区域 | 主要文件（均在 `Sources/KeyTaoIME/`） | 职责 |
| --- | --- | --- |
| 入口与安装 | `main.swift`、`InputSourceInstaller.swift`、`ExecutableUpdateGuard.swift` | CLI 子命令、`IMKServer` 启动、TIS 注册/启停、升级后空闲自退 |
| 运行时与状态 | `EngineInit.swift`、`ImeState.swift`、`DeploymentHintPolicy.swift` | 目录解析、后台初始化、reload/部署/Lua 请求监听、状态 JSON 解码 |
| 输入控制与策略 | `InputController.swift`、`InputContextGeneration.swift`、`MarkedTextPolicy.swift`、`ModifierKeyPolicy.swift`、`ChordKeyPolicy.swift`、`InlineCorrection.swift`、`AccessibilityPermissionHelper.swift` | 按键分发、session 生命周期、marked text、重入保护、行内纠错与辅助功能引导 |
| 主题与候选 UI | `ImeTheme.swift`、`ThemeFont.swift`、`PanelBackdrop.swift`、`GlassBackdropPolicy.swift`、`CandidatePanel.swift`、`CloudCardLayout.swift`、`CandidateWordContext.swift`、`ModeIndicatorPanel.swift` | 通用主题加载、平铺/磨砂/Liquid Glass 材质、候选窗与右键词条菜单、云卡片、模式提示 |
| AI 与语音 | `AiAssistantPanel.swift`、`AiShortcutPolicy.swift`、`VoiceDictationCoordinator.swift`、`VoiceEngines.swift`、`VoiceAudioRecorder.swift`、`VoiceStateMachine.swift`、`VoiceBarPanel.swift`、`VoiceBarLayout.swift`、`VoiceObjCBridge.m` | AI 润色/翻译与边输边译/润色浮窗、系统语音识别与 `keytao-voice` 离线听写 |

## 主题配置

候选窗、模式提示与浮窗样式由通用主题层 `keytao-theme` 驱动：

- 内置默认主题：`crates/keytao-theme/default-theme.yaml`（构建后打包为 bundle 内 `default-theme.yaml`）
- 用户覆盖主题：`~/Library/keytao/theme.yaml`
- 开发调试覆盖：`KEYTAO_IME_THEME_PATH=/path/to/theme.yaml`

用户只需覆盖需要修改的字段；完整字段与材质规范见 [theme-spec.md](../../docs/theme-spec.md)。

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

完整发行包从仓库根目录构建（支持 `--all-archs` 或 `--arch universal|arm64|x86_64`）：

```sh
scripts/build-macos.sh
scripts/verify-macos-pkg.sh target/keytao-macos-pkg/keytao-app-<version>-macos.pkg
```

产物位于 `target/keytao-macos-pkg/`：默认生成 universal `pkg`/`dmg`；`--all-archs` 额外生成 `arm64` 与 `x86_64` 安装包。发行 DMG 内含同时安装 `/Applications/KeyTao.app` 与 `/Library/Input Methods/KeyTao.app` 的 pkg，安装后无需注销。两个 bundle 均携带 `librime`、`rime-plugins`（Lua、Octagram、`ime_lm`）和 `libjd-engine`；输入法 bundle 额外携带 `keytao-voice`；基础 `rime-data` 与 OpenCC 数据仅随主 App 分发。

本机安装与检查：

```sh
sudo installer -pkg target/keytao-macos-pkg/keytao-app-<version>-macos.pkg -target /
[ -d "/Applications/KeyTao.app" ] && [ -x "/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" ]
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --list-input-sources
open -a KeyTao
```

仅调试输入法 bundle 或运行纯 Swift 单元测试 / FFI 冒烟：

```sh
crates/keytao-macos-ime/build.sh --skip-pkg
crates/keytao-macos-ime/install.sh --release
crates/keytao-macos-ime/test-input-context.sh
```

更多测试脚本见 `crates/keytao-macos-ime/test-*.sh` 与 `crates/keytao-macos-ime/smoke.sh`。

常用路径与标识：

- 输入法 bundle：`/Library/Input Methods/KeyTao.app`
- 用户数据目录：`~/Library/keytao`
- 用户主题：`~/Library/keytao/theme.yaml`
- reload stamp：`~/Library/keytao/keytao-ime.reload`
- 运行日志：`~/Library/keytao/log`
- bundle id：`ink.rea.inputmethod.keytao`
- 主输入源 id：`ink.rea.inputmethod.keytao.Hans`
