# Android IME 实现说明

本文记录 `flutter_app/android/app` 里的 Android 系统输入法前端实现，补充 Android `InputMethodService`、`InputConnection`、移动端键盘配置、本地语音/手写/AI 能力与 JNI bridge 的平台差异。跨平台通用契约见 [输入法通用层实现规范](../../../docs/ime-common-layer.md)。

## 代码地图

- `src/main/AndroidManifest.xml`：注册 `MainActivity`、`KeytaoInputMethodService`（`:ime`）、`KeytaoVoicePermissionActivity`（`:ime`）、部署服务（`:rime_deploy_coordinator` / `:rime_deployer`）、离线语音服务 `KeytaoSpeechService`（`:speech`）和 `KeytaoClipboardFileProvider`。
- `src/main/res/xml/keytao_input_method.xml`：Android input-method metadata，声明 `zh_CN` keyboard subtype（固定 `subtypeId="0x0a01b2c3"`、`isAsciiCapable="true"`）、`supportsSwitchingToNextInputMethod="true"` 和设置页入口。
- `src/main/res/xml/file_paths.xml`：`FileProvider` 路径白名单（含 `files-path` 内部目录与 `external-path` 共享目录）。
- `src/main/res/raw/keytao_android_ime.json`：内置移动端键盘布局、键位 hint、长按/上下滑动作、数字/符号页和默认配置。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt`：`InputMethodService` 前端，负责生命周期、硬键/软键分发、`InputConnection` 提交、剪贴板、语音、手写、AI、加词和打开主 App。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoImeEngine.kt`：Android engine facade，解析共享用户目录与 shared data、检测 reload stamp、加载方案 logo，并串行调度后台引擎任务。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoNativeBridge.kt`：加载 `libkeytao_app_bridge.so`，包装全部 JNI 调用。
- `src/main/kotlin/ink/rea/keytao_app/AndroidKeyMapper.kt`：把 Android `KeyEvent` 转为 X11 keysym 与 Rime modifier mask。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoImeState.kt`：解析 Rust 返回的 `ImeState`、`CandidatePanelModel` 和 `ModeHintModel` JSON。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardHost.kt` / `KeytaoKeyboardView.kt`：满屏透明宿主容器与自绘键盘/候选栏/功能面板视图。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoFloatingCodeView.kt`：软键盘默认使用的悬浮编码条视图。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardLayoutState.kt`：全宽/单手/悬浮键盘布局状态、拖拽缩放边界、底部避让与窗口 Insets 计算。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidImeConfig.kt` / `KeytaoImeInteractionPolicy.kt`：移动端键盘配置解析缓存、四向滑动/长按备选/退格手势/光标滑动/候选栏布局与剪贴板记录策略。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoTheme.kt` / `KeytaoPressFx.kt` / `KeytaoTexture.kt` / `KeytaoKeySoundPlayer.kt`：解析 `keytao-theme` JSON，驱动按键动效、纹理、按键音效和系统字体缓存。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidPaths.kt`：解析唯一共享根目录 `/sdcard/keytao`、配置文件与 reload stamp 路径。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoEditorPolicy.kt` / `KeytaoEditorUpdate.kt` / `KeytaoRimeInput.kt`：`EditorInfo` 隐私/层/回车/退格决策、`KeytaoHostComposingTracker`、后台编辑器更新步骤及被拒按键/多字符 `rimeInput` 保序规则。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAiPanel.kt` / `KeytaoCloudBar.kt`：键盘内 AI 润色/翻译面板与候选栏内联 AI 联想条模型。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoHandwritingModel.kt` / `KeytaoHandwritingPadRenderer.kt` / `KeytaoHandwritingFullScreen.kt`：手写识别控制器、手写板绘制与全屏手写浮层。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoVoiceInput.kt` / `KeytaoVoiceRecognizer.kt` / `KeytaoVoiceSupport.kt` / `KeytaoVoiceBarView.kt` / `speech/`：系统语音识别器与 `:speech` 独立进程离线语音识别（SenseVoice / TinyASR）。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoQuickAddPopup.kt` / `KeytaoCodeSuggestModel.kt` / `KeytaoMemoryReminder.kt` / `KeytaoMnemonicHints.kt` / `KeytaoChordTouches.kt`：快捷加词弹窗、联网荐码、习惯记忆提醒、助记提示与并击触摸。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoClipboardFileProvider.kt` / `KeytaoClipboardMediaPolicy.kt`：基于 `AndroidKeyStore` AES/GCM 的剪贴板媒体加密存储与按需解密管道 `FileProvider`。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidChannel.kt` / `KeytaoRimeDeployClient.kt` / `KeytaoRimeDeployService.kt` / `KeytaoRimeDeployWorkerService.kt`：Flutter 平台通道与独立进程词库部署服务。
- `src/play/kotlin/ink/rea/keytao_app/KeytaoPlayBilling.kt` / `src/direct/kotlin/ink/rea/keytao_app/KeytaoPlayBilling.kt`：Google Play 计费与直发占位实现（详见 [BILLING.md](../../BILLING.md)）。
- `crates/keytao-app-core/src/android_jni/mod.rs`：Android JNI bridge，调用 `keytao-core`、`keytao-theme`、手写与 AI 模块。

Flutter 主 App 不处理按键热路径，只负责方案/主题/键盘配置管理与编辑、触发部署和引导系统设置。

## 系统注册与权限

- `KeytaoInputMethodService` 在 `AndroidManifest.xml` 中绑定 `android.permission.BIND_INPUT_METHOD` 与 `android.view.InputMethod`，运行于独立进程 `:ime`。
- `keytao_input_method.xml` 声明 `settingsActivity="ink.rea.keytao_app.MainActivity"` 和 `supportsSwitchingToNextInputMethod="true"`。功能面板在 `shouldOfferSwitchingToNextInputMethod()` 为真时提供「切换输入法」（`switchToNextInputMethod(false)`），常驻「输入法列表」（`showInputMethodPicker()`）；默认布局里字母层 `123` 长按切换下一输入法。
- 存储权限声明 `MANAGE_EXTERNAL_STORAGE`、`WRITE_EXTERNAL_STORAGE`（`maxSdkVersion="29"`）、`READ_EXTERNAL_STORAGE`（`maxSdkVersion="32"`）及 `requestLegacyExternalStorage="true"`。API 30+ 检查 `Environment.isExternalStorageManager()`，API 24–29 运行时申请 `WRITE_EXTERNAL_STORAGE`。
- 其它权限：`INTERNET`、`VIBRATE`、`RECORD_AUDIO`、`FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_DATA_SYNC`；直发 release 另经 `src/directRelease/AndroidManifest.xml` 声明包内升级权限。
- `MainActivity` 使用 `adjustResize` 并注册 `keytao://ime` deep link，供键盘打开主 App 指定页。

## 初始化、进程模型与窗口 Insets

Android 端拆分为五个进程，互不共享 librime 状态：

1. 主 App 进程：Flutter UI、方案/主题/键盘编辑、下载安装与状态查询。
2. `:ime`（`KeytaoInputMethodService`）：系统输入法热路径，只加载已部署的 build 产物，不执行部署。
3. `:rime_deploy_coordinator`（`KeytaoRimeDeployService`）：合并排队的部署请求，每批启动一次 worker。
4. `:rime_deployer`（`KeytaoRimeDeployWorkerService`）：执行 `nativeDeployPackages()` 与方案 logo 渲染，结束后退出进程归还 native heap。
5. `:speech`（`KeytaoSpeechService`）：按需绑定，独占加载 `libkeytao_speech.so` 执行离线语音识别。

初始化与主线程规则：

- **显示路径禁止在主线程竞争 `KeytaoImeEngine` 锁**。目录探测、`nativeInit(userDir, deploy = false)`、reload、编辑器策略应用、ASCII 模式恢复、组字清理及方案/开关读取统一走 `engine.runInBackground` 串行队列，结果再 post 回主线程刷新快照与视图。
- `KeytaoImeEngine.warmUpIfStorageReady()` 在后台配置 `libjd-engine`（`KeytaoNativeBridge.configureLibjd`）和 `inputHabitsDir`（`noBackupFilesDir`），将 APK 内置 `keytao-rime-data` 解包至 `<root>/rime-data`，预热默认 `keyboard.yaml`、键盘配置和主题缓存。
- `scheduleEditorUpdate()` 在 `onStartInput` 与 `onStartInputView` 中均先检查 reload，再按 `KeytaoEditorUpdate` 应用编辑器策略与 ASCII 模式并读取 state；`onStartInput` 额外清理旧组字。策略完成前 `editorUpdatePending=true` 门禁阻止主线程碰锁，`commitDirect()` / `commitLineBreak()` 仅更新本地快照，editor generation 丢弃过期回调。
- `KeytaoAndroidImeConfig.load()` 与 `KeytaoThemeResolver.resolve()` 按文件签名缓存；写盘的 `ensureDefaults()` 只在后台预热时调用。
- 空帧自愈：`rebuildInteractiveRects()` 遇到零尺寸时保留旧矩形；符号层无行时回退 `letters` 并记录 `error/config_rows_empty`；`onDraw` 末检测到有效尺寸且未展开面板但矩形为空时，每次 `onStartInputView` 会话最多重建一次并记录 `render/empty_frame`。

窗口 Insets 规则（`resolveImeWindowInsets`）：

- IME 窗口保持全透明满屏高度，宿主 `KeytaoKeyboardHost` 填满窗口并在 `onLayout` 中将键盘贴底布局。
- `onComputeInsets` 上报键盘顶边作为 `contentTopInsets` / `visibleTopInsets`，触区覆盖键盘、悬浮编码条、AI 面板与单手切换按钮；`FLOATING` 模式将顶边 Insets 设为宿主底边以保持底层编辑器全高；全屏手写覆盖层可见时，content/visible top 保持在底部精简栏顶边，触区临时扩展至整个窗口。
- 首帧未完成布局前，Insets 兜底为窗口高度且清空触区，首次有效布局后再触发一次 `requestLayout()` 重算。

## 用户目录、shared data 与双引擎

Android 唯一共享用户根目录为 `Environment.getExternalStorageDirectory()/keytao`（通常为 `/sdcard/keytao`），主 App、`:ime` 与 `:rime_deployer` 分别解析同一路径，不做旧应用目录读取或迁移。

- 目录解析要求已解锁、外部存储已挂载、拥有文件访问权限且目录可写。仅缓存成功结果，失败探测节流 500 ms，慢调用不持有路径锁。
- `NOT_UNLOCKED_OR_NOT_MOUNTED` 在显示视图期间每秒重试（最多 30 次），隐藏/销毁时取消；`PERMISSION_MISSING` 提示开启文件访问权限，仅在再次显示视图时复查。
- 常见用户文件：`default.custom.yaml`、方案包（`scheme-packages/`、`runtime/`）、`rime-data/default.yaml`、`theme.yaml`、`keyboard.yaml`、`android_ime.json`、`keytao-ime.reload`、`.keytao-logo/<schema_id>.png`、`log/`。
- 内置双引擎：`librime`（Rime 方案）与 `libjd-engine`（键道本地引擎，由 Gradle `bundleKeytaoLibjdEngine` 随 APK 打包并在初始化时通过 `configureLibjd` 定位 `libjd-engine.so`）。
- 方案 logo 在 `:rime_deployer` 部署全部步骤成功后、写 reload 信号前渲染，查找顺序为 `<schema_name>.svg`、`<schema_name>.ico`、`<schema_id>.svg`、`<schema_id>.ico`、`logo.svg`、`logo.ico`（SVG 文字须转轮廓）。键盘仅在专用线程读取 `.keytao-logo/<schema_id>.png`，解码前校验 `<= 1 MiB` 与 `<= 512×512`，按 `(schemaId, mtime, reloadGeneration)` 缓存，不可用时保留内置 logo。

## Android ABI runtime 闭包与构建

仓库不提交 `.so` 二进制。Android `librime` 由 `scripts/build-android-librime.sh` 从源码构建并经 `scripts/android-librime-runtime.sh import-sdk` 导入到 `vendor/librime/android/<abi>/`：

```text
vendor/librime/android/<abi>/
  include/rime_api.h
  lib/librime.so
  lib/libc++_shared.so
  rime-data/default.yaml
  librime-release.txt
```

构建固定使用 NDK `27.0.12077973`、API 24、`ANDROID_STL=c++_shared`，版本和插件 ref 读取自 `scripts/librime-versions.env`（`LIBRIME_VERSION` 可通过环境变量覆盖）。`librime.so` 静态合入 Lua、octagram（grammar）、predict、levers 与 `chinese-ime-lm`（水杉候选重排），不依赖 `libFcitx5*`；`scripts/patches/librime-android.patch` 保留 `RimeSetOption` 的 `save_options` 持久化与 deprecated-config 兼容，LevelDB 禁用 snappy。

发布支持三个 ABI（runtime 导入脚本另保留 `x86` 支持）：

| Android ABI | Rust target |
| --- | --- |
| `arm64-v8a` | `aarch64-linux-android` |
| `armeabi-v7a` | `armv7-linux-androideabi` |
| `x86_64` | `x86_64-linux-android` |

常用命令：

```sh
scripts/build-android-librime.sh --all
scripts/android-librime-runtime.sh verify --all
scripts/build-android-speech.sh arm64-v8a
(cd flutter_app && flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64,android-x64)

source <(scripts/android-librime-runtime.sh env --abi arm64-v8a)
cargo check -p keytao-core --target aarch64-linux-android
```

`import-fcitx5-rime` 保留为回滚入口（读取 `FCITX5_ANDROID_VERSION` / `ANDROID_LIBRIME_EXPECTED`），回滚后需执行 `scripts/android-librime-runtime.sh sync` 将 Fcitx5 依赖闭包同步进 `jniLibs`。

Gradle（`flutter_app/android/app/build.gradle.kts`，`compileSdk = 36`、`minSdk = 24`、`targetSdk = 36`、`androidx.core:core-ktx:1.18.0`）任务接线：

- `preBuild` 依赖 `syncKeytaoAndroidAssets`（同步 `keytao-rime-data` assets）与 `bundleKeytaoLibjdEngine`（构建/打包 `libjd-engine.so` 与许可声明）。
- 非 `AndroidTest` 的 `merge*JniLibFolders` 依赖 `stageKeytaoSpeechLibs`，从 `target/keytao-android-speech/jniLibs`（或 `KEYTAO_ANDROID_SPEECH_OUT`）拷贝 `libkeytao_speech.so` 并在 `arm64-v8a` / `x86_64` 上校验每个 `LOAD` 段的 `0x4000`（16 KB）页对齐。
- `flutter_app/hook/build.dart` 为目标 ABI 打包 `libkeytao_app_bridge.so`、`librime.so` 和 `libc++_shared.so`。
- `copyFlutterAssets*` 后运行 `scripts/prune-unused-flutter-fonts.py --keep-regular` 裁剪多余字体。

## 通用 runtime JNI 接入

Android 在 `crates/keytao-app-core/src/android_jni/mod.rs` 直接暴露 JNI，不经 `keytao-core-ffi` C ABI。`KeytaoNativeBridge.kt` 封装以下能力组：

- **引擎与会话**：`nativeInit(userDir, deploy)`、`nativeReinitialize(userDir)`、`nativeEngineEnabled`、`nativeSuspendEngine`、`nativeCreateSession`、`nativeRetainSession`、`nativeDestroySession`、`nativePrewarm`、`nativeDeployPackages`。
- **按键与候选**：`nativeSessionState`、`nativeDrainPendingState`、`nativeProcessKey`、`nativeProcessEnter`、`nativeSelectCandidate`、`nativeSelectCandidateGlobal`、`nativeAllCandidates`、`nativeChangePage`、`nativeReset`、`nativeCommitComposition`、`nativeClearComposition`、`nativeSetAsciiMode`、`nativeSetEditorPolicy`、`nativeTextToKeysym`、`nativeShouldBypassKey`、`nativeUtf16OffsetFromChars`。
- **方案与开关**：`nativeListSchemas`、`nativeListSwitcherPackages`、`nativeCurrentSchema`、`nativeSelectSchema`、`nativeSelectPackageSchema`、`nativeSchemaSwitches`、`nativeGetOption`、`nativeSetOption`、`nativeSetSwitchOptions`、`nativeIsolatedSchemaState`、`nativeDeployment*`、`nativeReloadStampPath` / `nativeReloadStampSignature`。
- **词条与习惯**：`nativeDeleteCandidate`、`nativeCandidateIsUserPhrase`、`nativeCandidateWordTarget`、`nativeCandidateWordAction`、`nativeQuickAddUserWord`、`nativeSuggestKeytaoCodes`、`nativeSetInputHabitsDir`、`nativeSyncInputHabits`、`nativeMemoryReminderStep`、`nativeMemoryReminderShown`、`nativeForgetHabitSuggestion`。
- **主题与键盘目录**：`nativeResolveThemeJson`、`nativeListThemesJson`、`nativeApplyTheme`、`nativeWriteThemeUi`、`nativeWriteThemeAppearance`、`nativeSyncSystemPalette`、`nativeDefaultKeyboardYaml`、`nativeResolveKeyboardJson`、`nativeListKeyboardsJson`、`nativeApplyKeyboard`、`nativeConfigureSystemFontCache`。
- **手写、AI 与语音模型**：`nativeHandwriting*`、`nativeConfigurePrediction`、`nativeTriggerArmedPrediction`、`nativeInvalidatePredictionContext`、`nativeDiscardPredictionAfterDelete`、`nativeAiTransform`、`nativeSpeechModelPath`。
- **运行日志**：`nativeLogEnabled`、`nativeLogEvent`、`nativeLogKeystroke`、`nativeLogDrainKeyStats`、`nativeLogFlush`。

Rust 返回的 state JSON 附带 `CandidatePanelModel` 和 `ModeHintModel`，Kotlin 不自行决定候选 label、高亮或模式提示文案。

## 按键模型、Shift 与中英切换

硬键经 `onKeyDown` / `onKeyUp` 和 `AndroidKeyMapper.fromAndroidKeyEvent()` 转为 X11 keysym + modifier mask（仅保留 Shift `0x0001`、CapsLock `0x0002`、Ctrl `0x0004`、Alt `0x0008`、Meta `1 << 26`、Release `1 << 30`）：

1. 密码或数字/电话/日期类编辑器直通系统；Meta 系统组合无论是否组字均先放行。
2. 其余空组字放行调用 `nativeShouldBypassKey()`（通用层 `key_policy`），**`ascii_mode` 不是 bypass 判据**。
3. 有组字时无修饰 Return 走 `nativeProcessEnter()`（Rime 优先，拒收时由核心回退原始编码）。
4. 硬键 `getUnicodeChar()` 与软键 `fromText()` 统一经 `nativeTextToKeysym()` 映射，避免 Unicode 标量与 X11 控制 keysym 冲突；返回 0 时直接上屏或交回宿主。
5. **被拒按键与多字符 `rimeInput` 保序（`KeytaoRimeInput`）**：被拒结果若携带 `committed`，先经 `applyRejectedResult()` 提交并清理残留 composing，再回退宿主或 `fallbackValue`；多字符 `rimeValue` 先用 `canProcessText()` 预检，再逐字符送 Rime 并逐次应用结果，中途被拒时只补提交未消费后缀（按 Unicode code point 切片）。
6. **硬键 solo Shift**：无 Ctrl/Alt/Meta 修饰的 Shift down 记入 `pendingModifierTap`，若期间无其它 keyDown，release 时依次发送 press（mask `0`）与 release（`RIME_RELEASE_MASK`）；仅当 Rime 拒收且模式未变时回退 `setAsciiMode(!asciiMode)`。

移动端 `englishMode` 默认 `schema`：安装 Easy English 后，中/英键会清掉当前未上屏编码并切换到英文候选，切回中文恢复原方案及选项（含临时 `ascii_punct`）；未安装英文方案、选择 ASCII 模式或敏感/直通输入框则使用 `ascii_mode`。软键盘 Shift 为本地三态：`OFF` / `ONCE` / `LOCKED`（双击锁定）。

## EditorInfo 契约与隐私策略

`KeytaoEditorPolicy` 在 `onStartInput` / `onStartInputView` 解析 `EditorInfo`：

| 编辑器声明 | 行为 |
| --- | --- |
| `TYPE_TEXT_VARIATION_PASSWORD` / `VISIBLE_PASSWORD` / `WEB_PASSWORD` / `TYPE_NUMBER_VARIATION_PASSWORD` | `composing=false, learning=false`：按键不进引擎，禁用剪贴板、语音、AI、词条操作与退格恢复 |
| `IME_FLAG_NO_PERSONALIZED_LEARNING`（无痕） | `composing=true, learning=false`：保留组字，关闭学习、剪贴板记忆/建议、语音、AI 与词条操作 |
| `TYPE_TEXT_FLAG_NO_SUGGESTIONS` | `composing=true, learning=false`：保留组字、剪贴板、语音与 AI，仅关闭学习（常见聊天/浏览器输入框会设此标志以隐藏系统拼写下划线） |
| `TYPE_CLASS_NUMBER` / `PHONE` / `DATETIME` | 自动切到 `numbers` 层并强制直通 `commitText()`；离开时切回字母层 |
| `imeOptions`（`IME_ACTION_*`）与 `actionLabel` | 非多行编辑器按 `actionLabel` 优先，其次映射为「前往/搜索/发送/下一项/完成/上一项」；多行编辑器保持换行 |

`learning=false` 且 `composing=true` 时，`keytao-core` 为当前会话开启 librime 的 `private_mode` 选项（`RimeBackend::apply_private_mode`）并关闭输入习惯学习，即使用户加载了启用 `enable_user_dict` 的第三方方案也不会写入用户词库。

## 编码显示、悬浮编码条与提交

Android 支持两种 preedit 呈现模式（`KeytaoEditorPolicy.defaultPreeditPresentation`）：

1. **悬浮编码条（`PreeditPresentation.FLOATING_LABEL`，软键盘默认）**：编码由 `KeytaoFloatingCodeView`（高 `26dp`，右上圆角 `8dp`）贴在键盘顶边（或 AI 面板顶边）左对齐展示，支持长编码左端裁剪与内部光标定位；不向宿主发 `setComposingText()`，宿主选区只在真正确认上屏时由 `commitText()` 替换。同一输入框在软键盘可见且处于悬浮编码时发生 restarting，保留当前悬浮编码。
2. **宿主内嵌组字（`PreeditPresentation.EDITOR_COMPOSING`）**：用户开启 `embeddedComposition` 且编辑器允许内嵌（排除密码、URL、邮箱、数字和 `TYPE_NULL`），或硬件键盘输入被引擎接受时启用。按 `beginBatchEdit()` → `commitText(committed)` → `setComposingText(preedit)`（或清空旧 composing）→ `endBatchEdit()` 顺序提交，提交前不得先调 `finishComposingText()`（否则宿主会先把未确认字母写入正文再追加候选词）；若光标在 preedit 内部，通过 `composingRegionStart` + `nativeUtf16OffsetFromChars()` 补发 `setSelection()`。

`KeytaoHostComposingTracker` 追踪输入法自己发出的提交与 composing 变更，过滤延迟到达的 Binder `onUpdateSelection()` 回调，避免误判为外部移动光标；外部光标真正离开 composing 区间时放弃组字。

选区退格通过 `getSelectedText(0)` 判定并用 `commitText("", 1)` 删除，不得改用 `deleteSurroundingText()`（它会围绕选区删除，不会删掉选中内容）；退格上下文读取上限为 `2048` UTF-16 字符（`EditorInfo.MEMORY_EFFICIENT_TEXT_LENGTH`），复用 `BreakIterator`。注入的 `KeyEvent` 统一带 `uptimeMillis`、`KeyCharacterMap.VIRTUAL_KEYBOARD` 和 `FLAG_SOFT_KEYBOARD or FLAG_KEEP_TOUCH_MODE`。

## 软键盘配置、布局与手势

配置加载顺序：

1. 用户目录 `keyboard.yaml`（经 `nativeResolveKeyboardJson()` 解析，作为完整布局来源）
2. 用户目录 `android_ime.json`（覆盖运行时设置；仅在 `keyboard.yaml` 不可用时作为布局回退）
3. 内置 `res/raw/keytao_android_ime.json`

若 `keyboard.yaml` 存在但解析失败或无有效行，保留上一次成功配置并记录 `error/keyboard_resolve_failed`。`theme.yaml` 不再承载移动端布局。

核心默认与布局能力：

- 默认尺寸：`keyboardHeightDp = 238`、`candidateBarHeightDp = 50`、`swipeThresholdDp = 34`、`keyboardHeightScale = 100`（支持 `85`–`130` 步进 `5`）。内置键盘启用 `adaptiveHeight` 按屏高自适应，横屏短屏经 `fittedToCompactLandscape()` 将总高度限制在屏高 `55%` 以内（每行不低于 `36dp`）。
- 底部避让优先读取 `WindowInsets`（`navigationBars` + `systemGestures`，无上报兜底 `48dp`），与 `keyboardBottomInsetDp` 取较大值；用户开启「键盘贴底显示」时无条件归零。
- 支持 `FULL`、`ONE_HANDED`（左右贴边、宽度缩放 `0.78`–`0.92`）、`FLOATING`（竖屏最小宽度缩放 `0.70`，横屏 `0.45`，支持底边中段拖拽移动、四边/四角拖拽缩放及拖回底边吸合恢复全宽）。
- 键位配置支持 `rows` / `asciiRows` / `numberRows` / `symbolRows` / 自定义层（如分类符号与 Emoji 搜索层）、`weight` / `gapLeft` / `gapRight` / `rowSpan` / `stack`、`style` / `group`、`hint` / `bottomHint` / `slots` / `mnemonic`、`action` / `asciiAction`、`swipeUp` / `swipeDown` / `swipeLeft` / `swipeRight`、`longPress` / `asciiLongPress`、`alternates` / `asciiAlternates`、`phrases`、`toolbarButtons`。
- 动作类型（`KeyCommandTypes`）：`input`、`directInput`、`rimeInput`、`backspace`、`backspaceGesture`、`enter`、`space`、`shift`、`mode`、`openPage`、`keyboardPicker`、`nextInputMethod`、`keyboardMode`、`nextCandidatePage`、`previousCandidatePage`、`reset`、`rimeMenu`、`rimeSchema`、`rimeOption`、`panel`、`edit`、`oneHanded`、`floating`、`setting`、`dismissKeyboard`、`handwriting`。

交互与手势：

- **长按备选弹窗**：配置了 `alternates` / `asciiAlternates` 或 `longPress` 的按键长按弹出 `AlternatePanel`，手指滑动选择后抬手输入。
- **四向滑动**：支持上滑、下滑，配置了 `swipeLeft` / `swipeRight` 的非空格/退格键支持左右滑；未配置 `swipeUp` 时复用长按/单字符 `hint`。
- **空格横向滑移光标**：无组字且非搜索态时，在空格键横向滑动按步长（`10dp`）移动宿主光标；支持双击空格句号（`doubleSpacePeriodEnabled`）。
- **退格手势与连删**：支持长按连删（慢/标准/快三档，超阈值切分段删），支持左滑即时删/选删（`immediate` / `selectThenDelete`）、右滑恢复、上滑清空（`deleteAll`）、下滑全恢复（`restoreAll`）。
- **并击与助记**：支持多指并击输入（`KeytaoChordTouches`）与方案助记键面提示（`KeytaoMnemonicHints`）。
- **主 App 编辑器**：主 App 提供移动端键盘与主题可视化编辑器（`flutter_app/lib/src/ui/features/keyboard/keyboard_editor.dart`、`skin/editor/theme_editor_page.dart`）。

## 候选栏、功能面板与扩展能力

### 候选栏与工具栏

- 有候选时，候选栏支持**横向滚动**（`candidateScrollX`，兼容 TalkBack 滚动动作），左侧按需显示上一页按钮、内容尾端按需显示下一页按钮（`CandidateStripLayout`），右侧固定展开键。点击展开键后，键盘区替换为可上下滚动的候选网格（`expandedCandidateLimit = 96`），先渲染当前页剩余候选再后台调用 `nativeAllCandidates()` 补齐。
- 候选长按（或外接鼠标右键）弹出词条菜单：根据 `candidateWordActions` 提供置顶、删除用户词/隐藏词条、调整编码排序、插入词条；提交后的习惯联想支持长按忘掉。
- 无候选时显示空闲工具栏，默认顺序 `toolbarActionOrder` 为 `rime`、`language`、`ai`、`editor`、`clipboard`、`emoji`、`layout`（默认置顶 5 项，自定义排序中不包含 `settings`）。`Rime` 页按方案包/方案、键盘布局、主题和当前 schema 动态 `switches` 分组，顶栏右侧提供「编辑」（进入键盘内设置面板）和「设置」（打开主 App）。
- 键盘层与展开层切换使用 140 ms 淡入下移动画，仅过渡期间使用 `saveLayerAlpha()`；无障碍通过 `ExploreByTouchHelper` 为键帽、候选、展开网格和工具栏提供虚拟节点。

### AI 联想条与 AI 面板

- **内联 AI 联想（`AiCandidateRowModel`）**：打字有编码时在候选栏右侧空余区（`freeRoom`）或右侧浮层（`overlay`）展示，不抬高键盘高度；支持点击 `✦` 折叠/展开、左拖拓宽阅读、滚动候选自动收起。提交后可切为全行 `POST_COMMIT_AI` 联想条（含本地习惯联想与云端联想），`X` 按钮关闭。
- **AI 面板（`KeytaoAiPanel`）**：从工具栏打开，读取宿主选区或光标前最近一句（`latestAiSentence`），后台经 `nativeAiTransform` 执行润色（自然/正式/精简/友好）或 8 种语言翻译，并支持替换或插入宿主文本。密码与无痕编辑器禁用 AI。

### 手写输入与全屏手写

- 键盘内手写与全屏手写共用 `KeytaoHandwritingController` 与 Rust 识别模型（`ppocrv6-small.kthw`，约 5.6 MB，按需下载），每次识别返回最多 10 条候选；空闲 20 s 或收到 `TRIM_MEMORY_MODERATE` / `RUNNING_LOW` / `RUNNING_CRITICAL` 时卸载模型释放内存。
- 全屏手写（`KeytaoHandwritingOverlayView`）覆盖键盘区以上整个窗口（40% 遮罩、7.5 dp 笔迹与 2 dp 边缘描边，API 29+ 用 `RenderNode` 缓存已完成笔画并设置 `systemGestureExclusionRects`），底部折叠为候选栏加单行精简按键栏（每键宽度不低于 `34dp`，合并侧边字符键为长按备选）；有笔迹时按返回键拦截不退出，无笔迹时退出回普通手写区。设备本地偏好保存在 `KeytaoKeyboardLayoutStateStore.handwritingFullScreen`。

### 空格长按语音输入

空格无自定义长按/备选、无组字、非搜索态、编辑器允许且所选引擎可用时，显示麦克风提示与「空格，长按语音输入」无障碍标签。

- 引擎选择保存在 `noBackupFilesDir/voice-recognition-engine`：空值为跟随系统，可选已安装系统 `RecognitionService`，或离线引擎 **`keytao:sensevoice`**（SenseVoice）与 **`keytao:tinyasr`**（TinyASR）。所选离线引擎缺模型或当前 ABI 缺 `libkeytao_speech.so` 时不提供入口，绝不静默回退到系统识别器。
- 统一接口 `KeytaoVoiceRecognizer` 封装 `SystemVoiceRecognizer` 与 `OfflineSpeechRecognizerClient`，共用 `KeytaoVoiceInput`、语音波形栏与 `KeytaoVoicePermissionActivity`。实时结果以 `fixed + open` 作为 composing text 预览，结束后一次性替换提交；再次轻按空格或波形区触发 `stopListening()`，点关闭或其他键取消丢弃。
- 离线识别运行在独立进程 `:speech`（`KeytaoSpeechService`，`exported="false"`）：`libkeytao_speech.so` 仅在 `:speech` 加载，`:ime` 与 App 进程只通过 `BaseDexClassLoader.findLibrary("keytao_speech")` 探测。音频在 `:speech` 以 16 kHz 单声道 16 bit `AudioRecord` 采集并先于模型加载启动（最多缓冲 30 s），经 `Messenger` 跨进程传文本、电平与状态并校验听写序号；结束后保活 60 s 自动解绑并退出进程释放内存。停止条件：说话后停顿 2 s 自动提交、无语音 6 s 结束、再次按键、总时长满 5 分钟，或静音/采集停滞 1 s 释放麦克风并交付已识别文本。

### 剪贴板历史与加密存储

- 剪贴板监听在输入会话期间工作，遵守 `ClipDescription.EXTRA_IS_SENSITIVE`（API 33+）与密码/无痕策略；支持历史条数上限（10–200，默认 50）、置顶、单项删除、清空非置顶项与候选栏快捷粘贴建议（超时 5–120 s，默认 30 s）。
- 历史文本与媒体均以 `AndroidKeyStore` 密钥（`keytao_ime_clipboard`，AES/GCM/NoPadding）静态加密持久化：索引存于私有偏好（上限 512 KiB，有效载荷 256 KiB，单条文本上限 20,000 字符），加密媒体文件存于 `filesDir/clipboard-history/`（最多 50 项、单项 8 MiB、合计 48 MiB），明文不落盘。
- 图片捕获时解码生成 `RGB_565` 缩略图（最长边 `176px`，超过 2000 万像素显示占位符），`onTrimMemory` / `onLowMemory` 释放内存缩略图。插入宿主时，若宿主接受对应 MIME 则走 `InputConnectionCompat.commitContent`，由 `KeytaoClipboardFileProvider` 经 `files-path`（`internal/clipboard-history`）通过管道实时解密输出；宿主不支持时回写系统剪贴板并提示长按粘贴。

### 主题、动效、字体与键盘内设置面板

- 主题经 `keytao-theme` 解析 `theme.yaml` 并映射为 `KeytaoImeTheme`，支持背景图/纹理（`KeytaoTexture`）、按键按压特效（`KeytaoPressFx`）、按键音效（`KeytaoKeySoundPlayer`，支持系统音效与自定义音频文件）及系统/用户任意字体（`nativeConfigureSystemFontCache`）。
- 键盘内设置面板由 Rime 页顶栏「编辑」进入，支持即时预览并在抬手时持久化（布局/反馈写入 `android_ime.json`，配色/主题色写入 `theme.yaml`）；色板末位「自定义」进入 HSV 选色子页，实时预览按 `50 ms` 节流（`KeytaoImeInteractionTuning.COLOR_PREVIEW_THROTTLE_MS`），颜色换算在 `KeytaoColorMath`。

| 设置面板元素 | Android 尺寸（dp；字号为固定 sp） |
| --- | --- |
| 内容与分隔线 | 单列，左右边距各 16；分隔线 1（边框色 40% alpha） |
| 分组标题 | 高 28，字 12；非首组前留白 8 |
| 开关行 / 三段配色 | 高 44；开关标签 14（限宽 60%）、控件 52×28、状态字 12；三段每段 56×28、字 12 |
| 滑杆行 | 高 56；文字基线 y=20，轨道 y=40 厚 4，滑块直径 16 描边 1 |
| 色板行 | 高 44；色点直径 24 间距 12，选中环 2 |
| 页脚按钮 | 行高 44；按钮高 36、字 13、间距 8 |
| 自定义颜色页 | 色相条 全宽×28 圆角 8；明度饱和度方块 全宽×min(140, 面板高−108) 圆角 8；预览行钉底高 44（色块 44×28 圆角 8，等宽 hex 12），行距 12 |

## Reload 与部署

部署由 `KeytaoAndroidChannel.deployImeData()` 经 `KeytaoRimeDeployClient` 启动 `:rime_deploy_coordinator`（`KeytaoRimeDeployService`），后者每批启动一次 `:rime_deployer`（`KeytaoRimeDeployWorkerService`）调用 `nativeDeployPackages()`。两个服务均使用 `foregroundServiceType="dataSync"` 前台通知防回收；编译结束后 worker 移除前台通知、停止服务、等待 `150 ms` 并调用 `KeytaoRuntimeLog.flush(200)` 后 `Process.killProcess(myPid())` 归还 librime 编译器持有的 native heap（client 侧预留 `350 ms` 退出宽限）。部署全部成功后写入 `keytao-ime.reload`（路径与签名 `<len>:<mtime_nanos>:<fnv1a64>` 由通用层 `ReloadStamp` 提供）。

部署进行中，已加载的 `:ime` 会话继续响应打字（首次按键后给出「正在部署中」提示），新会话则等待部署完成。IME 除在 `onStartInput` / `onStartInputView` 后台比对 stamp 外，活跃期间还通过 `FileObserver` 监听 `keytao-ime.reload` 与 `android_ime.json`，并在硬键 `onKeyDown` 经 1 秒节流的 `refreshAvailabilityFromHardware()` 触发后台刷新；stamp 变化时保留当前 session 句柄、调用 `nativeReinitialize()` 无部署重载并 `nativePrewarm()`，重载完成后刷新视图、主题与键盘配置。

方案安装（`smartExtractZipToPrivate`）校验 `/sdcard/keytao` 可写后交由 Rust 核心事务化解压与回滚，不在解压阶段提前写 reload stamp。

## 运行日志挂点

`KeytaoRuntimeLog` 经 `KeytaoNativeBridge.rtLog` 写入公共 NDJSON 日志（`:ime` 记为 `android-ime`，`:rime_deployer` 记为 `android-deploy`，主 App 通过 `adoptAppLogger` 复用）。首次 native init 前最多缓冲 32 条粗粒度元数据；逐键、逐帧、逐触摸仅在本地计数或 11 桶直方图累加，于 `onFinishInputView` / `onFinishInput` 汇总发送，不记录输入文本、候选、剪贴板、键值或配置明文。部署结束与 IME `onDestroy` 时调用 `KeytaoRuntimeLog.flush(200)`。

分享日志将 `keytao-runtime-log-<yyyyMMdd-HHmm>.zip` 导出至公共 `Download/KeyTao`（API 29+ 走 MediaStore Downloads pending 写入，API 24–28 写入后扫描，仅插入失败时回退 FileProvider），每次导出自动清理本应用超过 7 天的旧归档。

## 仪器化测试

`src/androidTest` 包含 `KeytaoImeEngineInstrumentedTest`、`KeytaoSenseVoiceInstrumentedTest`、`KeytaoAiSwipeGrowInstrumentedTest`、`KeytaoAnyFontInstrumentedTest`、`KeytaoKeyboardVariantsInstrumentedTest`、`KeytaoPerfAndroidSecondReviewInstrumentedTest` 等用例。运行 Rime 烟测示例：

```bash
cd flutter_app/android
./gradlew :app:connectedDebugAndroidTest \
  "-Pandroid.testInstrumentationRunnerArguments.expectedSchemaName=键道6" \
  "-Pandroid.testInstrumentationRunnerArguments.input=ba" \
  "-Pandroid.testInstrumentationRunnerArguments.expectedCandidate=不能" \
  "-Pandroid.testInstrumentationRunnerArguments.deployBeforeTest=true" \
  "-Pandroid.testInstrumentationRunnerArguments.expectedDeployedSchemas=keytao,keytao-dz,keytao-bj,keytao-cx"
```

仪器化测试把根目录隔离在 App cache 下的 `keytao-storage-tests`（仅 debuggable 构建接受），不触碰 `/sdcard/keytao`。方案源由 `src/androidTest/java/ink/rea/keytao_app/KeytaoSchemaFixture.kt` 按顺序获取：隔离目录已有方案 → `-Pandroid.testInstrumentationRunnerArguments.schemaFixture=<dir>` → `src/androidTest/assets/keytao-schema-fixture.zip` → 最小合成方案 `keytao_fixture`（仅门禁用例允许）。`switchingInstalledSchemesReloadsInOneProcess` 需传 `fixtureRoot` 参数，未传时跳过。

## 已知边界与有意偏离

- **禁用 fullscreen extract 模式**：`onEvaluateFullscreenMode()` 无条件返回 `false`，避免与悬浮/单手布局冲突；横屏矮屏由 `fittedToCompactLandscape()` 与悬浮模式处理。
- **不支持 Direct Boot**：未声明 `android:directBootAware="true"`，首次解锁前 `/sdcard/keytao` 不可访问，由系统回退自带输入法。
- **内嵌组字不渲染 `sel_start`/`sel_end` span**：软键盘默认使用悬浮编码条（带光标）；内嵌模式下未转换段未附加额外 span，且不上报 `candidatesStart` 的编辑器退回末尾光标。
- **部分 `EditorInfo` 变体未特化键位**：未针对 `EMAIL_ADDRESS` / `URI` 替换专用 `@` / `.com` 键。
- **单 service 会话**：当前一个 `KeytaoInputMethodService` 持有一个 session，未按多 display / 多窗口独立拆分。
- **本地构建依赖**：本地检查 Android Rust target 或运行 Gradle 测试需安装 NDK `27.0.12077973` 并导出 `ANDROID_NDK_HOME`（或 `ANDROID_NDK_ROOT` / `NDK_HOME`），并提前准备对应 ABI 的 librime 与 speech 运行库。

## 排查入口

- 用户目录与配置：`adb shell ls -la /sdcard/keytao`（检查 `keytao-ime.reload`、`theme.yaml`、`keyboard.yaml`、`android_ime.json`）。
- 运行日志：主 App 日志页分享 `Download/KeyTao/keytao-runtime-log-*.zip`，或用 `adb logcat` 过滤 `Keytao`、`KeytaoNative`、`InputMethodService`、`librime`。
- 桥接打包规则：`flutter_app/hook/build.dart` 显式向 Cargo 传 vendored Rime SDK 与 NDK 根目录，并始终传入私有库副本避免构建步骤删除 vendor 原文件；升级 NDK 或首次 release/LTO 构建后需核对 `libkeytao_app_bridge.so` 的 `Java_*` 导出与 16 KB 对齐。
