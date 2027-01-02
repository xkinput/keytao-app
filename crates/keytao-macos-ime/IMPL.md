# macOS IME 实现说明

本文记录 `crates/keytao-macos-ime` 的 macOS IMKit/TIS 契约、打包约束与已知踩坑，面向修改代码的开发者。概览与常用命令见 [README.md](README.md)，跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)。

## 位置、标识与元数据

- 输入法 bundle：`/Library/Input Methods/KeyTao.app`
- bundle id：`ink.rea.inputmethod.keytao`（主输入源 `ink.rea.inputmethod.keytao.Hans`，历史遗留 id 见 `KeyTaoInputSource.legacyModeIDs`）
- IMK connection name：`ink.rea.inputmethod.keytao_Connection`（须与 `CFBundleIdentifier` 匹配，`scripts/verify-macos-pkg.sh` 强制校验）
- controller / delegate class：`KeyTaoIME.KeyTaoInputController`
- 默认用户数据目录：`~/Library/keytao`（刻意不探测鼠须管的 `~/Library/Rime`）

`Resources/Info.plist` 关键键：

- `LSMinimumSystemVersion=13.0`、`LSUIElement=true`、`LSBackgroundOnly=false`
- `TICapsLockLanguageSwitchCapable=true`（中/英键交由系统按键盘设置切换输入源）
- `KeyTaoSupportsInputMethodShutdown=true`（供主 App 的 `set_input_engine_enabled` 判断是否支持优雅启停）
- `NSMicrophoneUsageDescription`、`NSSpeechRecognitionUsageDescription`（语音输入权限文案，`verify-macos-pkg.sh` 强制校验）

`dev.entitlements.plist` 声明：`app-sandbox=false`、`cs.disable-library-validation=true`、`device.audio-input=true`。`keytao-voice` 辅助可执行文件**不得**携带任何 entitlement，但必须开启 hardened runtime（`--options runtime`）且只链接系统库（`/usr/lib/`、`/System/`）。

## 构建与打包约束

### IME-only 开发构建（`build.sh` / `install.sh`）

`crates/keytao-macos-ime/build.sh`（支持 `--release | --debug`、`--skip-pkg`、`--use-app-rime-data`）构建 universal（`arm64` + `x86_64`）的 `libkeytao_core_ffi.dylib`、`keytao-voice` 与 `KeyTaoIME`（含 `VoiceObjCBridge.m`），打包 `librime*.dylib`、`rime-plugins`、`libjd-engine.dylib`、`default-theme.yaml`，默认生成仅含 IME 的 `KeyTao.pkg`。`install.sh` 调用 `build.sh` 后通过 `installer` 装到 `/Library/Input Methods/KeyTao.app` 并刷新 LaunchServices / TIS。

版本号只取根 `Cargo.toml` 的 `[workspace.package].version`：`CFBundleShortVersionString` 写完整版本串，`CFBundleVersion` 剥离非数字字符（如 `1.2.1-alpha.42` → `1.2.1.42`）以供 Installer 的 `BundleIsVersionChecked=true` 比较升级。

### 完整发行包（`scripts/build-macos.sh` / `scripts/verify-macos-pkg.sh`）

1. 调用 `build.sh --release --skip-pkg --use-app-rime-data` 构建 IME，使基础 `rime-data` 只随主 App 分发。
2. 构建 Flutter 主 App，再通过 `scripts/build-macos-ime-lm.sh` 构建 `librime-ime-lm.dylib` 并与 `librime-octagram.dylib`、`librime-lua.dylib`、`libjd-engine.dylib` 一起装入两个 bundle。
3. 支持 Developer ID 签名（`KEYTAO_CODESIGN_IDENTITY` / `KEYTAO_INSTALLER_IDENTITY`）与 `notarytool` 公证装订。
4. `arm64` 安装包生成 `preinstall` 拒绝在非 Apple Silicon 机器上安装。
5. `postinstall` 停止 `keytao-voice`、`KeyTaoIME`、`imklaunchagent`、`TextInputMenuAgent`，执行 `lsregister`、清理 quarantine/provenance xattr，调用 `--register-input-source` / `--disable-legacy-input-sources` / `--enable-input-source` / `--select-input-source`，并在控制台用户会话下执行 `--register-input-source`、`--refresh-theme` 与打开主 App（命令行安装时跳过打开）。
6. 规则：
   - **禁止** `killall cfprefsd`（会中断系统偏好守护进程并丢失在途写入）。
   - 安装包**不得**要求注销或重启（`PackageInfo` 无 `postinstall-action`）；升级后运行中的 IME 靠 `KeyTaoExecutableUpdateGuard` 在所有 controller 均非活跃且无 composition/marked text 时于 `deactivateServer` 退出，由系统下次激活时拉起新版。
   - `verify-macos-pkg.sh` 校验每个架构的 `KeyTaoIME` 均含 `_OBJC_CLASS_$_NSGlassEffectView`（需 Xcode 26 及以上编译以保留原生 Liquid Glass）。

## 命令行入口（`main.swift`）

在进入 `IMKServer` run loop 前，`main.swift` 按参数分发：

- `--check-accessibility` / `--request-accessibility`：查询或申请辅助功能 / PostEvent 权限。
- `--deploy` / `--reload`：以 `QOS_CLASS_UTILITY` 运行 `keytao_run_deploy_child_main()` 隔离部署子进程。
- `--preview-candidates`：运行 `keytao_run_preview_child_main()` 主题预览子进程。
- `--register-input-source` / `--enable-input-source [root]` / `--select-input-source` / `--disable-legacy-input-sources` / `--list-input-sources` / `--stop-input-method [root]`：TIS 输入源管理。带 `root` 参数时通过 `managesSystemProfile(root)` 校验只操作已安装的默认系统配置。
- `--refresh-theme`：调用 `ImeThemeManager.shared.refreshInstalledTheme()` 刷新内置主题编译缓存。

无子命令启动时先检查 `inputEngineEnabled()`（`keytao_engine_enabled_at`）；关闭则禁用 KeyTao 输入源并直接退出。

## 进程启动、目录与重载（`EngineInit.swift`）

### 目录解析

- **用户目录**（`resolveUserDataDir`）：优先环境变量 `KEYTAO_RIME_USER_DATA_DIR`（须含 `keytao.schema.yaml` 或 `build/keytao.schema.yaml`），否则 `~/Library/keytao`。
- **共享目录**（`resolveSharedDataDir`）：依次检查 `KEYTAO_RIME_SHARED_DATA_DIR`、`RIME_SHARED_DATA_DIR`、`RIME_DATA_DIR`，再依次查找 `/Applications/KeyTao.app/Contents/Resources/rime-data`、`/Applications/KeyTao.app/Contents/SharedSupport`、自身 bundle 内 `rime-data` / `SharedSupport`、`/Library/Input Methods/KeyTao.app/...`、Squirrel、Homebrew 路径；均要求存在 `default.yaml`。主 App 缺失共享数据时会在候选区展示 `缺少键道输入法资源，请重新安装键道 App`。

### 异步初始化与监听

`handle(_:client:)` 是宿主同步 IPC，librime 初始化、部署检测与文件 I/O 一律不在 IMK 回调线程执行：

1. `KeyTaoRuntime.start()` 同步注册 `keytao_set_state_callback`（异步云联想/纠错到达时发 `stateDidChangeNotification`）、声明 UI 能力 `keytao_set_ui_capabilities(true, true, true, true, true, false)`、调用 `ImeThemeManager.shared.installThemeSources()`、监听 `NSWorkspace.willSleepNotification`（睡眠前释放空闲 spare session）。
2. `queue`（utility 队列）执行 `initializeEngine()`，失败后按 2 秒退避重试；未就绪期间 controller 放行按键并异步触发 `requestInitialization()`。
3. **reload 监听**（`startWatchingReloadStamp`）：reload 路径通过 `keytao_reload_stamp_path_at(userDir)` 取得。stamp 文件已存在时用 `DispatchSource`（`O_EVTONLY`）**监听文件本身**（主 App 会原地重写 stamp，不会触发父目录事件）；首次部署前文件尚不存在时监听用户目录，事件到达后重建监听。同时监听 `runtime/` 迁移目录并在 `activateServer` 异步检查一次。检测与执行走 `keytao_reload_if_stamp_changed()`，成功后预热并广播 `didReloadNotification`。
4. **部署与 Lua 请求**（`deploymentQueue`）：监听 `build/` 目录更新部署提示（`DeploymentHintPolicy`），并通过 `DispatchSourceUserDataOr`（每次引擎调用后合并触发）+ 5 秒兜底定时器消费 `keytao_claim_lua_action_url` 与 `keytao_claim_redeploy_request`。
5. **手动重部署**（`reloadNow`）：仅支持默认 `~/Library/keytao`，通过 `keytao_run_deploy_child()` 在子进程完成部署后再 `keytao_reload()`。
6. **停用引擎**（`stopIfDisabled`）：检测到引擎被主 App 关闭后，在主线程提交在途组字并收起浮窗，释放 spare session、刷出日志后调用 `NSApp.terminate(nil)`。

## Session 池与浮窗生命周期（`InputController.swift`）

- IMKit 会长期保留各窗口/标签页的 controller。为防止内存与 CoreAnimation backing store 线性增长：
  - 失活的 controller 最多在 `inactiveSessionControllers` 中保留 4 个 session（`maxRetainedInactiveSessions = 4`），超出后淘汰最早的 session；活跃时通过 `ensureSession()` 懒恢复并调用 `keytao_set_focused_session()`。
  - `CandidatePanel`、`ModeIndicatorPanel`、`AiAssistantPanel`、`AiLiveBarPanel` 均为进程级单例，由当前持有者控制显隐与回调。
- 宿主调用（`insertText`、`setMarkedText`、client getter）可能同步重入取消、失焦或重载。`InputContextGeneration` 为每次上下文切换递增代次，宿主回调返回后复核代次，过期 `apply` 不得恢复已取消的预编辑或候选窗；marked-text 所有权与 `lastModifierFlags` 均在调用宿主前更新。
- 候选面板隐藏时清空全部回调闭包；候选与翻页 action 均校验可见性与所属窗口，防止已移除控件操作新列表。

## 按键与修饰键契约

1. `recognizedEvents` 声明 `keyDown | keyUp | flagsChanged`（`keyUp` 用于语音听写与 `chordComposer`）。不声明 `leftMouseDown`，因此不接入点击组字区外自动提交。
2. 拦截优先级：`VoiceDictationCoordinator` → AI 快捷键（`AiAssistantPanel` / `AiLiveBarPanel`，`IsSecureEventInputEnabled()` 时禁用）→ 部署提示阻塞检查 → Command 组合提前放行 → 无法映射键（`keyval == 0`）先提交再放行 → `keytao_key_policy_should_bypass()` → Enter / 常规按键。
3. **已知偏离（Command 组合）**：`modifiers & Super != 0` 提前放行，避免系统快捷键在组字时被 Rime 吞掉。非组字状态下，Cmd+Backspace / Cmd+ForwardDelete / Cmd+Z 调用 `keytao_session_discard_prediction_after_delete()`，其余 Cmd 组合清预测上下文。
4. 特殊键映射覆盖 Return、`XK_KP_Enter`（`0xff8d`）、`XK_KP_Decimal`（`0xffae`）、Backspace、Delete、Escape、Space、方向键、Home/End、PageUp/PageDown、Tab、F1–F35（`0xffbe + offset`）；其余字符由 `keytao_text_to_keysym()` 转换（无 Ctrl/Option/Cmd 时用 `event.characters`，有组合修饰时用 `charactersIgnoringModifiers`）。
5. bypass 放行前先清理孤立的预测占位符与预测弹窗，并调用 `keytao_session_key_left_to_application()` 通知核心更新输入习惯与预测状态。
6. Enter（无 Ctrl/Alt）走 `keytao_session_process_enter_json()`；其余按键走 `keytao_session_process_key_with_panel_json()`（传入候选窗当前可见性与是否竖排）。
7. **并击释放**（`ChordKeyPolicy.swift`）：IMKit 不保证稳定投递可打印键的 `keyUp`，`KeyTaoChordReleaseTracker` 记录已消费的并击按键，配合 8 ms `Timer` 轮询 `CGEventSource.keyState(.combinedSessionState, key:)` 补发 `rimeReleaseMask` 释放事件。
8. **独立修饰键轻点**（`ModifierKeyPolicy.swift`）：`handleFlagsChanged()` 跟踪左右 Shift / Control / Option 的 500 ms 内独立轻点（兼容部分客户端 Shift 抬起时报 `keyCode == 0`），通过 `keytao_session_process_modifier_tap_json()` 交给核心；Caps Lock 直接放行给系统。

## Marked Text、顶功顺序与行内纠错

### 应用顺序（`apply(_:to:theme:)`）

顶功可在同一次状态返回 `committed` 与新 `preedit`，顺序不可打乱：

1. 若 `state.committed` 非空：
   - `state.deleteBefore > 0` 走 `applyCorrection()` 行内纠错。
   - 否则若已有 marked text 先 `clearMarkedText(preserveCursorRect: true)`，再 `client.insertText(committed, replacementRange: NSNotFound)`。
2. 首次建立 composition / 预测候选时，先采集一次光标锚点（部分客户端写入 marked text 后会返回无效 rect）。
3. 调用 `updateMarkedText()` 更新预编辑。
4. 更新 `hasComposition` / `englishMode` / `asciiMode` / `chordComposer`，并刷新候选窗、部署提示与 `switchHint` 模式提示。

### Marked Text 策略与偏移换算

- `ImeState` 的 `cursor` / `selStart` / `selEnd` 单位为 **Unicode 标量偏移**，IMKit 的 `NSRange` 为 UTF-16；`String.keytaoUtf16Offset(fromCharacterOffset:)` 在 Swift 内直接遍历 `unicodeScalars` 换算，不跨 FFI。
- `KeyTaoMarkedTextPolicy` 决定客户端 marked text 形态：
  - 嵌入模式且有预编辑时：按 `[0, selStart)`（`kTSMHiliteConvertedText`）、`[selStart, selEnd)`（`kTSMHiliteSelectedRawText`）、`[selEnd, end)`（`kTSMHiliteRawText`）三段标注；开启隐藏候选窗且非包切换器时显示 `commitPreview`。
  - 浮窗预编辑、纯候选菜单（如 F4）或预测弹窗时：写入零宽空格 `\u{200B}` 作为占位 marked text，确保 AppKit / Chromium / Electron / WebKit 将导航键与回车交给输入法处理。

### 会话结束

`commitComposition(_:)` 与 `deactivateServer(_:)` 走 `endComposition(commit: true)`（调 `keytao_session_commit_composition_json`）；`cancelComposition()` 走 `endComposition(commit: false)`（调 `keytao_session_clear_composition_json`，不调用 `super`）。`hidePalettes()` 收起候选窗与模式提示后再调 `super`。

### 行内纠错（`InlineCorrection.swift`）

当云/本地纠错返回 `deleteBefore > 0` 时，先计算 `replaceOriginal` 与 `committed` 的最小差异后缀：

- **原生 AppKit / WebKit**：通过 `client.attributedSubstring(from:)` 校验原文后，以 `client.insertText(_:replacementRange:)` 原子替换；若事后检测到客户端实际执行了追加而非替换，则把该 bundle id 缓存到 `backspaceReplacementHostCache`。
- **Chromium / Electron / Qt / Flutter / JetBrains 等非原生宿主**：需要辅助功能 / PostEvent 权限（`CGPreflightPostEventAccess()`，缺失时通过 `AccessibilityPermissionHelper` 引导授权）；GUI 宿主发送 `Shift+Left` 选区 + 分块 Unicode `CGEvent`，终端宿主发送 `Backspace` + Unicode `CGEvent`。合成事件打上 `0x4B544352`（`KTCR`）标签，在 `handle(_:client:)` 中直接放行不打断自身替换流程。

## 浮窗 UI、主题与光标定位

- **候选窗**（`CandidatePanel.swift`）：borderless nonactivating `NSPanel`，消费 `CandidatePanelModel` 手工计算布局（不使用 `NSStackView`），支持横/竖排、点击选词、翻页按钮、鼠标 hover（`NSTrackingArea`）、右键词条菜单（编辑/插入/置顶/隐藏词条及忘记习惯联想）以及云联想/纠错卡片（`CloudCardLayout.swift`）。
- **材质与 Liquid Glass**（`PanelBackdrop.swift`、`GlassBackdropPolicy.swift`）：支持 `flat`、`frosted` 与 `liquid`（macOS 26 原生 `NSGlassEffectView`），按背景透明度与前景色自动计算 tint alpha 与明暗玻璃策略。
- **模式提示**（`ModeIndicatorPanel.swift`）：复用 `PanelBackdrop`，默认尺寸 `38×30`、持续 `0.75s`（均来自 `crates/keytao-theme/default-theme.yaml`），文案来自 `ModeHintModel.text`。
- **窗口层级与空间**：候选窗与模式提示均设置 `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`、通过 `orderFrontRegardless()` 展示，层级取 `max(client.windowLevel() + 1, .popUpMenu)`。
- **光标定位**（`resolveCursorRect(for:)`）：按 `attributes(forCharacterIndex:lineHeightRectangle:)` → `markedRange + lastPreeditCursor` → `selectedRange` → `range 0` 依次查询屏幕坐标，不做前台窗口 frame 坐标换算；过滤落在屏幕四角的缺省 rect，不可用时复用最近有效锚点或退回鼠标位置。
- **主题注入**（`ImeTheme.swift`）：通过 `keytao_set_theme_paths` 与 `keytao_set_system_color_scheme` 注入路径和 `NSApp.effectiveAppearance` 明暗，由 Rust `keytao-theme` 合并校验并输出 JSON；`ThemeFont.swift` 负责自定义字体文件加载与回退。

## AI 助手、语音听写与输入法菜单

- **输入法菜单**（`InputController.menu()`）：`AI 润色与翻译`、`边输边译`、`边输边润色`、`语音输入`（引擎可用时显示）、分隔线、`Redeploy KeyTao`、`Open KeyTao App`。快捷键标题由 `KeyTaoAiShortcutsStore` 动态刷新。
- **AI 助手**（`AiAssistantPanel.swift`、`AiShortcutPolicy.swift`）：提供模态润色/翻译面板与边输边译/润色条（`AiLiveBarPanel`），调用 `keytao_ai_transform_json()`；替换原文在原生宿主走 `insertText`，在非原生宿主通过辅助功能合成按键写回。
- **语音听写**（`VoiceDictationCoordinator.swift`、`VoiceEngines.swift`、`VoiceAudioRecorder.swift`、`VoiceStateMachine.swift`、`VoiceBarPanel.swift`）：进程级懒初始化，支持三种引擎（`system` 即 `SFSpeechRecognizer`，以及通过同目录 `keytao-voice` + `keytao_voice_*` FFI 运行的离线 `sensevoice` / `tinyasr`；`KEYTAO_VOICE_HELPER_PATH` 仅在 `DEBUG` 构建生效）。听写期间由 `SystemVoiceEventsObserver` 监听休眠、锁屏（`com.apple.screenIsLocked`）与用户会话切换并自动取消。

## App 对接点

主 App 通过 `crates/keytao-app-bridge/src/api/core.rs` 与 `crates/keytao-app-core/src/ime_status/macos.rs` 对接：

- `macos_ime_status`：检查 `/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME` 是否存在。
- `set_input_engine_enabled(enabled)`：加锁 `.keytao-macos-engine-control.lock`，写引擎开关，并在 `Info.plist` 含 `KeyTaoSupportsInputMethodShutdown=true` 时调用 `--enable-input-source` 或 `--stop-input-method`。
- `deploy_default`：部署后写入 `~/Library/keytao/keytao-ime.reload`。

## 测试与冒烟

- 纯 Swift 回归脚本（不依赖 IMKit 会话）：`crates/keytao-macos-ime/test-input-context.sh`、`test-session-eviction-reentrant.sh`、`test-ai-shortcuts.sh`、`test-chord-key-policy.sh`、`test-cloud-card-layout.sh`、`test-glass-backdrop.sh`、`test-accessibility-grant.sh`、`test-native-themes.sh`、`test-theme-font.sh`、`test-voice.sh`、`test-voice-ffi.sh`。
- 真实 librime FFI 契约冒烟（需指向用户目录副本）：

```sh
rsync -a --exclude log ~/Library/keytao/ /tmp/keytao-smoke-user/
crates/keytao-macos-ime/build.sh --release --skip-pkg
crates/keytao-macos-ime/smoke.sh /tmp/keytao-smoke-user
```

## 当前已知局限

- `macos_ime_status` 仅检查可执行文件是否存在，未校验 TIS 注册/启用状态、旧输入源残留或主 App 与 IME bundle 版本偏斜。
- IMK 层 `NSLog` 仍在系统日志中，主 App `read_debug_logs` 只聚合 `~/Library/keytao/log`。
- `InputContextPolicy` 敏感策略未单独接入：macOS 密码框由系统 secure event input 屏蔽第三方输入法；AI 与语音快捷键检查 `IsSecureEventInputEnabled()`，日志不输出按键内容或提交文本。
- 未接入滚轮翻页与点击组字区外自动提交。
