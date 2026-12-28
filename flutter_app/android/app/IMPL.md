# Android IME 实现说明

本文只记录 `flutter_app/android/app` 里的 Android 系统输入法前端实现，并按当前代码同步。

跨平台通用契约见 [输入法通用层实现规范](../../../docs/ime-common-layer.md)；本文只补充 Android `InputMethodService`、`InputConnection`、移动端键盘配置和 JNI bridge 的平台差异。

## 代码地图

- `src/main/AndroidManifest.xml`：注册主 App activity、`KeytaoInputMethodService`、部署前台服务和 FileProvider；声明共享根目录所需的文件访问权限。
- `src/main/res/xml/keytao_input_method.xml`：Android input-method metadata，声明 `zh_CN` keyboard subtype 和设置页入口。
- `src/main/res/raw/keytao_android_ime.json`：内置移动端键盘布局、键位 hint、上下滑动作、数字/符号页和高度配置。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt`：Android `InputMethodService` 前端，负责系统生命周期、硬键/软键分发、`InputConnection` 提交和打开 App 页面。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoImeEngine.kt`：Android 侧 engine facade，解析共享用户目录、shared data 目录、reload stamp，并通过 JNI 调用通用 runtime。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoNativeBridge.kt`：加载 `keytao_app_bridge` 并包装 native JNI 方法。
- `src/main/kotlin/ink/rea/keytao_app/AndroidKeyMapper.kt`：把 Android `KeyEvent` 转为 X11 keysym + Rime modifier mask。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoImeState.kt`：解析 Rust 返回的 `ImeState` JSON、通用 `CandidatePanelModel` 和 `ModeHintModel`。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt`：自绘移动端键盘和候选栏，只消费 state、theme、panel model 和移动端键盘配置。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoTheme.kt`：把 `keytao-theme` 的 resolved JSON 映射到 Android `Paint` 需要的颜色、字号和尺寸。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidPaths.kt`：统一 Android 用户目录、主题、移动端配置和 reload stamp 路径。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidImeConfig.kt`：加载用户目录下的 `keyboard.yaml` / `android_ime.json`，失败时 fallback 到内置 raw 配置；结果按文件签名缓存。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoEditorPolicy.kt`：解析 `EditorInfo`，产出 Enter 决策、Enter 键帽文案、初始键盘层和隐私模式（密码 / 免学习 / 免建议）。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoRimeInput.kt`：被拒按键与多字符 `rimeInput` 的结果保序规则，抽成 `KeytaoRimeKeySink` 便于单测。
- `src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidChannel.kt`：Android 文件安装 adapter；方案、主题和 reload stamp 只写入 `/sdcard/keytao`，负责文件访问权限请求，不执行数据迁移。
- `crates/keytao-app-core/src/android_jni/mod.rs`：Android JNI bridge，直接创建 `keytao_core::ImeRuntime` / `ImeRuntimeSession`，并调用 `keytao-theme` 生成主题和 UI model JSON。
- `scripts/build-android-librime.sh`：按 ABI 从固定源码版本构建并导入 Android librime SDK。
- `scripts/android-librime-runtime.sh`：Android ABI runtime 管理脚本，导入/校验 `librime.so` 闭包，并同步到 Gradle `jniLibs` 和 assets。
- `crates/librime-sys/build.rs`：本地 patched `librime-sys`，Android target 会按 ABI 自动查找 `vendor/librime/android/<abi>`，并要求 Android NDK sysroot。

Flutter 主 App 不处理 Android 输入法按键热路径。它负责下载安装方案、触发部署/reload stamp、展示状态和打开配置页面；系统输入由 Android `InputMethodService` 负责。

Toolbar schema logos are rendered at deployment in `:rime_deployer`, after all schema steps succeed and before the reload signal. Source lookup in the Rime user root is `<schema_name>.svg`, `<schema_name>.ico`, `<schema_id>.svg`, `<schema_id>.ico`, `logo.svg`, `logo.ico`; the first usable file wins. SVG text must be converted to outlines. The keyboard only reads `.keytao-logo/<schema_id>.png` on a dedicated executor, checks the 1 MiB and 512-pixel limits before decoding, and caches by stable schema ID, file mtime, and reload generation. Schema changes and deployment reloads refresh it; missing or unusable PNGs retain the built-in logo with the existing drawing bounds and alpha.

## Android 官方契约对齐点

Android 系统输入法必须通过 framework 注册和运行：

- `AndroidManifest.xml` 中的 service 使用 `android.permission.BIND_INPUT_METHOD`，intent filter 使用 `android.view.InputMethod`。
- `android.view.im` metadata 指向 `res/xml/keytao_input_method.xml`。
- service 继承 `InputMethodService`，通过 `onCreateInputView()` 返回输入法窗口 view。
- 文本提交、composition 和 editor action 只通过当前 `InputConnection` 操作。
- 不能直接写目标 App 的 View，也不能假设目标 App 一定支持完整 preedit。

参考：

- [Creating an input method](https://developer.android.com/develop/ui/views/touch-and-input/creating-input-method)
- [InputMethodService](https://developer.android.com/reference/kotlin/android/inputmethodservice/InputMethodService)
- [InputConnection](https://developer.android.com/reference/android/view/inputmethod/InputConnection)

## 系统注册

`AndroidManifest.xml` 当前注册：

```xml
<service
    android:name=".KeytaoInputMethodService"
    android:exported="true"
    android:label="@string/keytao_ime_name"
    android:permission="android.permission.BIND_INPUT_METHOD">
    <intent-filter>
        <action android:name="android.view.InputMethod" />
    </intent-filter>
    <meta-data
        android:name="android.view.im"
        android:resource="@xml/keytao_input_method" />
</service>
```

`keytao_input_method.xml` 声明：

- `settingsActivity="ink.rea.keytao_app.MainActivity"`，系统设置页可回到 KeyTao 主 App。
- `supportsSwitchingToNextInputMethod="true"`。这是对 framework 的承诺，因此键盘必须自带出口：功能面板首页在 `shouldOfferSwitchingToNextInputMethod()` 为真时显示「切换输入法」（`switchToNextInputMethod(false)`），并常驻「输入法列表」（`showInputMethodPicker()`）；字母层 `123` 键长按也直接切到下一个输入法。
- subtype 使用 `zh_CN` / `keyboard`，声明 `isAsciiCapable=true`，并固定 `subtypeId="0x0a01b2c3"`，避免以后改 label/locale 时哈希出的 id 变化把用户已启用的 subtype 设置重置。

Manifest 声明 `MANAGE_EXTERNAL_STORAGE`、`WRITE_EXTERNAL_STORAGE`（maxSdkVersion 29）、`READ_EXTERNAL_STORAGE`（maxSdkVersion 32）及 `requestLegacyExternalStorage="true"`。API 30+ 检查 `Environment.isExternalStorageManager()`，App 打开本包所有文件访问设置，无法打开时进入通用页面；API 24–29 检查并运行时申请 WRITE 权限。部署服务 `KeytaoRimeDeployService` 声明 `foregroundServiceType="dataSync"`，配套 `FOREGROUND_SERVICE` / `FOREGROUND_SERVICE_DATA_SYNC` 权限。

Android 不需要像 macOS TIS 或 Windows TSF 那样写系统注册表/输入源数据库；安装 APK 后，用户仍需要在系统输入法设置里启用 KeyTao 输入法。

主 App 的 `MainActivity` 使用 `adjustResize`，Flutter 页面通过系统窗口 inset 响应软键盘。这个避让属于宿主 App；IME service 本身只提供标准 input view 高度，不在输入法层伪造 App 布局。

## 初始化和进程模型

正常流程：

1. Android 系统按需创建 `KeytaoInputMethodService`。
2. `onCreate()` 创建 `KeytaoImeEngine(applicationContext)`。
3. `KeytaoImeEngine.userDir` 通过 `KeytaoAndroidPaths.userRootOrNull(context)` 在后台解析唯一共享目录；未解锁、未挂载、缺权限或目录不可读写时等待。所有进程均不执行数据迁移，IME 不执行部署。
4. 如果 APK assets 中存在 `keytao-rime-data/default.yaml`，先解包到用户目录下的 `rime-data`。
5. 查找 shared data 目录，要求目录中至少有 `default.yaml`。
6. `KeytaoNativeBridge.engineAvailable()` 确认 native library 已加载。
7. `nativeInit(userDir, sharedDir)` 在 Rust 侧创建 `ImeRuntime::with_dirs()` 并执行 `init()`。
8. `nativeCreateSession()` 创建独立 `ImeRuntimeSession`，service 持有 session handle。
9. `onDestroy()` 调用 `nativeDestroySession(session)`。

显示路径线程规则：**no engine monitor runs on the main thread during show**。`onStartInput`、`onStartInputView`、`applyReadiness`、`applyKeyboardPresentation` 及其同步调用链不得在主线程取得 `KeytaoImeEngine` monitor，即使是可能直接返回的 `@Synchronized` setter；reload 可能持有同一把锁数秒。目录探测、`nativeInit`、reload、编辑器策略、ASCII 模式恢复、组字清理及 Rime 方案/开关读取统一通过 `engine.runInBackground` 串行执行，仅将结果 post 回主线程更新内存快照与 view。逐键输入路径保持原样。

`scheduleEditorUpdate()` 在 `onStartInput` 和 show 时都先检查 reload，再应用捕获的编辑器策略及 ASCII 模式，最后读取 state；硬件键盘不显示软键盘也能在换输入框时发现部署更新。`onStartInput` 才额外清除旧组字，重复 `onStartInputView` 不主动清除组字。`KeytaoEditorUpdate` 固定这组后台步骤，失败时不继续读取状态；策略失败保留 `editorUpdatePending` 门禁，不能凭旧 READY 快照放行，后续 input/view 生命周期重试。策略任务完成前保持 `inputAvailable=false`，readiness 回调也不能提前放行；editor generation 丢弃旧输入框及 finish/destroy 之后的策略回调，若等待期间宿主移光标使本地组字失效，则先在后台补清除再释放门禁。Rime 选项另以请求 generation 丢弃旧快照；show/readiness 必须调用 `refreshRimeOptions(inBackground = true)`，已有交互入口保留同步刷新及模式切换顺序。`onFinishInput` 的组字清理也在同一后台队列执行。`KeytaoAndroidImeConfig.load()` 与 `KeytaoThemeResolver.resolve()` 按文件签名缓存，命中时只做几次 `stat`；会写盘的 `ensureDefaults()`（补默认 `keyboard.yaml`）只在后台预热时调用，不在输入路径上。

当 `editorUpdatePending=true` 时，`commitDirect()` 和 `commitLineBreak()` 一律将 engine 视为未就绪，只更新本地快照，由待处理的编辑器回调随后发布真实 state，避免主线程等待 engine monitor。

空帧自愈：`rebuildInteractiveRects()` 遇到零尺寸时保留已有矩形；全高符号层没有行时回退到 letters 并延后记录 `error/config_rows_empty`。`onDraw` 结束时，尺寸有效、候选面板未展开且按键/工具栏矩形均为空，则每次 `onStartInputView` 会话最多重建一次并请求下一动画帧，延后记录 `render/empty_frame` 的 layer、rows、panel、schema_ready，布尔门禁防止循环。内容过渡起点和进度统一使用 `SystemClock.uptimeMillis()`，完成日志通过 `post` 离开 draw 后发送；draw 内不执行 JNI 或日志 IO。

Insets 规则：输入法窗口固定为全透明满屏高度（`applyFullHeightImeWindow`，覆盖 `onCreateInputView`/`setInputView`/`onStartInputView`/`onWindowShown`/`onConfigurationChanged`），宿主填满窗口高度并在 `onLayout` 中将键盘贴底布局，`onComputeInsets` 将键盘顶边作为 content/visible top Insets 上报，触区仅覆盖键盘（含云候选栏、AI 面板与单手切换按钮）。这样系统窗口管理器（包括华为 EMUI/HarmonyOS 智慧多窗悬浮窗避让等）能拿到非零键盘顶边起点而非零 Insets，与主流第三方输入法窗口形态一致。FULL/ONE_HANDED/FLOATING 共用满屏窗口；FLOATING 将 content/visible top Insets 设为 host 底边以保持底层编辑器全高；首帧宿主或键盘尚未完成有效布局时，将 content/visible top Insets 兜底为窗口高度并清空触区，待首次有效布局后仅追加一次 `requestLayout()` 触发系统重算 Insets。

当前实现是一进程一个 service session。Android framework 通常一个输入法 service 同时服务当前 focus editor；如果后续要支持多 display、多窗口并发或更细粒度 input context，可以把 session 生命周期从 service 级下沉到 editor/input connection 级。

## 空格长按语音输入

空格无自定义长按或候选动作、无组字、未打开表情/符号搜索、编辑器隐私策略允许且当前所选语音引擎可用时，显示麦克风键角提示及「空格，长按语音输入」无障碍标签。引擎在每次开始听写时从 `no_backup/voice-recognition-engine` 读取（`keytao:sensevoice` 或系统识别服务组件，空值为跟随系统），App 内切换立即生效；已选 SenseVoice 但模型缺失或当前 ABI 缺少 `libkeytao_speech.so` 时，行为与已选系统引擎失效一致（不提供语音入口，且绝不静默回退到系统识别器）。

键盘通过小接口 `KeytaoVoiceRecognizer` 统一系统 `SpeechRecognizer` 与离线 `SenseVoiceRecognizerClient`，两者回调同一套 `RecognitionListener`（`onReadyForSpeech`、`onRmsChanged`、`onBeginningOfSpeech`、`onPartialResults`、`onEndOfSpeech`、`onResults`、`onError`），共享 `KeytaoVoiceInput`、取消规则、权限页与语音栏。实时识别文本以 `fixed + open` 作为 composing text 上屏，最终文本一次性替换提交；再次轻按空格或语音栏波形区会调用 `stopListening()` 结束录音并转写，点击关闭按钮或其他键取消并丢弃。

离线 SenseVoice 运行在独立进程 `android:process=":speech"`（`KeytaoSpeechService`，`exported="false"`）：`libkeytao_speech.so` 仅在该进程加载，键盘 `:ime` 与 App 进程仅通过 `BaseDexClassLoader.findLibrary("keytao_speech")` 探测 ABI 支持，绝不加载该库。音频在 `:speech` 进程内以 `AudioRecord`（`VOICE_RECOGNITION`，16 kHz 单声道 16 bit，独立音频优先级线程）采集并先于模型加载启动（最多缓冲 30 s 避免丢开头），仅文本、电平与状态经 `Messenger` 跨进程传递，每条消息携带听写序号，过期消息一律丢弃。`bindService` 使用 `BIND_AUTO_CREATE`（API 29+ 附加 `BIND_INCLUDE_CAPABILITIES`），首次听写按需绑定，结束后保活 60 s 自动解绑并在 `onDestroy` 立即退出进程释放约 295 MB 内存；进程意外死亡时有已识别文本则提交已识别内容，否则按无结果结束，下次听写重新绑定。结束条件按采样计数：说话后停顿 2 s 自动提交、无语音 6 s 超时结束（不触发系统路径的二次重试）、再次按键或总时长满 5 分钟，读错、1 s 无数据或被通话/其他应用静音（`AudioRecordingCallback`）时释放麦克风并交付已识别文本。模型路径与版本随每次启动传入，听写中替换/删除模型不影响当前会话，下次听写重新打开新文件。

缺少录音权限时，仅启动同 IME 进程的非导出透明 `KeytaoVoicePermissionActivity` 请求权限并结束，用户需再次长按。永久拒绝标记保存在私有偏好中，权限授予后清除。取消、输入切换/结束、视图隐藏、隐私变化、打开搜索及销毁均递增 generation，并在主线程取消和销毁识别器；所有识别回调先检查 generation 与当前编辑器/隐私状态，迟到结果不会提交。单元测试覆盖回调顺序、取消后迟到更新、进程死亡（有/无文本）、字段切换、再次按键、无语音结束、60 s 解绑、解绑期间启动、引擎切换与模型缺失；`KeytaoSenseVoiceInstrumentedTest` 在 `:speech` 进程使用真实模型与 debug 专属 `zh.wav` 音源验证端到端识别、部分结果、进程隔离与 60 s 退出。

## 用户目录和 shared data

2026-09-27 owner decision：Android 唯一数据根目录为 `Environment.getExternalStorageDirectory()/keytao`（通常显示为 `/sdcard/keytao`），让用户就地编辑全部文件；App、`:ime`、`:rime_deployer` 同 UID、分别解析同一路径。方案、custom YAML、theme.yaml、keyboard.yaml、android_ime.json、rime-data、build、用户词库、reload stamp、clipboard 和 log 全部在此目录，无应用目录回退、复制或同步。

解析要求用户已解锁、外部存储已挂载、权限已授予、目录存在或可创建且可读写。只缓存成功；失败探测节流 500 ms，慢调用不持有路径锁。`NOT_UNLOCKED_OR_NOT_MOUNTED` 对应 IME 准备中文案，输入视图显示时每秒重试、每次最多 30 次，隐藏/销毁取消；恢复后重新加载布局与主题。`PERMISSION_MISSING` 显示「请在 KeyTao App 中开启文件访问权限」，只在再次显示输入视图时探测，不消耗定时重试预算。App 安装/部署缺权限时返回「需要文件访问权限」。

2026-09-28 owner decision：不进行数据迁移，直接使用 `/sdcard/keytao`，唯一授权门槛是文件访问权限。旧 `<getExternalFilesDir(null)>/keytao`、`<filesDir>/keytao` 不读取、复制、清理或删除，也不影响共享目录解析。App 启动、恢复及授权返回后仅重置失败解析的重试节流，不触发自动部署。Android 11+ 使用所有文件访问权限设置，旧版请求 `WRITE_EXTERNAL_STORAGE`；引导中的文件访问权限步骤只检查 `granted && writable`。安装和手动部署继续使用同一共享目录。

代价：需要所有文件访问权限，数据对持有同类权限的其他 App 可见，并承担共享存储 FUSE 开销。FileProvider 通过 `external-path path="keytao/clipboard/"` 分享媒体。

其中常见文件：

- `default.yaml`、`keytao.schema.yaml`、`*.dict.yaml`、`lua/`、`opencc/`：Rime 方案和运行时数据。
- `theme.yaml`：用户主题，交给通用 `keytao-theme` 解析。
- `android_ime.json`：移动端键盘布局和手势配置。
- `keytao-ime.reload`：App 部署后写入的 reload stamp。

`KeytaoImeEngine.findSharedDataDir()` 只使用 `<root>/rime-data`，要求其中存在 `default.yaml`。如果 APK 内置了 `src/main/assets/keytao-rime-data`，`KeytaoImeEngine` 会在后台初始化时解包到此处。若 native runtime 或 shared data 不可用，`nativeReady=false`，Android 软键会提示运行库未就绪，硬键交还系统，不在 Kotlin 层伪造 Rime 状态。

## Android ABI runtime 闭包

Android 复用 `keytao-core` 的 Rime 调用逻辑，native `librime` 由 `scripts/build-android-librime.sh` 按 ABI 从源码构建，再调用 `import-sdk` 导入。仓库不提交 `.so` 二进制；SDK 布局为：

```text
vendor/librime/android/<abi>/
  include/rime_api.h
  lib/librime.so
  lib/libc++_shared.so
  rime-data/default.yaml
  librime-release.txt
```

构建固定使用 NDK `27.0.12077973`、API 24、`ANDROID_STL=c++_shared`，读取 `scripts/librime-versions.env` 的 `LIBRIME_VERSION` 和固定插件 ref；`LIBRIME_VERSION` 环境变量可覆盖版本，Release 的 `librime_version` dispatch input 也传入该变量。Lua、grammar、predict 和 levers 模块合并进 `librime.so`，不依赖 `libFcitx5*`；`libc++_shared.so` 来自同一 NDK。`librime-release.txt` 记录实际版本和 `source-<sha>`。

`scripts/patches/librime-android.patch` 固定收录 fcitx5-android/prebuilder 的 librime 补丁：`RimeSetOption` 必须保留 `save_options` 持久化，否则用户开关会在重启后重置；同时保留 deprecated-config 兼容处理。LevelDB 禁用 snappy，与现有 Android 库和已写入的数据保持一致。

发布 APK 支持三个 ABI（runtime 导入脚本另保留 x86 SDK 支持）：

| Android ABI | Rust target |
| --- | --- |
| `arm64-v8a` | `aarch64-linux-android` |
| `armeabi-v7a` | `armv7-linux-androideabi` |
| `x86_64` | `x86_64-linux-android` |

脚本入口：

```sh
# Build and import one release ABI, or all three.
scripts/build-android-librime.sh --abi arm64-v8a
scripts/build-android-librime.sh --all

# Import an existing source-built Android librime SDK.
scripts/android-librime-runtime.sh import-sdk --abi arm64-v8a --source /path/to/android-librime-sdk

# Verify version, exported modules, dependency closure and ELF alignment.
scripts/android-librime-runtime.sh verify --all

# Build split Flutter APKs for the three release ABIs.
(cd flutter_app && flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64,android-x64)

# Print the Rust build environment for one ABI.
source <(scripts/android-librime-runtime.sh env --abi arm64-v8a)
cargo check -p keytao-core --target aarch64-linux-android
```

`import-fcitx5-rime` 保留为回滚入口，默认使用 env 文件中固定的 `FCITX5_ANDROID_VERSION`；`ANDROID_LIBRIME_EXPECTED` 只校验该回滚路径，librime 升级不需要修改它。回滚后必须同步完整 APK 依赖闭包到 Gradle 默认的 `src/main/jniLibs/<abi>`，使旧 runtime 需要的 Fcitx5 依赖也进入 APK：

```sh
# Roll back one ABI to the pinned Fcitx5 Android plugin runtime.
scripts/android-librime-runtime.sh import-fcitx5-rime --abi arm64-v8a
scripts/android-librime-runtime.sh sync --abi arm64-v8a --assets-dir flutter_app/build/app/generated/keytao/assets
```

Gradle `preBuild` 会自动执行：

```text
scripts/android-librime-runtime.sh sync --all --assets-only --android-app-dir flutter_app/android/app --assets-dir flutter_app/build/app/generated/keytao/assets
```

Gradle 只同步 shared data assets；native libraries 由 `flutter_app/hook/build.dart` 打包。构建 Android Rust target 时，本地 patched `librime-sys` 会强制要求：

- matching ABI 的 `vendor/librime/android/<abi>/include/rime_api.h`
- matching ABI 的 `vendor/librime/android/<abi>/lib/librime.so`
- Android NDK sysroot：`ANDROID_NDK_HOME`、`ANDROID_NDK_ROOT` 或 `NDK_HOME`

CI release job 为三个发布 ABI 从源码构建并校验 runtime，按构建脚本、patch、env 文件、NDK 版本和 ABI 缓存 `vendor/librime/android/<abi>`。命中缓存后仍在每次发布通过 `fetch-librime` 重新获取 OpenCC 和基础 `rime-data`。随后 Flutter 构建 split APK；Gradle 同步 assets，native-assets hook 为每个目标 ABI 打包 Rust bridge、`librime.so` 和 `libc++_shared.so`。

## 通用 runtime 接入

Android 直接在 `crates/keytao-app-core/src/android_jni/mod.rs` 暴露 JNI，不经过 `keytao-core-ffi` C ABI。原因是 Android 主库本身已经是 Rust bridge library，JNI 可以直接调用 Rust crate。

JNI 方法和通用层映射：

| JNI 方法 | 通用层方法 |
| --- | --- |
| `nativeInit(userDir, sharedDir)` | `ImeRuntime::with_dirs()` + `init()` |
| `nativeCreateSession()` | `ImeRuntime::create_session()` |
| `nativeDestroySession(session)` | drop `ImeRuntimeSession` |
| `nativeSessionState(session)` | `ImeRuntimeSession::state()` |
| `nativeProcessKey(session, keyval, modifiers)` | `ImeRuntimeSession::process_key_result()` |
| `nativeSelectCandidate(session, index)` | `ImeRuntimeSession::select_candidate()` |
| `nativeChangePage(session, backward)` | `ImeRuntimeSession::change_page()` |
| `nativeReset(session)` | `ImeRuntimeSession::reset()` |
| `nativeSetAsciiMode(session, enabled)` | `ImeRuntimeSession::set_ascii_mode()` |

Rust 返回 JSON，Kotlin 只反序列化：

- 原始 `ImeState` 字段：`committed`、`preedit`、`cursor`、`candidates`、`highlightedCandidateIndex`、`page`、`isLastPage`、`selectKeys`、`asciiMode`。
- `accepted`：本次按键是否被 librime 接受。
- `candidatePanel`：由 `keytao-theme::ResolvedImeTheme::candidate_panel_model()` 生成。
- `modeHint`：由 `keytao-theme::ResolvedImeTheme::mode_hint_model()` 生成。

因此 Android Kotlin 层不直接读取 librime context/menu/status，也不自己决定候选 label、候选高亮或 mode hint 文案。

## 按键模型

硬键路径在 `KeytaoInputMethodService.onKeyDown()` / `onKeyUp()`：

1. Shift key down 只记录 pending，不立即切换中英；Ctrl / Alt / Meta 同按时不置位，release 再复核一次，切换编辑器和结束输入时清除 pending。
2. 如果 Shift 按住期间出现其它 keyDown，清掉 pending，避免 Shift+letter 被当成 solo Shift。
3. 编辑器声明为密码框或数字/电话/日期类时整段交回系统（见「EditorInfo 契约」）。
4. `AndroidKeyMapper.fromAndroidKeyEvent()` 把 Android key event 转为 X11 keysym + Rime modifier mask。
5. Meta 系统组合无论是否组字都先交回宿主。其余 bypass 判定调用 `nativeShouldBypassKey(session, keysym, mask)`，即通用层 `key_policy::should_bypass_empty_composition`：空 composition 下的导航/编辑类键提前放行；**`ascii_mode` 不是 bypass 判据**，英文模式下按键仍要进 librime 的 `ascii_composer`，Ctrl/Alt 组合也先送 Rime。Kotlin 不再自己维护 keysym 白名单。
6. 有组字时无修饰 Return 调用 `nativeProcessEnter()`，与软键共用 Rime 优先、被拒时提交原始编码的规则；其它按键调用 `nativeProcessKey()`。
7. `accepted=false` 时先应用该结果已有的 commit / composition，再放行原按键给系统；不能因为 preedit 仍存在就吞掉 Rime 拒绝的 Ctrl 等快捷键。
8. `accepted=true` 时按 `ImeState` 应用到 `InputConnection` 并消费按键。

移动端 `englishMode` 默认 `schema`。安装 Easy English 后，中/En 和配置的中英切换键会在当前 Rime 方案内清掉未上屏的 composition，再切换到英文候选。返回中文时恢复之前的方案及选项，包括临时 `ascii_punct`。未安装英文方案或用户选择 ASCII 时，中/En 使用 `ascii_mode`。敏感输入框及直通宿主也使用 `ascii_mode`。在方案列表中点 Easy English 可直接启用其独立方案。

Android keysym 基线：

| Android key | X11 keysym |
| --- | --- |
| Space | `0x0020` |
| Backspace | `0xff08` |
| Tab | `0xff09` |
| Return | `0xff0d` |
| Escape | `0xff1b` |
| Home / End | `0xff50` / `0xff57` |
| Left / Up / Right / Down | `0xff51` / `0xff52` / `0xff53` / `0xff54` |
| PageUp / PageDown | `0xff55` / `0xff56` |
| Delete | `0xffff` |
| Shift_L / Shift_R release | `0xffe1` / `0xffe2` + `RIME_RELEASE_MASK` |

modifier mask 只保留：

- Shift：`0x0001`
- CapsLock：`0x0002`，保留 toggle 状态供通用层折叠到字符大小写，随后剥离 Lock bit
- Control：`0x0004`
- Alt：`0x0008`
- Meta / Super：`1 << 26`，用于通用层系统快捷键透传
- Release：`1 << 30`

NumLock、鼠标状态不进入 Rime mask。

硬键的 `getUnicodeChar()` 与软键的 `fromText()` 都调用 `nativeTextToKeysym()`，由通用层 `key_policy::keysym_for_text` 决定（Latin-1 直通，其余 `0x01000000 | codepoint`），返回 0 表示「不要送 Rime，交给宿主或直接上屏」。硬键也不能把 Unicode 标量直接作为 keysym，否则 `（`（U+FF08）会与 `XK_BackSpace` 冲突。dead accent 标志、无效标量和孤立 surrogate 不送给 Rime。Rime 拒绝软键 keysym 时，Android 按 `fallbackValue` 直接 `commitText()`，不会丢字。

### 被拒按键与多字符 rimeInput 的保序（`KeytaoRimeInput`）

Rime 拒绝一个按键之前，往往已经把上一段组字提交掉了（`ascii_composer` 切模式、顶字自动上屏都是这样）：同一个结果里 `accepted=false` 但 `committed` 非空。所以硬键 `onKeyDown()`、软键 `handleTextInput()`、`handleBackspace()` 和 solo Shift release 的 fallback 分支都先调 `KeytaoRimeInput.applyRejectedResult()` 把该结果应用掉（提交 `committed`、清掉宿主残留的 composing region），再把按键交给宿主或 `commitText(fallbackValue)`；顺序与 iOS `applyRejectedKeyFallback()` 一致。

一个键位的 `rimeValue` 可能是多字符编码，`KeytaoRimeInput.feedSequence()` 先通过无副作用的 `canProcessText()` 验证全部 code point 都能映射，再逐字符送 Rime 并**逐次按序应用**每个结果。任意字符无法映射时整串尚未送入引擎，直接回退完整 `fallbackValue`，避免半截 preedit 被覆盖。旧实现只保存最后一个结果，序列中途触发的自动上屏会被最后一个 state 覆盖，造成永久丢字。中途遇到被拒按键时同样先应用该结果，再 `reset()` + 提交尚未消费的编码后缀；首键即被拒时仍提交完整 `fallbackValue`。预检后运行期仍返回 null 时也只补未消费的后缀。后缀按 Unicode code point 计算，不能截断 surrogate pair，也不能重复提交已上屏的编码前缀。

这两条规则抽成 `KeytaoRimeInput` + `KeytaoRimeKeySink` 接口，`KeytaoRimeInputTest` 用假 sink 断言调用顺序，不需要跑起 `InputMethodService`。

`AndroidKeyMapperTest` 覆盖 Unicode 转换委托（包括全角字符与 supplementary scalar）、数字字符、dead accent / 非法标量、CapsLock / Shift / Meta mask 和 solo Shift 的组合键门控。`KeytaoRimeInputTest` 还验证 solo Shift 的 press、press commit、release 顺序，以及硬键被拒时保留仍在的 preedit。

## Shift 与中英切换

硬键 solo Shift release 当前按通用基线处理：

1. 无 Ctrl / Alt / Meta 的 Shift key down 记录到 `pendingModifierTap`；release 也复核修饰键。输入框切换和结束输入会清除 pending，敏感或直通输入框不切换引擎模式。
2. 如果期间没有其它 keyDown，Shift key up 先发送对应 `XK_Shift_L` / `XK_Shift_R` 的 press（mask `0`）并应用可能的 commit，再发送 release（`RIME_RELEASE_MASK`）。`ascii_composer` 必须先观察到 press 才会执行 schema 的 `commit_code` 等切换规则，只有 release 会绕过这条路径。
3. 如果 Rime 接受或返回的模式已变化，应用返回状态。不能在已切换的模式上再次执行 fallback，否则带 commit 的拒绝结果可能切换两次。
4. 如果 Rime 不接受且模式没变，先应用可能存在的 commit，再调用 `setAsciiMode(!currentState.asciiMode)` 作为 fallback。

软键盘上的 `中/英` 键不模拟 Shift；它直接调用 `setAsciiMode()`，因为移动端用户预期是显式模式键，而不是硬件键盘的 Shift release 行为。

软键盘 Shift 是 Android adapter 本地状态，不进入通用 `ImeState`：

1. `OFF`：默认小写。
2. `ONCE`：点一次 Shift，下一次字母输入大写，输入后自动回到 `OFF`。
3. `LOCKED`：在系统双击窗口内连续点两次 Shift，进入持续大写；再次点 Shift 回到 `OFF`。

## 软键盘与移动端配置

移动端键盘配置不进入通用 `ImeState`，属于 Android adapter 配置。加载顺序：

1. 用户目录下的 `keyboard.yaml`（经 `nativeResolveKeyboardJson()`）
2. 用户目录下的 `android_ime.json`
3. `res/raw/keytao_android_ime.json`

`keyboard.yaml` 和 `android_ime.json` 同时存在时，缺失的行数组仍直接回退到 bundled raw 默认配置；`android_ime.json` 继续覆盖运行时设置，不占用布局 fallbackRoot。解析后仍为空的层记录 `error/config_rows_empty`，保留内建行的最终兜底。

`keytao-theme` 已经把移动端布局从共享 `ResolvedImeTheme` 拆到独立的 `mobile_layout`，所以 `theme.yaml` 里的 `keyboard:` 段不再作为 Android 布局来源，`resolvedThemeKeyboard()` 这条死路径已删除。

配置字段：

| 字段 | 含义 |
| --- | --- |
| `keyboardHeightDp` | 键盘区域高度 |
| `candidateBarHeightDp` | 候选栏高度 |
| `keyboardBottomInsetDp` | 底部预留高度，用于避开 Android 输入法切换器、导航手势条等系统覆盖区域 |
| `swipeThresholdDp` | 上下滑识别阈值 |
| `rows` | 键盘行和键位 |
| `label` | 键帽主文本 |
| `value` | 默认输入文本 |
| `rimeValue` | 中文状态下优先送入 Rime 的按键序列；Rime 不接受时回退到 `value` |
| `hint` | 键帽右上角提示 |
| `weight` | 行内宽度权重 |
| `style` | 可选样式类；当前内置支持 `accent`，后续按同一字段扩展键帽样式 |
| `action` | 点击动作 |
| `swipeUp` | 上滑动作；未显式配置时，会复用当前中英状态下的长按动作，再 fallback 到单字符 `hint` |
| `swipeDown` | 下滑动作 |
| `longPress` | 长按动作；未显式配置时，单字符 `hint` 会作为长按输入 fallback |
| `asciiLongPress` | 英文状态下覆盖长按动作 |
| `numberRows` | 独立数字键盘行配置 |
| `symbolRows` | 独立符号键盘行配置，`#+=` 默认切到这一层 |
| `asciiLabel` / `asciiValue` | 英文模式下覆盖键帽显示和直接输入值 |
| `asciiAction` | 英文模式下覆盖点击动作 |

当前支持动作：

- `input`：输入文本，单字符会转成 X11 keysym 送 Rime；多字符或 ascii mode 下直接提交。
- `directInput`：绕过 Rime，直接 `commitText(value, 1)`；用于移动端底部标点长按等必须立即上屏的键。
- `rimeInput`：将 `value` 按 Unicode code point 拆成按键序列送入 Rime；`fallbackValue` 用于 Rime 不接受或英文状态下的直接提交。
- `backspace`：有 composition 时送 `XK_BackSpace`；没有 composition 时直接 `deleteSurroundingText(1, 0)`，不再同步调用 Rime，避免长按回删宿主输入框正文时阻塞 UI。
- `enter`：有 composition 时送 `XK_Return`，否则执行 editor action 或发送 Enter key event。
- `space`：有 composition 时送 `XK_Space`，否则直接提交空格。
- `shift`：切换 Android 软键盘三态大小写状态：`OFF` / `ONCE` / `LOCKED`。
- `mode`：调用 `setAsciiMode()`。
- `openPage`：先隐藏当前输入法窗口，再打开/置顶主 App 并携带 `keytao_page` extra。
- `keyboardPicker`：调用 `InputMethodManager.showInputMethodPicker()`。
- `nextInputMethod`：调用 `switchToNextInputMethod(false)`（API 28 以下走 `InputMethodManager.switchToNextInputMethod(token, false)`），失败时回退到系统选择器。
- `keyboardMode`：切换移动端软键盘层，例如 `numbers` / `letters`。
- `nextCandidatePage` / `previousCandidatePage`：调用 `changePage(false/true)`。
- `reset`：调用 `reset()` 清当前 composition。
- `rimeMenu`：读取当前方案及其 schema `switches`，打开结构化设置页，不向 librime 发送 F4。
- `rimeSchema` / `rimeOption`：直接调用 session 级方案选择或选项 API；布尔项切换实际 `name`，单选组依次关闭旧 option、开启下一项，然后刷新结构化设置页。
- `panel`：Android 本地功能面板命令，例如 `rime` / `clipboard` / `pasteMedia:<key>` / `close`；不进入 Rime。媒体项在宿主声明接受对应 MIME 时通过 `InputConnectionCompat.commitContent` 授予临时读取权限；接口不可用、拒绝或提交失败时回写系统剪贴板，提示「已复制到系统剪贴板，请在输入框长按粘贴」。
- `edit`：Android `InputConnection` 编辑命令，例如 `toggleSelection`、`selectLeft`、`selectRight`、`selectAll`、`copy`、`cut`、`paste`、`lineStart`、`lineEnd`、`tab`；不进入 Rime。

内置配置当前把顶排 q-p 的 hint 长按/上滑映射为 1-0，并在 a-l / z-m 上提供常用符号长按/上滑输入。未单独声明 `swipeUp` 时，Android 会复用长按动作，所以 `m` 上滑/长按 `=` 会走 Rime 输入路径，底部 `!` / `?` 上滑/长按则按配置走 `directInput` 立即上屏。`123` 映射为数字键盘，数字页 `#+=` 映射为符号键盘，`ABC` 映射回字母键盘。模式键点击切换中英，空格键只负责空格和输入态重置，不再承担打开主题页动作。

中英状态会影响软键盘符号：例如字母页的 `，` / `。` 在英文模式下显示并输入 `,` / `.`；符号页也通过 `asciiLabel` / `asciiValue` 在中文符号和英文符号之间切换。

## EditorInfo 契约

`onStartInput` / `onStartInputView` 会把 `EditorInfo` 交给 `KeytaoEditorPolicy`：

| 编辑器声明 | KeyTao 行为 |
| --- | --- |
| `TYPE_TEXT_VARIATION_PASSWORD` / `VISIBLE_PASSWORD` / `WEB_PASSWORD` / `TYPE_NUMBER_VARIATION_PASSWORD` | `set_input_policy(composing=false, learning=false)`：按键完全不进 librime，没有 preedit / 候选，也不可能写用户词库；同时禁用剪贴板记录与建议、清空退格恢复栈和最近提交缓存 |
| `IME_FLAG_NO_PERSONALIZED_LEARNING`（无痕） | `set_input_policy(composing=true, learning=false)`：保留组字，关闭学习、剪贴板记忆与建议 |
| `TYPE_TEXT_FLAG_NO_SUGGESTIONS` | `set_input_policy(composing=true, learning=false)`：保留组字，关闭学习、剪贴板记忆与建议 |
| `TYPE_CLASS_NUMBER` / `PHONE` / `DATETIME` | 直接切到数字层，并强制走 `commitText()` 直通（这类编辑器的 `DigitsKeyListener` 会静默吞掉汉字）；离开时自动切回字母层 |
| `imeOptions` 的 `IME_ACTION_*` 与 `actionLabel` | Enter 键帽显示对应文案（优先 `actionLabel`，否则「前往/搜索/发送/下一项/完成/上一项」）；多行编辑器保留布局自带的换行键帽 |

隐私模式还会联动剪贴板：`ClipboardManager.OnPrimaryClipChangedListener` 只在 `onStartInputView` ~ `onFinishInputView` 之间注册（不再是整个 `:ime` 进程存活期间），且读取 primary clip 前会检查 `ClipDescription.EXTRA_IS_SENSITIVE`（API 33+），命中时既不入历史也不做粘贴建议。

图片/文件只读取首个 `content://` 项：在剪贴板回调的主线程打开流以保留当次 URI 授权窗口，字节复制与缩略图处理交给 `candidateExecutor`。本应用 `${packageName}.fileprovider` 的回写会被吞掉，媒体 URI 不再经 `coerceToText()` 混入文本历史；文本 MIME 的 HTTP/HTTPS 链接仍可进入文本历史，无法解析 MIME（含空 MIME 描述）时忽略该 URI 项。媒体与文本按捕获时间合并，媒体为普通剪贴板行的 2 倍高度（默认 88dp），图片展示捕获时生成的缩略图，视频/普通文件展示占位符；删除按钮的无障碍文案只报项目序号，媒体行本身仍朗读序号和可见名称或尺寸。

媒体元数据和缩略图只留在内存中，不写索引。URI 授权所需字节临时存于 `userRoot/clipboard/`，最多 12 项、单项 8 MiB、合计 48 MiB，按捕获时间保留新项、淘汰旧项并删除文件；在途捕获也计入预算，点击回写不改变历史顺序。图片只在捕获时解码一次，缩略图使用 `RGB_565`、最长边不超过 176px；超过 2000 万像素只显示占位符。`FileProvider` 显式声明 `external-files-path` 的 `keytao/clipboard/`，内部目录回退沿用 `files-path`，并显式依赖 `androidx.core:core-ktx:1.15.0`。

进程创建时清残留、销毁时清媒体；禁用剪贴板权限和用户「清空」也清除媒体文件和缩略图引用。完整清理同时使在途捕获失效并重置媒体去重快照，后台结果不得重新填回已清空的历史；只有用户「清空」会重新记录当前系统媒体快照以抑制重新入列，隐私限制解除后允许重新捕获。`onTrimMemory` / `onLowMemory` 只释放媒体及 view 缓存中的缩略图引用，保留条目和文件，行改用占位符。运行日志 `ui/clipboard_media` 只含项数与字节计数，不记录名称、MIME、尺寸或内容。

**`learning=false` 在 composing 开启时由随包 schema 的 `enable_user_dict:false` 保证不学习**：通用层 `InputContextPolicy.learning` 还用于约束前端自己的历史存储。密码框仍一律 `composing=false, learning=false`，按键完全不进 librime；无痕（`IME_FLAG_NO_PERSONALIZED_LEARNING`）和 `TYPE_TEXT_FLAG_NO_SUGGESTIONS` 则保留组字并关闭学习、剪贴板记忆与建议。第三方 schema 若启用用户词典，librime 没有 per-session no-memorize 开关，仍可能学习。

## Composition 与提交

Android 平台层只负责官方 `InputConnection` adapter，状态来源只能是通用层返回的 `ImeState`。

`applyState(state)` 顺序：

1. `beginBatchEdit()`。
2. 如果 `state.committed` 非空，直接 `commitText(state.committed, 1)`；Android 会用 commit 文本替换当前 composing 文本。
3. 如果 `state.preedit` 非空，调用 `setComposingText(state.preedit, 1)`。
4. 如果 `state.preedit` 为空且当前仍存在 composition，调用 `commitText("", 1)` 清空 composing 文本。
5. `endBatchEdit()`。
6. 清掉 transient commit，刷新键盘 view。

这个顺序和其它平台一致，尤其用于顶功场景：一次按键可能同时返回旧字的 `committed` 和新字的 `preedit`，Android 不能先设置新 preedit 再提交旧文本，也不能在提交候选前 `finishComposingText()`，否则编辑器会先把字母 preedit 当成正文落下，再把候选追加到后面。

`setComposingText(text, 1)` 只能把光标放在 composing 文本末尾（`BaseInputConnection` 的 `newCursorPosition` 语义只能表达「composing 之前」和「composing 之后」），所以 schema 把光标移进 preedit 内部时要另外发 `setSelection()`：

- `composingRegionStart` 记录 composing region 在宿主里的绝对 UTF-16 起点，唯一来源是 `onUpdateSelection()` 的 `candidatesStart`；`applyState()` 自己提交文本时按 `committed.length` 顺延，`composing` 置 false 时（setter 里）立即作废。
- `KeytaoEditorPolicy.resolveComposingCaret()` 判断光标是否真的在 preedit 内部，是才继续；`ImeState.cursor` 是 Unicode 标量偏移，经 `nativeUtf16OffsetFromChars()` 换成 UTF-16 后加上 `composingRegionStart` 发 `setSelection()`。
- 起点未知（编辑器不上报 `candidatesStart`，例如部分 WebView）时直接跳过，退回「光标留在末尾」的旧行为，不会写到错误位置。

`ImeState.selStart` / `selEnd` 已解析进 `KeytaoImeState`，但**不**转成宿主选区：librime 的 sel 区间是「当前未转换段」，普通组字时它覆盖整个 preedit，用 `setSelection()` 表达会让编辑器每敲一键就把整段 preedit 选中并弹出选择手柄。Android 上正确的呈现方式是给 composing 文本挂 span，属于后续视觉工作。

宿主自己移动光标时的失同步由 `onUpdateSelection()` 兜底：新选区落在 `[candidatesStart, candidatesEnd]` 之外（或编辑器上报 `-1` 表示已无 composing region）时，调用 `finishComposingText()` + `clearComposition()` 放弃这次组字并清 UI，避免下一次 `setComposingText()` 改写旧位置的文本。`onStartInput(restarting=true)` 时框架不会走 `doFinishInput()`，所以这里也补一次 `finishComposingText()`。

选区场景下的退格走 `getSelectedText(0)` 判定：有选区时用 `commitText("", 1)` 删除选区（`deleteSurroundingText()` 按官方语义是围绕选区删除，删不掉选中内容），并把选中内容压进退格恢复栈。退格取上下文的长度上限是 `EditorInfo.MEMORY_EFFICIENT_TEXT_LENGTH`（2048），`BreakIterator` 实例复用，避免长按 repeat 每 72ms 发起一次 8192 字符的跨进程调用。

所有由输入法注入的 `KeyEvent`（Enter 兜底、复制/剪切/全选、左右扩选、行首行尾）统一走 `sendKeyStroke()`，带 `uptimeMillis` 时间戳、`KeyCharacterMap.VIRTUAL_KEYBOARD` 和 `FLAG_SOFT_KEYBOARD or FLAG_KEEP_TOUCH_MODE`。缺 `FLAG_KEEP_TOUCH_MODE` 时 `ViewRootImpl.checkForLeavingTouchModeAndConsume()` 会吞掉第一个导航键或 Enter，表现为按键无反应。

有 composition 时的 Enter 只有一条实现：`nativeProcessEnter()`，即通用层 `ImeRuntimeSession::process_enter()`（先把 `XK_Return` 交给 Rime，Rime 不接受再 `commit_raw_input()`）。Android 不再自己合成 `XK_Return` 或提交 preedit 字面量。

## 候选栏和主题

Android 自绘候选栏当前落成四层：

1. `keytao-theme` 解析用户目录下的 `theme.yaml`，合并默认主题并校验范围；Kotlin 侧 `KeytaoThemeResolver` 按 `(文件长度, mtime, 系统深浅色)` 缓存 resolved 结果，弹一次键盘不会重复解析 YAML。
2. JNI `nativeResolveThemeJson()` 返回 resolved theme JSON，`KeytaoTheme.kt` 映射到 Android 颜色、字号、padding、圆角。
3. JNI state JSON 附带 `CandidatePanelModel`、`ModeHintModel`、`schemaName` 和 `pageSize`。其中候选 label、选中态、翻页能力和中英文案来自通用 `keytao-theme`；普通按键热路径不携带完整候选列表。
4. 完整候选只在用户点击展开键时通过后台线程调用 `nativeAllCandidates()` 拉取，Rust 侧走 librime candidate iterator，避免每次输入都扫描全量候选，也避免点击展开阻塞 UI。
5. `KeytaoKeyboardView` 只用 Android `Canvas` 绘制背景、候选、键帽、hint 和模式提示。

候选栏顺序参考 macOS 候选窗：只要 Rime 返回候选，就从左侧直接显示候选项，不在前面放模式按钮或当前 preedit 字母；无候选时恢复完整功能工具栏。选中候选使用主题色做 label、左侧强调条和选中边框点缀，避免整块面板只是一种浅色。

候选栏不是横向滚动条，而是“左侧最大可见候选 + 右侧固定展开键”。普通候选栏只消费 Rime 当前页候选，即最多是 schema/menu 配置里的 page size；`KeytaoKeyboardView` 按当前屏幕宽度测量候选 chip，能放下几个就显示几个，超出的候选不挤压右侧展开键。点击展开键后，输入法总高度不变：顶部候选栏保持，下面的键盘区域收起并替换为可上下滑动的候选网格。网格会先用当前页里首行放不下的剩余候选立即渲染，再异步补入完整候选；用户正在滚动时不重置滚动位置。

键盘内容层切换，包括字母/数字/符号切换和候选展开/收起，统一走 140ms 淡入 + 轻微下移动画。动画只在切换期间使用 `saveLayerAlpha()`，平时直接绘制，避免给按键热路径增加额外合成成本。

展开区点击候选走 `selectCandidateGlobal()`，直接调用 librime `select_candidate` 的全局候选 index；默认候选栏点击仍走当前页本地选择键语义。Rime 方案和开关不再借用候选菜单，而是通过独立 session API 读取和修改。

空格键默认显示当前真实方案名。Rime 菜单打开时 status 可能临时报出 `.default` 这类内部 schema，Android engine 会保留最近一次非内部 schema 名作为显示名，避免空格键在菜单态闪成内部配置名。

没有候选时，候选栏变成功能工具栏：左侧可滚动区提供结构化 `Rime` 页、中英切换、输入法地球键、`选择`、`剪贴板`、`Emoji`，主工具栏不放设置入口。地球键点击切换到下一个输入法，长按打开系统输入法列表；`选择` 直接打开均匀 5×5 editor 键盘层；`Rime` 页按“输入方案”和“选项”分组，选项从当前 schema 的 `switches` 动态读取并使用 schema 自带状态文案，无 switches 时显示空态。Rime 选项页顶栏右侧依次为「编辑」图标和打开 App 的「设置」图标；「编辑」进入键盘内设置面板。布尔项读取实际 option，单选组点击后循环切换，`ascii_mode` 仍通过 `setAsciiMode()` 更新。`剪贴板` 子页仍显示 Android 公开接口可读取的当前系统剪贴板和输入法会话内复制/剪切历史。符号页仍通过数字页 `#+=` 进入，符号页顶部工具栏显示 `中文` / `英文` tab，点击后通过 `setAsciiMode()` 同步 Rime 状态。

可主题化范围：

- 面板背景、边框、gap、圆角。
- 候选背景、选中背景、前景、选中前景、label/comment 颜色。
- 选中 label/comment 颜色、候选边框、选中边框、border width、inline gap。
- 字号、preedit 字号、label/comment 字号。
- 候选 padding。
- 模式提示文案。

Android 目前不复用 Linux/Windows 的 BGRA renderer，因为 Android 输入法窗口本身就是 View 层级，直接映射到 Canvas 更符合平台。但它必须复用通用主题语义和 UI model，不能在 Kotlin 中重新定义候选 label 或分页含义。

## Reload 与部署

主 App 部署或安装方案后，在用户目录下写 `keytao-ime.reload`。路径与签名格式都由通用层拥有：Kotlin 通过 `nativeReloadStampPath(userDir)` 取路径，通过 `nativeReloadStampSignature(userDir)` 取签名（`<len>:<mtime_nanos>:<fnv1a64 hex>`），不再自己拼 `length:lastModified`——那正是 App 与 IME 曾经对「是否发生过部署」判断不一致的原因。

Android 只在部署全部成功后写入该文件。安装解压阶段只更新 source/config，不提前通知 IME，避免输入法读到新 source 与旧 build 混合的中间状态。

Flutter platform channel 调用 `KeytaoAndroidChannel.deployImeData()`，实际部署过程如下：

1. App 主进程立即返回 UI 控制权并显示部署状态，不在 UI 线程运行 librime。
2. `KeytaoRimeDeployClient` 启动 `:rime_deploy_coordinator` 进程中的 `KeytaoRimeDeployService`；它合并排队的请求，每批只启动一次 `KeytaoRimeDeployWorkerService`。
3. worker 在 `:rime_deployer` 进程中调用一次 `nativeDeployPackages()`，按 App 写好的计划文件部署全部方案包；两个服务都立刻 `startForeground(dataSync)` 并显示「正在编译词库」通知，避免用户切走后被系统回收成一次假超时。结果通过 `ResultReceiver` 回到 App，worker 进程随后退出。

   **偏离项**：编译结束后服务先 `stopForeground(STOP_FOREGROUND_REMOVE)` + `stopSelfResult()`，再 `Process.killProcess(myPid())`。原因是 librime 的词典编译器分配器在 `RimeFinalize()` 之后仍持有大块 native heap，主动结束这个专用进程是唯一能可靠归还内存的方式。影响范围仅限 `:rime_deployer` 进程，不影响 `:ime` 与 App 主进程；`KeytaoRimeDeployClient` 已经为进程退出留了 350ms 宽限。
4. 星猫键道与天行键共用的 `liangfen` 只用于拆字反查。部署时临时关闭它无效的 essay preset，编译完成后恢复上游源文件，避免低内存设备为反查表加载整套短语语料。
5. 当前方案包部署成功后才写 `keytao-ime.reload`；返回给前端的只有成败、stamp 路径和错误信息，不含方案名。

IME 侧在 `onStartInputView()` 调用 `engine.reloadIfNeeded()`：

1. 在后台线程读取 `nativeReloadStampSignature(userDir)`。
2. 签名变化时先销毁当前 session，再调用无部署的 `nativeReinitialize()`；该入口现在优先走 `ImeRuntime::reload_without_deploy()`（带读写屏障、丢弃全部存活 session 的 Engine），拿不到匹配 runtime 时才退回 finalize + 重建。
3. Rust 侧执行 `RimeFinalize()` 后按现有 build 重新初始化 librime/librime-lua；这会清除跨方案残留的 Lua module cache，但不会在 IME 热路径重新编译词库。
4. Android 创建新 session、读取 state，并 post 回主线程刷新键盘 view、主题和键盘配置；用户正在组字时不打断当前 composition。

`KeytaoInputMethodService` 运行在独立 `:ime` 进程，和 Flutter App 进程、短命部署进程彼此隔离。输入按键路径只加载已经生成的 build 产物。

当前 reload 检测只在 input view 启动时进行；如果输入法已经打开且 App 同时部署，用户可能需要切换输入焦点或重新拉起键盘才会触发刷新。后续可在软键动作或定时轻量检查中补一次，但不能在 draw/touch 热路径里执行 deploy。

## 方案安装合并

`KeytaoAndroidChannel.smartExtractZipToPrivate()` 保留兼容命令名，只检查 `/sdcard/keytao` 可写并返回 `coreInstall`、`packageZipPath` 和 `packageRoot`。
解压、生成文件和失败回滚由 Rust 核心作为一个事务完成；reload stamp 由后续成功部署写入。

导入本地方案时使用 `safePrivateFile(root, relativePath)` 防止 zip slip。这里仍是 Android 文件安装 adapter；Rime 部署和 session 刷新仍由通用 runtime 完成。

### Easy English 附加方案体积

14,566,541 B 的原始词典 gzip 后为 4,153,342 B；当前 debug APK 中六个 add-on asset 的 deflate 体积合计 4,694,956 B，即 APK 增量约 4.7 MB。安装源码与 28,216,820 B 编译产物合计约占 43 MB。

## App 对接点

Flutter 主 App 相关命令：

- `smartExtractZipToPrivate`：检查唯一根目录 `/sdcard/keytao` 可写并返回安装参数，由 Rust 核心安装方案。
- `deployImeData`：在短命部署进程中按 dependency graph 编译方案，全部成功后写 reload stamp，让 IME 下次激活时无部署重载。
- `openPage` 软键动作：启动 `MainActivity`，通过 `keytao_page` extra 指定页面，例如 `settings` 或 `theme`。

正式 Android UI 不应该把系统输入法热路径搬进 Flutter 页面。Flutter 可以做方案管理、主题编辑、键盘配置编辑、诊断和引导用户打开系统输入法设置。

## 与其它平台的关键差异

| 维度 | Android IME | Linux daemon | macOS IMK | Windows TSF |
| --- | --- | --- | --- | --- |
| 系统形态 | APK 内 `InputMethodService` | 独立 daemon + 多协议后端 | `/Library/Input Methods/KeyTao.app` | TSF TIP DLL |
| 输入上下文 | 当前 service 持有一个 session | 后端/上下文独立 session | 每个 `IMKInputController` 一个 session | TSF context/service state 持有 session |
| 提交接口 | `InputConnection` | Wayland/IBus/XIM 原生协议 | `IMKTextInput` | TSF edit session |
| UI | Android 自绘 `View`，键盘和候选同屏 | SHM/X11 overlay 或系统 lookup table | AppKit `NSPanel` | Win32 layered window |
| 主题 | JNI resolved theme + common UI model + Canvas | common UI model + BGRA renderer | resolved theme JSON + AppKit DTO | common UI model + BGRA renderer |
| reload | input view 启动时比较 stamp，finalize 后无部署重载 | daemon watcher | 激活/按键前比较 stamp | focus/key event 前比较 stamp |
| 安装 | APK + 用户启用输入法；申请文件访问权限，方案写 /sdcard/keytao | deb/rpm 安装 daemon/runtime | pkg 安装 App + IME bundle | installer 注册 TSF DLL |

Android 特有部分是软键盘布局、hint、上下滑手势和打开 App 页面动作。这些属于移动端 adapter 能力，不应塞进 `ImeState` 或通用 `theme.yaml`。

## 当前已接入能力

- Android `InputMethodService` 注册和 `zh_CN` subtype metadata。
- 自绘软键盘、候选栏、键位 hint、上下滑动作和键帽 `style` 样式类。
- 键帽轻阴影、按压下沉和顶部高光，保持 48dp 级触控目标的同时增强可点击层次。
- 硬键和软键统一转为 X11 keysym + Rime modifier mask。
- JNI 直连 `keytao-core::ImeRuntime` / `ImeRuntimeSession`。
- commit + new preedit 的固定 `InputConnection` 应用顺序。
- 候选点击选择、候选翻页 action、reset、ascii mode 切换。
- 硬键 bypass 判定统一走通用层 `key_policy`（`nativeShouldBypassKey`），`ascii_mode` 不再整段绕过 core。
- `EditorInfo` 契约：密码/无痕/免建议一律 `composing=false` 直通、数字类编辑器直通与数字层、Enter 键帽按 `IME_ACTION_*`/`actionLabel` 显示。
- 被拒按键先应用 `committed` 再 fallback；多字符 `rimeInput` 逐次按序应用结果，不丢中间 commit。
- preedit 内部光标经 `composingRegionStart` + `nativeUtf16OffsetFromChars()` + `setSelection()` 落点。
- `onUpdateSelection()` 外部光标移动后放弃 composition；`onStartInput(restarting)` 先 `finishComposingText()`。
- 选区退格用 `commitText("", 1)`，周边文本请求限制在 2048 字符并复用 `BreakIterator`。
- 注入按键统一带 `FLAG_SOFT_KEYBOARD or FLAG_KEEP_TOUCH_MODE` 与 `uptimeMillis` 时间戳。
- 键盘底部避让默认读 `WindowInsets`（`navigationBars` + `systemGestures`，无上报时按 `navigationBars` → `48dp` 兜底），配置里的 `keyboardBottomInsetDp` 作为下限偏移量；用户显式开启「键盘贴底显示」时无条件归零，避免部分 ROM 上报非零导航栏 inset 导致开关失效。
- 按键反馈联动系统开关：`Settings.System.HAPTIC_FEEDBACK_ENABLED` / `SOUND_EFFECTS_ENABLED`，振动带 `VibrationAttributes.USAGE_TOUCH`，并按键型播放 `FX_KEYPRESS_STANDARD/SPACEBAR/DELETE/RETURN`。
- 自绘键盘的无障碍虚拟节点（`ExploreByTouchHelper`）：键帽、候选、展开候选、工具栏都可被 TalkBack 触摸探索并双击激活。
- 输入法切换出口：功能面板「切换输入法」/「输入法列表」，字母层 `123` 键长按切下一个输入法。
- 剪贴板监听只在输入会话期间注册，并尊重 `ClipDescription.EXTRA_IS_SENSITIVE`。
- 唯一共享数据目录 `/sdcard/keytao`，不迁移旧应用目录，Manifest 声明所需文件访问权限。
- 部署服务以 `dataSync` 前台服务承载长耗时词库编译。
- 生命周期回调不做 librime 初始化：目录探测、`nativeInit`、reload 检测在后台线程，配置与主题按签名缓存；剪贴板媒体的有界目录清理是隐私擦除所需的同步磁盘操作，媒体复制与解码仍在后台。
- 硬键 solo Shift release 中英切换和 fallback。
- `keytao-theme` resolved theme 接入。
- `CandidatePanelModel` / `ModeHintModel` 接入。
- 候选栏默认按屏幕宽度裁剪、右侧固定展开键、展开网格替换键盘区、排除首行候选、上下滑动和全局候选点击命中。
- 完整候选非阻塞按需加载：普通 `ImeState` 不再携带全量候选，展开时先显示当前页剩余候选，再后台调用 `nativeAllCandidates()`。
- 键盘层和展开层切换动画。
- 空闲候选栏工具栏、KeyTao logo、输入法地球键、常驻 editor/剪贴板/Emoji 入口和结构化 Rime 选项页。
- 均匀 5×5 editor 键盘层：选择、方向、全选、复制、剪切、粘贴、行首、行尾、Tab 等编辑动作沿用原有门控和派发路径。
- 功能面板 `剪贴板` 子页：显示当前文本与会话内文本/图片/文件历史，支持删除单项、清空、图片缩略图、宿主媒体插入及剪贴板回写降级。
- 功能面板 `Emoji` 子页：常用 emoji 直接上屏。
- 数字页和符号页分离，符号键支持中英状态覆盖。
- 回退键长按 repeat：按住后连续派发 `backspace`，松手或移出按键停止；没有 composition 时直接删除宿主输入框正文，不再同步进入 Rime。
- 用户目录下的 `keytao-ime.reload` reload stamp，路径与签名统一由通用层 `ReloadStamp` 提供。
- 方案 zip 写入 Android 用户目录并兼容外部 SAF 目录。
- Android ABI runtime 源码构建及导入/校验/同步脚本。
- APK assets 内置 `keytao-rime-data` 到用户目录的解包路径。
- Flutter platform channel 查询 Android 输入法启用/当前选中状态，打开系统输入法设置，并弹出系统输入法选择器。
- Flutter Android 首启引导：未启用或未选中 KeyTao 时停在配置页，返回 App 后自动重新检测，满足条件后进入主界面。
- Release CI Android job：安装 NDK 和 CMake，从源码构建或缓存恢复三个发布 ABI 的 runtime，每次发布刷新 OpenCC 和基础 `rime-data`，构建 split APK，并上传到 GitHub Release。

## 未实现或待补齐

1. Android NDK 未安装时不能完成 Rust target 检查
   `cargo check -p keytao-core --target aarch64-linux-android` 需要 NDK sysroot，并会明确提示设置 `ANDROID_NDK_HOME`、`ANDROID_NDK_ROOT` 或 `NDK_HOME`。Release CI 已安装 `ndk;27.0.12077973`；本地仍需自行安装并导出环境变量。

2. Gradle 测试需要完整的 Flutter/Android 构建环境
   入口为 `flutter_app/android/gradlew`；先在 `flutter_app` 准备依赖和本地 SDK 配置。JNI 仪器化测试还需要设备或模拟器、对应 ABI 的 runtime 和真实方案 fixture。

3. preedit 内部选区还没有视觉呈现
   `ImeState.cursor` 已经通过 `composingRegionStart` + `nativeUtf16OffsetFromChars()` + `setSelection()` 精确落点（见「Composition 与提交」），但编辑器不上报 `candidatesStart` 时仍退回末尾光标，需要逐个宿主实测。`sel_start` / `sel_end`（librime 的当前未转换段）只解析进 `KeytaoImeState`，还没有做成 composing 文本上的 span。

4. reload 触发时机仍偏保守
   现在只在 `onStartInputView()` 触发一次后台 stamp 检查。输入法已经打开时，App 部署后的刷新可能要等下一次启动 input view。

5. 诊断入口不足
   目前没有 Android 专用 `ime_status` 命令展示 native library loaded、engine init error、user/shared dir、reload signature、schema 是否存在、最近 JNI 错误等。

6. 移动端键盘配置没有 UI 编辑器
   `android_ime.json` 已支持声明式 `rows` / `numberRows` / `symbolRows`、自定义键位、`weight` 宽度、`style` 样式类、hint、上下滑动作、数字/符号页和中英符号覆盖，但主 App 还没有专门的可视化编辑/校验界面。

7. 手势能力仍很基础
   当前支持上滑复用 hint/长按符号数字、下滑动作、展开候选区上下滚动和回退键长按 repeat。还没有长按弹出、左右滑移动光标、候选翻页手势、键盘高度拖拽等移动端常见能力。

8. `EditorInfo` 深度适配只做了一半
   已按 `inputType` 处理密码、数字/电话/日期和多行，按 `imeOptions` 处理 Enter 动作与键帽。仍未按 `TYPE_TEXT_VARIATION_EMAIL_ADDRESS` / `URI` 提供 `@`、`.`、`.com` 之类的专用键位，也没有读取 surrounding text 做上下文预测。

9. 系统级剪贴板历史不可完整枚举
    Android 公开 `ClipboardManager` 只能可靠读取当前 primary clip；当前剪贴板页显示当前系统剪贴板和 KeyTao IME 会话内文本/图片/文件历史。历史不持久化，也没有 `index.json`；媒体临时文件只用于 URI 授权，进程下次创建时会清除强停遗留文件，不能枚举系统键盘的完整历史。强停不会保证执行 `onDestroy`，不承诺强停瞬间目录已经为空。

10. 多 session / 多 display 并发未细化
    当前 service 级一个 session 对普通手机输入足够，但多窗口、多 display、外接硬键盘复杂场景可能需要按 input context 管理 session。

11. 禁用 fullscreen extract 模式（偏离项）
    `onEvaluateFullscreenMode()` 无条件返回 `false`。偏离原因：现代第三方输入法普遍不使用 extract 视图，启用后需要额外维护 `onCreateExtractTextView()` 的视觉一致性，且与悬浮/单手布局冲突。影响范围：横屏矮屏设备上，键盘（默认 246dp 键盘 + 52dp 候选栏 + 系统底部避让）可能遮挡大部分编辑区，而没有 extract 视图兜底。后续收敛方式：按 `orientation` 下调横屏键盘高度，或引导用户使用悬浮键盘模式，而不是恢复 extract 模式。

12. Direct Boot 未支持（暂缓）
    IME service 没有声明 `android:directBootAware="true"`，首次解锁前系统会回退到自带输入法。要真正落地必须同时把启动必需数据搬到 `createDeviceProtectedStorageContext()` 的目录，并让 engine 在 `UserManager.isUserUnlocked()==false` 时降级为纯 ASCII 直通——否则只会得到一个不可用的锁屏键盘。当前共享用户目录在首次解锁前不可用，改造范围涉及部署、迁移与 shared data 查找，收益（仅锁屏输密码场景）小于风险，暂缓。

## 仪器化测试

`src/androidTest` 下包含 `KeytaoImeEngineInstrumentedTest` 与 `KeytaoSenseVoiceInstrumentedTest`（需真机或模拟器），Rime 跑法：

```bash
cd flutter_app/android
./gradlew :app:connectedDebugAndroidTest \
  "-Pandroid.testInstrumentationRunnerArguments.expectedSchemaName=键道6" \
  "-Pandroid.testInstrumentationRunnerArguments.input=ba" \
  "-Pandroid.testInstrumentationRunnerArguments.expectedCandidate=不能" \
  "-Pandroid.testInstrumentationRunnerArguments.deployBeforeTest=true" \
  "-Pandroid.testInstrumentationRunnerArguments.expectedDeployedSchemas=keytao,keytao-dz,keytao-bj,keytao-cx"
```

- 测试 APK 通过 Flutter native-assets hook 打包 `libkeytao_app_bridge.so` 和设备 ABI 对应的 librime 闭包；先准备 `vendor/librime/android/<abi>`，不需要额外的 Rust Gradle 任务排除参数。
- 方法执行顺序由 `@FixMethodOrder(NAME_ASCENDING)` 固定：三个用例共用同一个用户目录，先跑安装+部署的 `selectedSchemeComposesCandidates`，再跑把 build 产物删掉的 `sourceOnlyInstallDoesNotDeployOnEnsureReady`。
- `switchingInstalledSchemesReloadsInOneProcess` 仍然需要 `-Pandroid.testInstrumentationRunnerArguments.fixtureRoot=<设备上放着 keytao/xmjd/txjx/keydo 四份方案的目录>`，不传就 `assumeTrue` 跳过。
- 仪器化测试显式覆盖根目录为 App cache 下的 `keytao-storage-tests`，仅 debuggable 构建接受此固定位置；测试 deploy client 通过 Intent 将覆盖传给部署子进程，子进程再次校验。清空/部署 fixture 不触及用户真实 `/sdcard/keytao`，测试卸载也不依赖删除共享用户数据。

### 方案源从哪来（种子化）

生产代码在全新安装时**不会**种子化方案源，这是设计而不是 bug：Android 上方案由用户在 App 里安装（下载 release zip → `KeytaoAndroidChannel.smartExtractZipToPrivate()` 返回安装参数 → Rust 核心装入用户目录）。APK 里的 `assets/keytao-rime-data` 只是 librime 的 **shared data**（`default.yaml`、`essay.txt`、`opencc/`、luna_pinyin 等），`KeytaoImeEngine.ensureBundledSharedData()` 把它复制到 `<userRoot>/rime-data` 当 shared data 用，它不含 `default.custom.yaml` 和 `keytao*.schema.yaml`，因此 `KeytaoAndroidPaths.hasInstalledSchema()` 依然是 false。

所以仪器化测试必须自己重建「装完方案」的状态，这件事收在 `androidTest/java/.../KeytaoSchemaFixture.kt`，按下面顺序取源：

1. 隔离测试目录里已经装好的方案（同一轮里前一个用例装的）。
2. `-Pandroid.testInstrumentationRunnerArguments.schemaFixture=<设备目录>`：想用更新的方案包又不想重新打测试 APK 时用。该目录必须是测试 App UID 能读的位置；fixture 只复制到隔离测试目录。
3. test APK 资源 `src/androidTest/assets/keytao-schema-fixture.zip`：一份钉住版本的键道方案包（`default.custom.yaml`、`keytao*.schema.yaml`、`keytao*.dict.yaml`、`rime.lua`、`lua/`、`symbols.yaml`，约 1.1 MB），钉住版本才能让候选断言（`ba` → `不能`）稳定。它只在测试 APK 里，不进产物 APK。
   刷新方式（例如换新版键道）：把一份 release 安装后的目录打包覆盖过去即可，
   `cd <方案目录> && zip -qrX <repo>/flutter_app/android/app/src/androidTest/assets/keytao-schema-fixture.zip default.custom.yaml keytao*.yaml rime.lua symbols.yaml lua`。
   当前这份取自 `vendor/librime/ios/iphoneos-arm64/rime-data`（iOS 端打进 App bundle 的同一套键道 6 包，schema version 2.2）。
4. 合成的最小方案（`keytao_fixture`）：只有 `sourceOnlyInstallDoesNotDeployOnEnsureReady` 允许退到这一步——它只验证「装了方案但没部署时 `ensureReady()` 不许部署」这条门禁，不需要真实词库；思路和 `crates/keytao-core/tests/support/smoke_fixture.rs` 一致。

`selectedSchemeComposesCandidates` 不接受合成方案：没有第 2/3 步的真实方案包时它 `assumeTrue` 跳过，并在消息里给出补方案包的办法。

如果不想把 1.1 MB 的方案包收进版本库，把 `/src/androidTest/assets/` 加进 `flutter_app/android/app/.gitignore`（和 `jniLibs/**/*.so`、`assets/keytao-rime-data/` 同类），本地按上面的 zip 命令生成即可；文件不在时测试会跳过而不是误报通过。

## 复用审计

已经复用通用层：

- librime 初始化、逐 schema 部署、session 与 Android 无部署重初始化：`keytao-core::ImeRuntime` / Android deploy-step API。
- 按键处理、candidate、page、reset、ascii mode：`ImeRuntimeSession`。
- `ImeState` 抽取：Rust 通用层。
- modifier mask 过滤：`ImeRuntimeSession::process_key_result()` 内部通用逻辑。
- 主题解析、默认值和范围校验：`keytao-theme`。
- 候选 label、highlight、page navigation、mode hint 文案：`CandidatePanelModel` / `ModeHintModel`。
- App 部署后的 reload stamp 名称和语义：`keytao-ime.reload`。

仍保留在 Android 平台层是合理的：

- `InputMethodService` 生命周期和 `InputConnection` 调用顺序。
- Android `KeyEvent` 到 X11 keysym 的转换。
- 软键盘布局、键帽、hint、上下滑动作、打开 App 页面。
- Android Canvas 绘制和触摸命中。
- Android 用户目录和 SAF 外部目录写入。

还可以继续收敛的部分：

- solo Shift 规则（`pendingModifierTap`）目前在 Kotlin 中按通用规范实现；bypass 表已经由 `nativeShouldBypassKey()` 统一提供。
- reload stamp 的路径与签名已经收敛到通用层（`nativeReloadStampPath` / `nativeReloadStampSignature`）；Kotlin 只负责在何时去问。
- shared data/runtime 查找可以随 Android 发行闭包落成后收敛到 `keytao-core::default_shared_data_dir()` 或一个 Android 专用 Rust helper，减少 Kotlin 目录猜测。
- Android 诊断 JSON 应尽量由 Rust 返回 core/runtime 状态，Kotlin 只补 Android framework 状态。

## 运行日志挂点

- Android 分享将 `keytao-runtime-log-<yyyyMMdd-HHmm>.zip` 保存到公共 `Download/KeyTao`：API 29+ 使用 MediaStore Downloads 的 pending 握手，API 24–28 在用户授予旧版存储权限后写入并扫描；仅 MediaStore 插入失败时回退 FileProvider，每次分享清理本应用超过 7 天的导出，App 显示实际保存路径供手动附加。
- 日志页已移除“复制最近 200 行”及大文本复制调用；保留分享、清空、刷新、开关与级别，桌面保留打开目录/复制路径，iOS 保留系统分享面板。

Android 粗粒度事件经 `KeytaoRuntimeLog` → `KeytaoNativeBridge.rtLog` → `nativeLogEnabled` / `nativeLogEvent` 写入公共 NDJSON 日志。已有 `nativeInit` / `nativeReinitialize` 通过 core 的 `init_for_engine()` 初始化日志，进程命令行中的 `:ime` 映射为 `android-ime`，`:rime_deployer` 映射为 `android-deploy`。Flutter 初始化 Rust bridge 后通过 `adoptAppLogger` 让 Kotlin 使用现成日志实例，不为写日志额外初始化或部署 Rime。

| 挂点 | 事件与数据 |
| --- | --- |
| `onCreate` / `onCreateInputView` | `ime_create`、`ime_create_input_view`；`onCreate` 记录单调时钟 T0，首次 `onStartInputView` 结束记录一次 `startup_latency` |
| `onStartInput` / `onStartInputView` / `onFinishInputView` / `onFinishInput` | `ime_start_input` / `ime_finish_input`，含 phase、耗时、restarting、secure；仅启动事件允许宿主 packageName |
| `onWindowShown` / `onWindowHidden` | `window_shown` / `window_hidden` 耗时；shown 附带 mode、host_h、child_h、view_w、view_h、key_rects、toolbar_rects、layer、schema_ready、panel_expanded 的主线程内存快照 |
| `onTrimMemory` / `onLowMemory` | `mem_trim` 含系统 level；`mem_low` 只记录回调。内存快照只在 `onStartInputView`、`onFinishInputView`、`onTrimMemory` 采集 native heap、Java 已用 heap、`ActivityManager.MemoryInfo`；没有内存定时器 |
| 输入与宿主 IPC | 硬键 down/up、软键 command.type、退格手势、direct commit、剪贴板读取/写入仅累计次数；`applyState` 仅记录本地耗时直方图 |
| engine | `engine_warmup` 总耗时及 bundled data/defaults/config/theme 四个 `runCatching` 是否抛错；`engine_init` 含 deploy/reinitialize/success；`create_session`、`schema_switch` 耗时及成功标志；`stableSchemaState` 按 schema ID 缓存显示名，deploy/reload/select_schema 失效，`schema_name_resolve` 仅在实际解析时进入本地直方图 |
| 部署 | `KeytaoRimeDeployClient.runDeployment` 的 `deploy` 总耗时（含失败/超时收尾）和 success，不记录方案名或错误对象 |
| 绘制与触摸 | `onDraw` 的 11 桶本地直方图；`ACTION_DOWN` 的 `rebuildInteractiveRects` 记录为本地 `touch_down_rebuild` 直方图；不增加 Choreographer |
| 界面 | 面板打开/关闭、键盘层切换、完成的内容过渡分别记录 `panel_open` / `panel_close` / `layer_switch` / `content_transition` 耗时 |
| 主题回退 | 空或无法解析的 resolved JSON 记录 `error/theme_resolve_failed` 后使用默认主题，不携带异常内容或路径 |
| 原生库与 App | 加载库失败以固定 Logcat JSON 记录 `error/native_lib_missing`，不携带异常消息或路径；`MainActivity` 在 `super.onCreate` 之后及 `onResume` 检查现成原生日志是否已启用，满足时重放待发送事件，并保留固定 Logcat 回退 |

`onFinishInputView` 汇总并清空输入计数、`apply_state`、`draw`、`touch_down_rebuild` 和 engine 的 `schema_name_resolve`；`onFinishInput` 补充收尾但不会重复已清空的汇总。engine 直方图使用自己的短锁，在会话结束当下截取并清零，随后在锁外发送汇总，不等待后台 reload 持有的 engine 锁，也不延迟到下一会话。汇总含 n/p50_ms/p95_ms/max_ms，draw 另含 frames/jank_gt_16ms；百分位是 11 桶估算值，max 为实际最大值。逐键、逐帧、逐触摸不跨 JNI，不输出逐键明细；command.type 采用固定白名单，未知类型只计入 other。

首次 native init 前只保留最多 32 条粗粒度事件的标量元数据，内存数值在指定回调当时采样，重放时不重新读取系统。每条事件的 uptime_ms 保留原始时刻；已有 init/deploy 返回后重放，native 为 Off 或不可用则清掉待发送事件。首次 init 前本地统计遵循默认开启，之后在粗粒度边界刷新 enabled 快照；热路径只读本地开关，日志最终写入仍由 native 开关门控。任何级别都不记录输入文本、preedit、候选、commit、剪贴板内容、key value/keysym、EditorInfo 文本或任意配置字符串；只记录长度/次数/布尔值/耗时及允许的包名。

`KeytaoRuntimeLog.flush(200)` 通过 `nativeLogFlush` 调用 `runtime_log::flush_blocking`，在部署步骤最后事件之后、`Process.killProcess` 紧前及 IME `onDestroy` 收尾时最多等待 200 ms；helper 不抛异常、不为 flush 加载原生库，不执行 fsync，超时仍可能丢失尾部日志。

App 的异步 setup 若晚于 `onCreate` / `onResume`，或日志当时为 Off，单一 `nativeLogEnabled` 不能区分“尚未初始化”和“已关闭”；Kotlin 会继续保留最多 32 条待发送事件，等下一个 App 粗粒度生命周期检查成功再重放，不加计时器、不触发 Rime 初始化、也不在 IME 初次 `onCreate` 提前加载原生库。因此早期 App 事件的写入仍受 setup 与生命周期时序影响；三进程日志文件及实际落盘需要设备验证，不能从 Kotlin 构建通过推断。

## 排查入口

### Flutter 桥接与迁移经验

- FRB native-assets hook 会清理环境；`flutter_app/hook/build.dart` 通过 `extraCargoEnvironmentVariables` 显式传入 vendored Rime SDK 和从 C 编译器路径推导的 Android NDK 根目录。
- librime 必须注册为代码资源：macOS 按架构 `lipo -thin`，Android 源码构建只打包 `librime.so` 和 `libc++_shared.so`。始终把私有副本交给 Flutter，直接传 vendor 文件曾导致资源安装步骤删除原始 dylib。
- Flutter 在 macOS 将代码资源包装为 framework 并改写依赖路径；`flutter test` 使用 `ExternalLibrary.open(build/native_assets/<os>/…)` 加载测试库。
- 迁移时 NDK 固定为已安装的 `27.0.12077973`；升级需同时验证 hook、JNI 导出和 APK 闭包。首次 release/LTO 构建后应核对 bridge 的 `Java_*` 导出。
- Windows 的 data/cache 根目录可能重合并包含凭据；清缓存不能删除整个应用数据目录。凭据迁到独立子目录仍需单独处理。
- 账号会话由核心持有，界面启动不能清除认证；引导不能仅凭方案已安装就判为完成。
- 历史构建经验：Xcode 27 曾使 macOS debug 构建报 conflicting deployment targets，而 release 可用；iOS 构建需完成 Xcode 首次初始化并配置签名。这些属于环境排查线索，需按当前 SDK 复核。
- 遗留优化项需另行核对：移动端部署包装中的 Windows 参数、`time` 的 `parsing` feature，以及 JNI 内重复的逐项 cfg。

当前可查：

- 用户目录：`adb shell ls -la /sdcard/keytao`
- reload stamp：用户目录下的 `keytao-ime.reload`
- 主题文件：用户目录下的 `theme.yaml`
- 移动端键盘配置：用户目录下的 `keyboard.yaml` / `android_ime.json`
- Android logcat：过滤 `Keytao`、`InputMethodService`、`librime`、`Rime`
- 系统输入法设置：确认 KeyTao 已启用并被选中

后续应增加 App 内诊断命令，至少返回：

- native library 是否加载成功。
- `nativeInit()` 失败原因。
- user/shared data dir 和 `default.yaml` 是否存在。
- Android ABI `librime` / OpenCC / plugin 是否可加载。
- 当前 reload stamp 签名。
- 当前 schema、ascii mode、候选数量和最近一次 process key 结果。

## 键盘内设置面板

Rime 选项页顶栏的「编辑」图标会打开键盘内设置面板；设置面板的「返回」回到 Rime 选项页，右侧「设置」仍打开 App。可定制主工具栏默认置顶数为 5；读取或保存旧 `toolbarActionOrder` 时会剔除 `settings`。布局、候选字号、键角提示和反馈选项仍写入 `android_ime.json`，配色与主题色仍写入 `theme.yaml`；没有新增配置存储。滑杆和色板在手势移动时只更新内存中的键盘配置、尺寸或主题预览，抬手时才通过 `persistSettings` 或主题写入器持久化一次。主题色色板末位是「自定义」色点（当前主题色非预设时显示该色并带选中环，否则显示彩虹环），点按进入面板内的自定义颜色子页：顶栏标题变为「自定义颜色」，「返回」等同「取消」。拖动色相条或明度饱和度方块时手势被独占，面板不滚动；预览行钉在面板底部，明度饱和度方块按面板高度收缩，「取消」「确定」不会被滚出可视区；抬手或手势被系统打断都保留拖到的颜色，只有「取消」「返回」才回滚；颜色实时预览按 `KeytaoImeInteractionTuning.COLOR_PREVIEW_THROTTLE_MS`（50 ms）节流（首次立即生效，窗口结束与抬手时补最后一次），拖动过程中不写文件。「确定」通过主题写入器持久化一次 `ui.accentColor` 并回到设置列表；「取消」把打开子页时的主题色恢复到内存中。颜色换算集中在 `KeytaoColorMath`（HSV ⇄ sRGB 与 `#RRGGBB`），由 `KeytaoColorMathTest` 覆盖往返、色相回绕与 s=0 / v=0 边界。

### 设置面板布局规格

| 元素 | Android 尺寸（dp；文字为固定 sp） |
| --- | --- |
| 内容 | 单列，左右边距各 16 |
| 分组标题 | 高 28，字 12；除首组外组前留白 8 |
| 开关行 | 高 44，标签 14 且最多占行宽 60%；控件 52×28，状态字 12 |
| 三段配色 | 高 44；每段 56×28，字 12 |
| 滑杆行 | 高 56；文字基线 y=20，轨道中心 y=40、厚 4，滑块直径 16、描边 1 |
| 色板行 | 高 44；色点直径 24、间距 12，选中色环 2 |
| 页脚 | 行高 44；按钮高 36、字 13、间距 8 |
| 色相条（自定义颜色页） | 全宽 × 28，圆角 8，0–360° 横向色相渐变；游标宽 4、描边 1 |
| 明度饱和度方块 | 全宽 × min(140, 面板高 − 108)，圆角 8，白→当前色相横向 + 透明→黑纵向叠加；游标直径 14、描边 1 |
| 颜色预览行 | 高 44，钉在面板底部不随滚动；色块 44×28 圆角 8，十六进制文字 12 等宽；右侧「取消」「确定」按页脚按钮尺寸（高 36、字 13、间距 8） |
| 自定义颜色页行距 | 每行前留白 12（固定开销 12×3 + 28 + 44 = 108） |
| 分隔线 | 1，面板边框色 40% alpha |

所有设置面板文案都按单行绘制；标签测量后在可用宽度内尾部省略，不随 `candidateFontScale` 或候选标签字号缩放。

App 的移动端页面继续保留长按延迟、删除速度、退格滑动模式、滑动判定阈值、双击空格句号、Flick、回车键、悬浮布局、配置路径及恢复默认等低频设置。完整主题路径、桌面主题配置和桌面页面行为不受键盘内面板影响。
