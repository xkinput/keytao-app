# iOS IME 实现说明

本文记录 `crates/keytao-ios-ime` 里的 iOS 系统键盘扩展前端实现，补充 iOS `UIInputViewController`、`UITextDocumentProxy`、App Group、移动端键盘配置、本地语音/手写/AI 能力与 C FFI 的平台差异。跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)。

## 代码地图

- `Package.swift`：SwiftPM 包（iOS 15+），由 `flutter_app/ios/Runner.xcodeproj` 的 `KeyTaoKeyboard` target 引入。
- `Sources/CKeytaoCore/module.modulemap`：向 Swift 暴露 `crates/keytao-core-ffi/include/keytao_core.h`。
- `flutter_app/ios/KeyTaoKeyboard/Info.plist` / `KeyTaoKeyboardPrincipalViewController.swift`：键盘扩展配置（`com.apple.keyboard-service`、`RequestsOpenAccess=true`、`PrimaryLanguage=zh-Hans`、`IsASCIICapable=true`）与 Objective-C 可见的薄 principal subclass。
- `Sources/KeyTaoIOSIME/KeyTaoKeyboardViewController.swift`：`UIInputViewController` 前端，负责生命周期、`UITextDocumentProxy` 提交/删除、宿主 traits、剪贴板、语音、手写、AI、加词卡片与内存回收。
- `Sources/KeyTaoIOSIME/KeyTaoIOSAppGroup.swift`：主 App 与扩展共用的 App Group 解析，定位共享用户目录及 `.keytao-input-habits` 备份排除。
- `Sources/KeyTaoIOSIME/KeyTaoIOSEngine.swift`：iOS engine facade、异步初始化/reload、能力位探测、方案/键盘/主题列表、方案 logo 加载与 `KeyTaoLog` 运行日志。
- `Sources/KeyTaoIOSIME/KeyTaoIOSKeyboardView.swift`：自绘键盘视图（CoreGraphics / CALayer + UIKit 控件），渲染键盘层、双行候选栏、内联 AI 条、功能面板、设置面板与 iOS 26+ Liquid Glass 效果。
- `Sources/KeyTaoIOSIME/KeyTaoIOSConfig.swift` / `KeyTaoIMEInteractionPolicy.swift` / `KeyTaoTouchRolloverStore.swift`：移动端键盘配置解析、四向滑动/长按备选/退格手势/光标手势/剪贴板策略与多指 rollover。
- `Sources/KeyTaoIOSIME/KeyTaoIOSFloatingLayout.swift` / `KeyTaoFloatingKeyboardInteraction.swift`：无 UIKit 依赖的浮动/单手键盘缩放契约、大屏手写高度计算（`KeyTaoHandwritingTallPadSizing`）与拖拽缩放交互。
- `Sources/KeyTaoIOSIME/KeyTaoIOSState.swift` / `KeyTaoIOSTheme.swift` / `KeyTaoIOSPressFx.swift` / `KeyTaoIOSPressFxLayer.swift` / `KeyTaoIOSTexture.swift` / `KeyTaoIOSKeySoundPlayer.swift` / `KeyTaoIOSTextMetrics.swift`：state/theme 解码、按压动效、纹理、按键音效与字形度量缓存。
- `Sources/KeyTaoIOSIME/KeyTaoCandidateAiRowModel.swift` / `KeyTaoIOSCloudBar.swift` / `KeyTaoIOSCloudPredictionClient.swift` / `KeyTaoIOSAiPanel.swift`：候选栏内联 AI 联想模型、云端联想客户端与润色/翻译面板。
- `Sources/KeyTaoIOSIME/KeyTaoIOSHandwritingModel.swift` / `KeyTaoIOSHandwritingPadView.swift` / `KeyTaoIOSHandwritingDownloader.swift`：手写协调状态机、手写板绘制与扩展内模型下载器。
- `Sources/KeyTaoIOSIME/KeyTaoIOSVoice.swift` / `KeyTaoIOSVoiceShared.swift`：扩展侧跨进程语音控制与 App Group 共享状态协议（与主 App `flutter_app/ios/Runner/KeyTaoVoiceService.swift`、`KeyTaoVoiceRecognizer.swift`、`KeyTaoVoiceCore.swift`、`KeyTaoVoiceOverlayWindow.swift` 配合）。
- `Sources/KeyTaoIOSIME/KeyTaoWordCardModel.swift` / `KeyTaoIOSWordCardView.swift` / `KeyTaoRimeSwitchPanel.swift` / `KeyTaoMnemonicHints.swift` / `KeyTaoIOSMemoryReminder.swift`：快捷加词卡片（含联网荐码）、Rime 开关面板、助记提示与习惯记忆提醒。
- `Sources/KeyTaoIOSIME/Resources/keytao_ios_ime.json`：内置 iOS 默认键盘配置，与 Android 默认配置同构。
- `flutter_app/ios/Runner/AppDelegate.swift` / `KeyTaoStoreKitBilling.swift`：主 App Flutter 通道与 StoreKit 2 计费（详见 [BILLING.md](../../flutter_app/BILLING.md)）。

## Apple 官方契约对齐点

- 扩展主类继承 `UIInputViewController`，`Info.plist` 声明 `NSExtensionPointIdentifier = com.apple.keyboard-service`。
- `needsInputModeSwitchKey` 为真时，`KeyTaoIOSKeyboardView.applyInputModeSwitchKey()` 保留或注入底行左侧的 🌐 键，并覆盖透明 `UIButton` 将 `handleInputModeList(from:with:)` 绑定到 `.allTouchEvents`（轻点切换下一键盘，长按弹出系统键盘列表）；不可用时回退 `advanceToNextInputMode()`。系统已提供切换入口时移除该键。
- 候选栏右端固定收起键盘按钮，调用 `dismissKeyboard()`；全高符号页隐藏候选栏时一并隐藏。
- 文本仅通过 `UITextDocumentProxy`（`insertText` / `deleteBackward` / `adjustTextPosition` 等）写入宿主；secure text input 与电话键盘等场景由系统强制切回系统键盘。
- 扩展默认无网络和共享容器访问权限；`RequestsOpenAccess=true` 下仍需用户在系统设置中开启「允许完全访问」，才能访问 App Group 共享方案/主题、网络（AI 面板与联想、手写下载、荐码）、触觉反馈、自定义按键音效、语音输入和系统剪贴板。
- 读取 `UIPasteboard` 前使用 `hasStrings` / `hasImages` 元数据预检，尽量避免不必要的系统粘贴提示。
- iOS 26+ 支持原生 Liquid Glass（`UIGlassEffect` / `UIGlassContainerEffect`），发布脚本 `scripts/build-flutter-ios.sh` 会校验对应符号已编入 `KeyTaoKeyboard`。

## 系统注册、App Group 与模拟器签名

Xcode 工程位于 `flutter_app/ios/Runner.xcworkspace`。`KeyTaoKeyboard` target 设置 `SKIP_INSTALL=YES`，随 `KeyTao.app/PlugIns/KeyTaoKeyboard.appex` 打包，静态链接 `libkeytao_core_ffi.a`（含 `librime.a` 与 `libjd-engine.a`）；`libkeytao_speech.a` 仅由主 App `Runner` 链接，键盘扩展绝不链接。

App Group 解析（`KeyTaoIOSAppGroup.resolve`）按以下顺序定位共享容器：

1. `Info.plist` 显式声明的 `KeyTaoAppGroupIdentifier`。
2. 默认 `group.ink.rea.keytao-app`，以及由主 App Bundle ID 推导的 `group.<appID>`。
3. 侧载工具写入的 `ALTAppGroups`（匹配默认组前缀）。
4. 读取主 App 与 `.appex` Mach-O 代码签名 entitlement，取两者共同授权的 `group.*` 交集（优先已存在 `keytao/` 子目录的容器）。

`librime-sys/build.rs` 按顺序查找 iOS runtime：`RIME_INCLUDE_DIR`/`RIME_LIB_DIR` → `KEYTAO_IOS_RIME_ROOT` → `vendor/librime/ios/<target>` → `vendor/librime/ios/{iphoneos-arm64,iphonesimulator-arm64,iphonesimulator-x86_64}`。存在 `lib/librime.a` 时默认静态链接（可用 `KEYTAO_RIME_LINK_KIND=static|dylib` 覆盖）。

Simulator 签名分流：`flutter_app/ios/Flutter/KeyTao.xcconfig`、`flutter_app/ios/KeyTaoKeyboard/KeyTaoKeyboard.xcconfig` 与 `flutter_app/ios/scripts/sign-keyboard.sh` 为 `iphonesimulator*` 使用空 entitlement plist，关闭 `CODE_SIGN_INJECT_BASE_ENTITLEMENTS`，采用 ad-hoc 手动签名（`-`），避免 CoreSimulator AMFI 因 ad-hoc 包带 restricted entitlement 拒载键盘扩展。真机继续使用 `Runner.entitlements` 与 `KeyTaoKeyboard.entitlements` 声明同一 App Group。

## 用户目录和 shared data

正式环境使用 App Group 下的 `keytao/` 目录（无 App Group 时 `KeyTaoIOSPaths.userRoot()` 回退到扩展自身 Application Support 下的 `keytao/`，仅用于模拟器 smoke 或开发诊断）。常见文件：

- 方案与运行时数据：`default.custom.yaml`、方案包与编译产物、可选附加方案 Easy English（`easy_en.*`）。
- 配置文件：`keyboard.yaml`、`ios_ime.json`、`theme.yaml`、`keytao-ime.reload`。
- 扩展资产与状态：`.keytao-logo/<schema_id>.png`（主 App 部署时按 `<schema_name>.svg/.ico` → `<schema_id>.svg/.ico` → `logo.svg/.ico` 顺序渲染首个有效图，SVG 文字转轮廓；键盘后台读取并按 `(schemaId, mtime, reloadGeneration)` 缓存）、`clipboard/history.json` 与 `clipboard/` 媒体文件、`voice/` 跨进程语音状态文件、`cloud-prediction-auth.json`、`.keytao-input-habits`（显式标记 `isExcludedFromBackup = true`）。

shared data 查找顺序（目录须含 `default.yaml`）：`KEYTAO_RIME_SHARED_DATA_DIR` → 用户目录本身 → `<userRoot>/rime-data` → `<userRoot>/shared` → 扩展 bundle 内的 `rime-data`。

## 通用 runtime C FFI 接入

iOS 通过 `keytao-core-ffi` per-session C ABI 接入通用层（含 `librime` 与 `libjd-engine` 双引擎）：

- **运行时与会话**：`keytao_init`、`keytao_create_session`、`keytao_destroy_session`、`keytao_reload_if_stamp_changed`、`keytao_engine_enabled_at`、`keytao_engine_capabilities`、`keytao_session_capabilities`。
- **按键与候选**：`keytao_session_state_json`、`keytao_session_process_key_json`、`keytao_session_process_enter_json`、`keytao_session_commit_composition_json`、`keytao_session_select_candidate_json`、`keytao_session_select_candidate_global_json`、`keytao_session_all_candidates_json`、`keytao_session_change_page_json`、`keytao_session_reset_json`、`keytao_session_set_ascii_mode_json`、`keytao_session_set_input_policy_json`、`keytao_text_to_keysym`、`keytao_utf16_offset_from_chars`。
- **方案与词条**：`keytao_session_list_schemas_json`、`keytao_session_list_switcher_packages_json`、`keytao_session_current_schema_json`、`keytao_session_select_schema_json`、`keytao_session_select_package_schema_json`、`keytao_session_schema_switches_json`、`keytao_session_delete_candidate_json`、`keytao_session_candidate_is_user_phrase`、`keytao_session_candidate_word_action_global_json`、`keytao_quick_add_user_word_json`。
- **主题、键盘、手写、语音模型与习惯**：`keytao_set_theme_paths`、`keytao_resolve_theme_json`、`keytao_resolve_keyboard_json`、`keytao_handwriting_*`、`keytao_speech_installed_model_json`、`keytao_memory_reminder_step`、`keytao_memory_reminder_shown`、`keytao_log_*`。

`KeyTaoImeState` 逐字段解码（缺省回退默认值），消费通用层生成的 `CandidatePanelModel` 与 `ModeHintModel`，`cursor` 按 Unicode 标量偏移换算为 UTF-16。

## Composition 与提交

打字组字完全在键盘顶部双行候选栏内渲染（编码行 + 候选行），**不**向宿主调用 `setMarkedText`；确认上屏文本通过 `insertText` 写入宿主。`setMarkedText(_:selectedRange:)` 与 `unmarkText()` 仅用于语音听写预览与退格选删会话，且仅传光标位置（不传非空选区范围）。

- FFI 返回非空 `committed` 时，先清理退格选删 marked text 再 `insertText`；打字期间宿主选区保持不动，选词或提交时一次性替换。
- 同一 `documentIdentifier` 内收到 `textWillChange` / `selectionWillChange` 时：若有未上屏编码，保留编码、候选、冷启动队列与按住的并击键，只清绑定光标位置的缓存；无未上屏编码时按上下文重置清理。切换 `documentIdentifier`、`viewWillDisappear` 或 `viewWillAppear` 时全部丢弃（即使 `documentIdentifier` 为 `nil`）。
- 退格选删、语音预览、按键、撤销、选词/删词、展开候选与剪贴板入口均复核可空 `documentIdentifier` 与重置 generation，避免切框后把旧操作写入新框。所有宿主写入经 `withHostTextMutation` 屏蔽自身触发的回调。「删除全部」按 Unicode 字符单次上限 4096，删除与恢复栈共用同一有界 batch。
- 按通用层按键规范，除敏感/直通宿主外，**中英文模式下所有按键（含空格）均先送 Rime**，经 `keytao_text_to_keysym` 映射；Enter 统一走 `keytao_session_process_enter_json`。多字符 `rimeInput` 预检全部可映射后逐字符送入并逐次应用结果，中途被拒先 `commit_composition()` 再只插入未消费后缀。
- `englishMode` 默认 `schema`：安装 Easy English 后中/英键切到英文候选，切回恢复原方案与选项；未安装或选 ASCII、敏感/直通宿主则用 `ascii_mode`。
- 后台初始化期间，输入及后续依赖顺序的退格/编辑命令进入重放队列（上限 32），初始化完成后取快照回放；上下文重置时清空队列。

## 宿主 traits 与敏感输入

`KeyTaoHostTraits` 在 `viewWillAppear` / `textDidChange` 读取 `UITextInputTraits`：

| trait | 行为 |
| --- | --- |
| `returnKeyType` | Enter 标签映射为 前往 / 搜索 / 加入 / 下一项 / 路线 / 发送 / 完成 / 继续 / 紧急呼叫 |
| `keyboardType` = `numberPad` / `decimalPad` / `phonePad` / `asciiCapableNumberPad` | 切到 `numbers` 层，调用 `set_input_policy(composing: false, learning: false)` 直通 |
| `keyboardType` = `namePhonePad` / `numbersAndPunctuation` / `emailAddress` / `URL` / `webSearch` / `asciiCapable` | 不旁路，允许正常中文组字 |
| `autocapitalizationType` | 仅英文模式生效（`allCharacters` 锁定 Shift，`sentences` / `words` 预置一次性 Shift）；中文模式不预置 |
| `keyboardAppearance` | 优先于设备外观（`.dark` / `.alert` → 深色，`.light` → 浅色，`.default` 回落 `traitCollection`） |
| `isSecureTextEntry` | 防御性设置 `composing: false, learning: false`，关闭剪贴板采集、AI、语音与退格恢复 |

## 软键盘配置、布局与手势

配置加载顺序（`KeyTaoIOSImeConfig.load`）：

1. App Group `keyboard.yaml`（经 `keytao_resolve_keyboard_json` 解析；由主 App 种子写入并在哈希匹配 `.keyboard.seed` 时自动更新未修改默认配置，扩展不写共享种子）
2. App Group `ios_ime.json`（始终叠加运行时设置；仅在 `keyboard.yaml` 不可用时作为布局回退）
3. 扩展 bundle 内置 `keytao_ios_ime.json`
4. Swift fallback 布局（默认 `keyboardHeightDp = 238`、`candidateBarHeightDp = 50`、`swipeThresholdDp = 34`）

App Group 文件可能正被主 App 写入，主题或配置解析为空时保留上一次成功缓存而非回退默认值。

布局、手势与命令与 Android 保持同形（`KeyTaoCommandType` 含 `input`、`directInput`、`rimeInput`、`backspace`、`backspaceGesture`、`enter`、`space`、`shift`、`mode`、`openPage`、`keyboardPicker`、`nextInputMethod`、`dismissKeyboard`、`keyboardMode`、`nextCandidatePage`、`previousCandidatePage`、`reset`、`rimeMenu`、`rimeSchema`、`rimeOption`、`edit`、`panel`、`floating`、`oneHanded`、`setting`、`handwriting`）：

- **四向滑动与长按备选**：支持 `swipeUp` / `swipeDown` / `swipeLeft` / `swipeRight` 与长按备选弹窗（`alternates` / `asciiAlternates`）；支持多指独立 rollover（`KeyTaoTouchRolloverStore`）。
- **光标与退格手势**：支持空格横向滑动移光标、双击空格句号、退格连删及滑动删词/选删/恢复/清空/全恢复。
- **单手/浮动键盘缩放**：`floating.portrait.scale` / `floating.landscape.scale` 按方向 clamp（竖屏最低 `0.70`、横屏最低 `0.45`，默认 `0.88` / `0.62`，大于 `1.5` 视作百分比），与 `keytao-theme::mobile_layout` 一致；交互拖拽宽度上限 `0.94`（防止边缘压住屏边缩不回），交互高度缩放范围 `0.55`–`1.15`。
- **编辑命令边界**：`edit` 已支持 `paste`、`pasteText`、`tab`、`lineStart`、`lineEnd`；`copy`、`cut`、`selectAll` 与选区扩展受 `UITextDocumentProxy` 限制，触发时给出不支持提示。
- **主 App 编辑器**：主 App 提供移动端键盘与主题可视化编辑器（`flutter_app/lib/src/ui/features/keyboard/keyboard_editor.dart`、`skin/editor/theme_editor_page.dart`）。

## 候选栏、功能面板与扩展能力

### 候选栏、词条操作与工具栏

- 候选栏顶部展示编码行 + 可横向滚动候选行（`candidateScrollX`），带按需上一页/下一页按钮与右端展开键、收起键。无候选时显示空闲工具栏（含 Rime、中英切换、AI、选择、剪贴板、Emoji、布局等，主工具栏不放设置入口；Rime 页顶栏右侧为「编辑」进入键盘内设置和「设置」打开主 App）。
- 候选长按弹出词条菜单，按 `keyTaoCandidateWordActions` 提供置顶、删除用户词/隐藏词条、调整编码排序、插入词条（打开 `KeyTaoIOSWordCardView` 快捷加词卡片并支持联网荐码）；提交后习惯联想支持长按忘掉。

### 内联 AI 联想与 AI 面板

- `KeyTaoCandidateAiRowModel` 在候选行内展示 AI 联想（不改变键盘上报高度）：打字时优先占用候选后空余区（`freeRoom`），不足时作为右侧浮层（`overlay`）展示，支持点击 `✦` 收起/展开、左拖拓宽阅读（`beginAreaDrag`）、滚动候选自动收起；提交后可切换为全行 `afterCommit` 联想条（含本地习惯联想）。
- `KeyTaoIOSAiPanel` 与 `KeyTaoIOSCloudPredictionClient` 提供润色/翻译与云端联想（需开启完全访问并已在主 App 登录，读取 `cloud-prediction-auth.json`）。

### 手写输入与大屏手写模式

- `KeyTaoIOSHandwritingModel` 与 `KeyTaoIOSHandwritingPadView` 使用轻量模型 `ppocrv6-tiny.kthw`（约 1.2 MB），支持完全访问下在扩展内经 `KeyTaoIOSHandwritingDownloader` 直接下载，无完全访问时跳转 `keytao://ime/handwriting` 到主 App 下载。
- 模型在首次落笔时懒加载；键盘收起后空闲 `20 s` 自动卸载，收到内存警告时立即卸载。
- 键盘区手写板支持大屏加高模式（`KeyTaoHandwritingTallPadSizing`）：非浮动模式下且手写板不小于 `120×100 pt` 时，目标增高至约 `1.9` 倍（受屏高 `62%` 上限与宿主最少保留 `200 pt` 约束，净增高需 `>= 40 pt`）。

### 跨进程语音输入

由于 iOS 键盘扩展无法直接采集麦克风，语音由主 App `KeyTaoVoiceService`（链接 `libkeytao_speech.a`，`UIBackgroundModes` 含 `audio`）与扩展 `KeyTaoIOSVoice` 通过 App Group `voice/` 目录和 Darwin 通知协作完成：

- 入口条件（`KeyTaoVoiceOfferInputs`）：语音开关开启（App Group `UserDefaults` `voiceInputEnabled`，默认开启）、已安装语音模型、已开启完全访问且 App Group 可用、非密码/数字框、无组字、非搜索态且空格无自定义长按。
- 首次听写通过 `keytao://ime/dictate?id=<dictationId>` 唤起主 App 建立后台音频会话，保活 `300 s`（5 分钟）期间后续听写无需跳转主 App；识别器空闲 `60 s` 自动释放。
- 共享文件：`state.json`、`command.json`、`binding.json`、`claims.json`（带 `flock` 原子防重复上屏）以及 24 字节定长二进制 `level.bin`（`pwrite`/`pread` 传递实时波形电平，避免高频重写 JSON）。
- 停止条件：说话后停顿 `2 s` 自动提交、无语音 `6 s` 结束、单次最长 `300 s`、再次按键结束或取消丢弃。

### 剪贴板历史与媒体

- 剪贴板历史持久化在 App Group `keytao/clipboard/history.json`（条数上限 10–200，默认 50，支持置顶；清空操作 `clearUnpinned()` 保留置顶项），开启自动提示时支持候选栏快捷粘贴（超时 5–120 s，默认 30 s）。
- 媒体项（图片与原始非文本 Data，不解引用外部 `fileURL`）字节存于 `keytao/clipboard/`，上限为 8 条未置顶媒体、单项 `8 MiB`、合计 `48 MiB`；后台用 ImageIO 生成最长边 `176 px` 缩略图（超过 2000 万像素用占位符）。因 `UITextDocumentProxy` 无法直接插入非文本，点击媒体项按原始 pasteboard type 回写 `UIPasteboard` 并提示长按粘贴，利用 `changeCount` 抑制自身回声。

### 主题、反馈与键盘内设置面板

- 主题由 `keytao-theme` 解析 `theme.yaml`，支持按键按压动效（`KeyTaoIOSPressFxLayer`）、纹理（`KeyTaoIOSTexture`）、音频反馈（遵循 `UIInputViewAudioFeedback` 调用 `playInputClick()`，开启完全访问时支持自定义音效 `KeyTaoIOSKeySoundPlayer` 与触觉反馈）。
- 键盘内设置面板由 Rime 页顶栏「编辑」进入，滑杆与色板移动时仅更新内存预览（高度预览无动画），抬手持久化一次到 `ios_ime.json` / `theme.yaml`；末位「自定义」进入 HSV 选色子页，实时预览按 `50 ms` 节流（`KeyTaoIMEInteractionTuning.colorPreviewThrottleMs`），颜色换算在 `KeyTaoColorMath`。

| 设置面板元素 | iOS 尺寸（pt） |
| --- | --- |
| 内容与分隔线 | 单列，左右边距各 16；分隔线 1（边框色 40% alpha） |
| 分组标题 | 高 28，字 12；非首组前留白 8 |
| 开关行 / 三段配色 | 高 44；开关标签 14（限宽 60%）、控件 52×28、状态字 12；三段每段 56×28、字 12 |
| 滑杆行 | 高 56；文字基线 y=20，轨道 y=40 厚 4，滑块直径 16 描边 1 |
| 色板行 | 高 44；色点直径 24 间距 12，选中环 2 |
| 页脚按钮 | 行高 44；按钮高 36、字 13、间距 8 |
| 自定义颜色页 | 色相条 全宽×28 圆角 8；明度饱和度方块 全宽×min(140, 面板高−108) 圆角 8；预览行钉底高 44（色块 44×28 圆角 8，等宽 hex 12），行距 12 |

## 能力位驱动的 UI 降级

`KeyTaoIOSEngine.capabilities` 在 session 建立前读取 ABI 级 `keytao_engine_capabilities()`，装入 session 或 reload 后切为 per-session `keytao_session_capabilities(session)`（null/已退役返回 0），并在冷启动、`viewWillAppear` 和 `reloadIfNeeded()` 推给视图重排：

| 能力位 | 缺失时通用层行为 | iOS UI 降级 |
| --- | --- | --- |
| `KEYTAO_CAP_NATIVE_PAGING` | 合成 `-` / `=` | 解析布局时丢掉翻页键（避免把强制 🌐 键连带丢空）；滑动/长按入口由 `changeCandidatePage` 拦截提示 |
| `KEYTAO_CAP_CANDIDATE_SELECTION` / `KEYTAO_CAP_GLOBAL_CANDIDATE_SELECTION` | 合成 select key | 候选降级为 `.staticText`，点击不收起面板、不震动，提示不支持点击选词 |
| `KEYTAO_CAP_CANDIDATE_HIGHLIGHT` | 主动移动高亮为 no-op | 保留 librime 自身的 `highlighted_candidate_index` 绘制；iOS 软键盘无主动移高亮手势 |
| `KEYTAO_CAP_CANDIDATE_DELETION` | 不支持删除用户词 | 长按候选菜单根据能力位切换 `deletionUnavailable`：具备时显示删除用户词，缺失时改为隐藏词条（或仅保留其它词条操作） |

## Reload、冷启动、内存与运行日志

- **Reload**：`viewWillAppear` / `textDidChange` 调用 `reloadIfNeeded()`，经 `keytao_reload_if_stamp_changed()` 检测 `keytao-ime.reload`（签名 `<len>:<mtime_nanos>:<fnv1a64>`），成功触发 `ImeRuntime::reload_without_deploy()` 后刷新 state、theme 和键盘配置。
- **异步冷启动**：`keytao_init` 与 `keytao_create_session` 在 `KeyTaoIOSEngine` 专用串行队列执行，仅将 session 指针交回主队列，避免阻塞首帧。
- **内存回收（`didReceiveMemoryWarning`）**：关闭加词卡片、立即卸载手写模型、释放引擎/字形/视图缓存和不可见剪贴板缩略图，并在非组字且非忙状态通过 `releaseMemoryIfNeeded()` 释放空闲 session，随后调用 `malloc_zone_pressure_relief(nil, 0)`。
- **运行日志（`KeyTaoLog`）**：经 `keytao_log_enabled` / `keytao_log_event` 写入 `<userRoot>/log/keytao-ios-ime.log`；`keytao_init` 前缓冲最多 32 条启动元数据。按键计数、proxy 耗时、`reloadIfNeeded` 空检、`draw(_:)` 11 桶直方图与 `CADisplayLink` 帧间隔都在本地累计，于 `viewWillDisappear` 汇总提交，`viewDidDisappear` 调 `KeyTaoLog.flush(200)`。内存快照在 `viewWillAppear` / `viewWillDisappear` / `didReceiveMemoryWarning` 采样 `task_info(TASK_VM_INFO)` 的 `phys_footprint` 与 `os_proc_available_memory()` 计算实时余量（`os_proc_available_memory()` 返回 0 时回退 `60 MiB` 并标 `limit_estimated=true`；查询失败记 `available=false`）。所有日志不含输入文本、候选、剪贴板、键值或 schema 名。

## 与 Android 的关键差异

| 维度 | Android IME | iOS keyboard extension |
| --- | --- | --- |
| 系统入口 | `InputMethodService`（`:ime`） | `UIInputViewController` extension |
| 运行库桥接 | JNI 直连 `keytao-app-core` | C ABI `keytao-core-ffi` |
| 用户目录 | `/sdcard/keytao` | App Group `group.ink.rea.keytao-app/keytao` |
| 提交接口 | `InputConnection` | `UITextDocumentProxy` |
| preedit | 软键盘默认悬浮编码条；可选/硬键用 `setComposingText()` | 顶部双行候选栏编码行；`setMarkedText()` 仅用于语音预览与退格选删 |
| 语音进程 | 独立 `:speech` Service（支持系统/SenseVoice/TinyASR） | 主 App 后台音频会话 + App Group 协议（离线语音模型） |
| 手写扩展 | 键盘内手写 + 满屏透明覆盖层全屏手写 | 键盘内手写 + 大屏加高模式（受 62% 屏高与宿主 200 pt 限制） |
| 剪贴板存储 | `AndroidKeyStore` AES/GCM 加密私有存储 + 解密管道 `FileProvider` | App Group `clipboard/history.json` + 媒体文件（点击回写 `UIPasteboard`） |
| 切换输入法 | `switchToNextInputMethod()` + `showInputMethodPicker()` | 强制 🌐 键 `handleInputModeList` / `advanceToNextInputMode()` |
| 权限门槛 | 存储访问权限 + 录音权限 | 系统「允许完全访问」+ 主 App 麦克风权限 |

## 构建脚本与校验

生产构建需导入静态合入 `librime-lua`、Octagram 与 `chinese-ime-lm` 的 iOS librime SDK（仓库不提交二进制）：

```bash
# 构建并导入真机 iOS librime 与离线语音静态库，然后打包未签名 IPA
scripts/build-ios-librime.sh --target aarch64-apple-ios
scripts/build-ios-speech.sh --target aarch64-apple-ios
scripts/build-flutter-ios.sh

# 或导入已有 SDK
scripts/ios-librime-runtime.sh import-sdk --target aarch64-apple-ios --source /path/to/ios-librime-sdk
```

本机模拟器 smoke runtime（仅用于验证 Xcode target、extension 打包和基础 FFI 路径，不替代真实 librime）：

```bash
scripts/build-ios-simulator-smoke-runtime.sh
xcodebuild -project flutter_app/ios/Runner.xcodeproj -target KeyTaoKeyboard \
  -configuration Debug -sdk iphonesimulator -arch arm64 CODE_SIGNING_ALLOWED=NO build
```

若模拟器桌面残留旧测试宿主，可用 `xcrun simctl uninstall booted ink.rea.keytao-uitest-host || true` 与 `xcrun simctl uninstall booted ink.rea.keytao-app.keyboard || true` 清理。

源码校验与 host 测试：

```bash
# 校验 plist/entitlement、Swift 类型检查、切换键约束、AppGroupTests 与语音/手势/布局测试
scripts/verify-ios-ime.sh

# 真机 iOS SDK 纯类型检查（不链接 Rust/librime）
bash crates/keytao-ios-ime/check-swift-sdk.sh
```

`crates/keytao-ios-ime/` 下另包含 19 个独立 host 测试脚本（`test-ai-row-integration.sh`、`test-candidate-ai-row.sh`、`test-deployment-state.sh`、`test-floating-layout.sh`、`test-handwriting.sh`、`test-interaction-policy.sh`、`test-keyboard-config.sh`、`test-marked-text.sh`、`test-memory-reminder.sh`、`test-perf-budgets.sh`、`test-perf-review-faults.sh`、`test-perf-review-2-faults.sh`、`test-press-fx.sh`、`test-rime-switch-panel.sh`、`test-texture.sh`、`test-theme.sh`、`test-touch-rollover.sh`、`test-voice.sh`、`test-word-card.sh`）。直接运行 `swift build` 需显式传 iOS simulator SDK 与 target：

```bash
cd crates/keytao-ios-ime
swift build --sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -Xswiftc -target -Xswiftc arm64-apple-ios15.0-simulator
```

## 平台限制与待实测项

- **外部构建依赖**：真机与商店发布需要本地构建或导入 iOS librime/speech 运行库及有效 Apple 签名证书、Team 和 App Group provisioning profile（IPA 重签与安装步骤见 [docs/ios-install.md](../../docs/ios-install.md)）。
- **`UITextDocumentProxy` 编辑限制**：iOS 系统未向键盘扩展开放选区扩展、复制、剪切和全选接口，这类编辑命令仅提示不支持；非文本剪贴板项无法直接插入宿主，只能回写系统剪贴板供用户长按粘贴。
- **宿主 `setMarkedText` 兼容**：打字组字不再调用宿主 `setMarkedText`，但语音听写预览与退格选删仍使用 `setMarkedText` / `unmarkText`，不同宿主（原生输入框、WKWebView、跨平台框架）需真机回归。
- **扩展内存上限**：iOS 键盘扩展的 jetsam 阈值随机型变化，大词库方案在极端低内存机型上的常驻占用依赖真机基线观测。
- **iPad 与外接键盘**：当前以触控软键盘为主，iPad 分屏/浮动模式与外接硬键盘透传未单独细化。
