# Windows IME 实现说明

本文记录 `crates/keytao-windows-ime` 中的 Windows TSF 输入法实现。

跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)；进程外引擎服务见 [Windows IME engine server](../../docs/windows-ime-server.md)。

## 形态

- DLL：`keytao_windows_ime.dll`
- TextService CLSID：`{4A5C6D7E-8F90-1A2B-3C4D-5E6F7A8B9C0D}`
- Language profile GUID：`{1B2C3D4E-5F60-7A8B-9C0D-1E2F3A4B5C6D}`
- 语言：Simplified Chinese（`0x0804`）

## 注册

文件：`src/registration.rs`

`DllRegisterServer` 执行顺序：

1. 写入 `HKCR\CLSID\{...}\InprocServer32` 与 `ThreadingModel=Apartment`。
2. 调用 `ITfCategoryMgr::RegisterCategory` 注册 7 项 TSF category（见下表）。
3. 优先通过 `ITfInputProcessorProfileMgr::RegisterProfile` 注册 text service 与 language profile（图标指向本 DLL，使用微软 API 规定的 zero-based 索引 `0`）；仅旧系统回退到 `ITfInputProcessorProfiles::Register` + `AddLanguageProfile`。重复注册幂等更新，不先移除旧 profile。
4. 通过 `LoadLibraryExW(..., LOAD_LIBRARY_SEARCH_SYSTEM32)` 加载 `input.dll` 调用 `InstallLayoutOrTip`，将 `0x0804:{CLSID}{ProfileGUID}` 加入当前用户输入法列表。
5. 在 `InstallLayoutOrTip` 返回后调用 `EnableLanguageProfile(TRUE)`，并校验 `IsEnabledLanguageProfile` 与 `GetProfile` 均已启用；未启用则注册失败。

`DllUnregisterServer` 先以 `ILOT_UNINSTALL` 移除用户输入法列表项，再反向移除 profile、category 与 CLSID 注册表树。

安装与状态检查：

- x64 安装包携带 `current`（x64）、`x86` 与 `arm64x` runtime；NSIS 将完整 runtime 复制到 `%ProgramFiles%\KeyTao\keytao-windows-ime-runtime\<version>-<unique>` 后先注册 x86、再注册 native/ARM64X，并将活动目录写入 `HKLM\Software\KeyTao`，避免覆盖已被宿主加载的旧 DLL。
- 主 App 分别读取 `KEY_WOW64_64KEY` 与 `KEY_WOW64_32KEY` 视图校验 DLL 路径与 TSF profile 启用状态（两者均满足才判定 `registered=true`）。若 COM 已完整注册仅当前用户未启用，App 直接在非提权进程补跑 `InstallLayoutOrTip` + `EnableLanguageProfile`；仅 COM/runtime 缺失时触发提权修复。

## TSF 契约与能力声明

### 能力声明矩阵

| TSF category | 当前声明 | 实现依据 |
| --- | --- | --- |
| `GUID_TFCAT_TIP_KEYBOARD` | 是 | TSF keyboard TIP + foreground key event sink |
| `GUID_TFCAT_TIPCAP_UIELEMENTENABLED` | 是 | `ITfCandidateListUIElement` + Begin/Update/EndUIElement |
| `GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT` | 是 | DLL 内嵌品牌图标（资源 ID `1`，索引 `0`） |
| `GUID_TFCAT_DISPLAYATTRIBUTEPROVIDER` | 是 | `ITfDisplayAttributeProvider` + `GUID_PROP_ATTRIBUTE` |
| `GUID_TFCAT_TIPCAP_INPUTMODECOMPARTMENT` | 是 | `ITfLangBarItemButton` + `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION` |
| `GUID_TFCAT_TIPCAP_IMMERSIVESUPPORT` | 是 | 支持现代/AppContainer 宿主（默认经 pipe 接入服务端，回退使用私有 AppContainer 缓存） |
| `GUID_TFCAT_TIPCAP_COMLESS` | 是 | 支持直接类厂激活路径 |
| `GUID_TFCAT_TIPCAP_SECUREMODE` | 否 | librime 用户数据与诊断路径不面向 Secure Desktop |

注：当前只实现基础 UIless candidate contract，不包含 `ITfFnSearchCandidateProvider` / `ITfIntegratableCandidateListUIElement`。

### 关键 TSF 边界

- **激活与接口**：同时实现 `ITfTextInputProcessor` 与 `ITfTextInputProcessorEx`，通过 `ITfThreadMgrEx::GetActiveFlags` 保存 thread mode；注册 `ITfKeyEventSink`、`ITfThreadMgrEventSink` 与 `ITfThreadFocusSink`。
- **语言栏与右键菜单**（`src/language_bar.rs`、`src/app_actions.rs`）：通过 `ITfLangBarItemButton` 暴露“中/英”切换（图标资源 ID `2`/`3`）并同步 `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION`。右键菜单使用临时独立 owner，提供重新部署、打开 App、AI 助手/翻译/润色与语音入口，通过持有 `DllActivityGuard` 的后台线程打开 `keytao://ime/*` URI。
- **Compartment 双向同步**：`Activate` 时初始化并监听 `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE` 与 `GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION`，系统快捷键修改时反向同步引擎且仅在数值变化时触发。
- **失焦与终止**：普通 focus 切换用异步 write session 清空未提交 composition；`Deactivate` 与 `OnKillThreadFocus` 使用同步 write session，宿主拒绝时退回 `ITfContextOwnerCompositionServices::TerminateComposition` 或异步兜底。非 `composition_in_flight` 主动终止的 `OnCompositionTerminated` 必须清引擎状态、caret cache 与候选 UI。
- **光标定位与重试**（`src/accessible_caret.rs`、`src/panel_anchor.rs`、`src/panel_placement.rs`）：区分 `Probe / Cache / System / Accessibility / View / Window` 来源。仅未裁剪且在 owner 显示器内的 fresh Probe 写入 `last_caret` 并停止重探；每次 `apply_ime_state` 最多启动一条 `16/32/64/128/256 ms`（最多 5 次）退避链；`OnLayoutChange` 对可见面板当前 context 的 `TF_LC_CHANGE` 合并为 16 ms 单次重探。TSF 与同线程 `GetGUIThreadInfo` caret 均失败时，在文档锁外经 `OBJID_CARET` / `IAccessible::accLocation` 探测，仍失败则在可见编辑区降级显示（不写 caret cache，不用于模式提示）。
- **UIless 与无障碍通知**（`src/candidate_ui.rs`、`src/candidate_win.rs`）：显示前调用 `ITfUIElementMgr::BeginUIElement`；无论 `pbShow` 真假，只要候选数据变化均调用 `UpdateUIElement`（`ITfCandidateListUIElement` 暴露当前页索引空间）。窗口显示/隐藏/移动调用 `NotifyWinEvent(EVENT_OBJECT_IME_SHOW/HIDE/CHANGE, ...)`，避让 `IFrameworkInputPane::Location()` 触摸键盘，`WM_NCDESTROY` 失效句柄并在下次显示按需重建，`WM_MOUSEACTIVATE` 返回 `MA_NOACTIVATE` 支持不抢焦点的鼠标点选。

### 与通用层的已知偏离

| 偏离 | 原因 | 影响范围 | 收敛方式 |
| --- | --- | --- | --- |
| 一个 `TextService`（宿主 UI 线程）共用一个引擎 session，而非一个 `ITfContext` 一个 session（见 `docs/ime-common-layer.md`《不变量》） | TSF 每线程只建一个 text service，按 context 同步建毁 session 与“不在宿主 UI 线程阻塞引擎”的约束冲突 | 同线程跨输入框切换时组字进度不保留（焦点切换本就会重置）；`ascii_mode` 由 `TsfState` 维护不漂移 | 后续按 `ITfDocumentMgr` 指针维护 session map，在 `OnUninitDocumentMgr` 回收 |

## 初始化与线程安全

文件：`src/lib.rs`、`src/text_service.rs`、`src/state.rs`、`src/engine_backend.rs`、`src/globals.rs`

1. `DllMain` 仅保存实例句柄并调 `DisableThreadLibraryCalls`。
2. `DllGetClassObject` 初始化 `runtime_log`（先 `pin_module()` 固定 DLL 至宿主退出，避免后台线程在卸载后执行）并返回 `ClassFactory`。所有架构的 TIP 静态链接 CRT。
3. `TextService::Activate` 只做轻量 TSF 接线，不在激活回调中初始化引擎；收到焦点或按键测试时在命名后台线程连接 `keytao-windows-ime-server.exe`（或按回退策略创建进程内引擎）并将结果写入 mailbox。warmup/reload 期间 `OnTestKeyDown` 与 `OnKeyDown` 统一放行。
4. `rime.dll` 配置为 delay-load，仅在进程内路径首次构建引擎前按 DLL 同级绝对路径预加载。
5. `TsfState` 是 STA 内的 `Rc<RefCell<_>>`；COM sink 只持 `Weak` 引用避免循环引用；候选窗与字体在首次显示时懒加载，并在调用 Win32/TSF 写会话前释放 `TsfState` borrow，杜绝重入冲突。
6. 所有 COM 入口、`DllMain`、DLL exports 均包裹 `catch_unwind`（`guard()` 同时屏蔽浮点异常），panic 映射为 `E_UNEXPECTED`；候选窗 `wnd_proc` panic 退回 `DefWindowProcW`。后台任务与 COM 对象持 `DllActivityGuard` 保护 `DllCanUnloadNow`。
7. 主题读取通过 `RegGetValueW` 直接查 `AppsUseLightTheme`，不在输入路径起子进程。

## 按键处理

文件：`src/key_event_sink.rs`、`src/key_map.rs`、`src/preserved_keys.rs`、`src/solo_shift.rs`、`src/deferred_keys.rs`

- `key_map.rs` 将 VK 转 X11 keysym：数字行与 OEM 标点用当前 HKL `ToUnicodeEx(..., flag=4)` 解析；带 Control 组合跳过 `ToUnicodeEx` 改走布局无关表；`VK_PACKET` 通过 `GetKeyboardState` + `ToUnicode` 解包（触摸键盘翻页 `0xF003`/`0xF004` 映射为 `XK_Page_Down`/`XK_Page_Up`）；`VK_F4` 映射为 `XK_F4`；Win 键映射为 `RIME_MOD_SUPER`。
- 应用快捷键与系统快捷键（Ctrl/Alt/Win 普通组合、Shift+Insert/Delete/F4、AltGr 等）在进引擎前透传宿主；保留 Rime `switcher/hotkeys`、已生效的 `key_binder` 快捷键、有组字/预测时的 `Ctrl+Delete`（以及习惯预测的 `Shift+Delete`），以及桌面 AI/语音快捷键。
- 修饰键轻点在 `OnTestKeyDown`/`OnTestKeyUp` 跟踪，确认同侧 solo 轻点（500 ms 内，Shift 或配置开启的 Control/Alt）后将 press + `RIME_RELEASE_MASK` 成对送入引擎；Caps Lock 在 `OnKeyDown` 映射为 `Caps_Lock`（`0xffe5`）并反转切换后 Lock 位以还原切换前状态，始终向宿主返回 `pfEaten=FALSE`。
- `OnTestKeyDown` 对普通可打印键保持宽松判定；若中文模式下引擎拒绝且处理后无组字，为兼容 IMM32/CUAS 宿主（`VK_PROCESSKEY`），由 `complete_unhandled_key()` 把原字符追加到本次 commit 经正常 TSF 路径提交并消费原键。
- **提交与重试**：所有 commit 均在 composition 内写入并将 selection 折叠到 range 末尾后再 `EndComposition`，确保顶功时新 preedit 位于旧提交之后。首次同步 write session 失败且 `SetText` 未写入时，按绑定 `input_generation` 与 `client_id` 的 `TF_ES_ASYNCDONTCARE` 重试一次；`EndComposition` 失败保留句柄在文档锁外调 `TerminateComposition`。
- **语音与 AI 动作**（`src/voice_win.rs`、`src/voice_state.rs`、`src/voice_runtime.rs`、`src/ai_key_tracker.rs`）：Pipe 模式下语音快捷键触发服务端的 `VoiceToggle`/`VoicePoll` 并展示浮层语音条；AI 快捷键通过 `keytao://ime/*` 唤醒主 App。

## 敏感与禁用输入上下文

文件：`src/input_context.rs`

- 实时读取 context 的 `GUID_COMPARTMENT_KEYBOARD_DISABLED`、`GUID_COMPARTMENT_EMPTYCONTEXT`（并注册 `ITfCompartmentEventSink` 以便在不等待下次按键的情况下立即清 UI）以及 thread manager 的 `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE`；焦点文档为空视为禁用。
- 焦点变化时通过同步只读 session 查 `GUID_PROP_INPUTSCOPE`（`ITfInputScope::GetInputScopes`）与原生 RichEdit 密码样式：密码/PIN 命中 `InputContextPolicy::sensitive()` 直通；仅 `IS_PRIVATE` 时使用 `InputContextPolicy::private()` 与独立无学习运行时。
- Word/RichEdit 对有效选区返回 `E_FAIL` 记为 `Unavailable`，同步只读 session 被拒记为 `ProbeFailed`（`preserved_keys::PROBE_FAILED_RETRY_DELAYS_MS = [50, 200, 800]`，持续未知时限流 250 ms 重试、连续 3 次 `TS_E_SYNCHRONOUS` 退避到 1 s）。同一 COM context 保留上次已知 scope，后续探测失败不得将受限/私密上下文降级为普通学习会话。
- 新引擎在 `poll_engine_builds()` 安装后立即补推缓存上下文策略。

## 嵌入 / 非嵌入模式与候选窗主题

文件：`src/candidate_win.rs`、`src/panel.rs`、`src/outline_font.rs`、`src/color_emoji.rs`、`src/panel_anchor.rs`

- 设置位于 `%APPDATA%\keytao\theme.yaml` 的 `ui.embeddedComposition`（兼容别名 `embedded_composition`），**默认值为 `true`**（`crates/keytao-theme/default-theme.yaml`），`ui.hideCandidatePanel = true` 或 UIless 宿主强制嵌入。TIP 通过进程级 `ThemeResolver`（250 ms 缓存）读取。
- **嵌入模式**：将非空 preedit 写入 composition range 并设置 `GUID_PROP_ATTRIBUTE`（`GUID_DISPLAY_ATTRIBUTE_INPUT` / `CONVERTED`），光标经 `keytao_core::utf16_offset_from_chars` 换算为 UTF-16 偏移同步到 TSF selection。
- **非嵌入模式**：不写正文 preedit，由候选面板渲染；常规 TSF 定位失败时用 `PanelAnchor` 对原选区 clone 建空 composition 触发宿主布局协议（不调用 `SetText`/`SetSelection`，收尾只 `EndComposition`）。提交时在一次 write session 内临时 `StartComposition` → 写提交 → 折叠 selection → `EndComposition`。
- **渲染与缓存**：`panel.rs` 将 `ResolvedImeTheme` + `CandidatePanelModel` / `ModeHintModel` 直接按宿主显示器 `dpi_scale` 栅格化到 BGRA layered window buffer，字体按字形依次回退（Microsoft YaHei / SimSun → Segoe UI Emoji → Segoe UI Symbol → Segoe UI，正确处理 `FE0E`/`FE0F`/ZWJ）。缓存模型签名、位置、scale 与主题签名，未变跳过重绘。

## 重载与部署协同

- **默认 Pipe 模式**：服务端监听 `%APPDATA%\keytao\keytao-ime.reload`；DLL 以 250 ms 缓存调用 `Generation` RPC 检测变化并在后台重建 session。
- **进程内回退**：使用 `keytao_core::ReloadStamp` 检测 `%APPDATA%\keytao\keytao-ime.reload`（按键路径 250 ms 节流，焦点回调失效缓存），先释放旧映射再后台 `init_without_deploy()`。
- **部署协同**：主 App 与引擎初始化共用 `Local\KeyTao.WindowsIme.EngineInit` 互斥量，部署期间使用 `.keytao-windows-build-repair-v1` 标记与 `WindowsImeProfileDeploymentGuard`（`DeactivateProfile` / `ReleaseInputProcessor`）释放已映射产物并在完成后恢复。

## 排查入口

- 结构化日志位于 `%APPDATA%\keytao\log\keytao-windows-ime.log`（AppContainer 在各自重定向 `%LOCALAPPDATA%\KeyTao\log\`）与 `keytao-windows-ime-server.log`，由 `%APPDATA%\keytao\runtime-log.json` 控制开关与级别（默认 `info`），`KEYTAO_WINDOWS_IME_DIAGNOSTICS=1` 提升至 `verbose`（关闭设置优先）。`KEY_DIAGNOSTIC_LIMIT = 65_536` 限制单进程按键诊断条数，严禁记录输入正文。
- 核心状态检查项：
  - `windows_ime_status`：`packaged`、`registered`（要求 `registered_dll && profile_enabled`）、`runtime_dir`、`dll_path`、`registered_path`、`user_data_dir`、`shared_data_dir`、`reload_stamp_path`、`reload_stamp_signature`。
  - 注册表：`HKCR\CLSID\{4A5C6D7E-8F90-1A2B-3C4D-5E6F7A8B9C0D}\InprocServer32`、TSF profile `langid=0x0804` / `{1B2C3D4E-5F60-7A8B-9C0D-1E2F3A4B5C6D}`（`TF_IPP_FLAG_ENABLED`）、`HKCU\Software\KeyTao\Ime` 的 `EngineMode` 与 `HKCU\...\Run` 的 `KeyTaoImeServer`。
  - 运行目录包含 `keytao_windows_ime.dll`、`keytao-windows-ime-server.exe`、`rime.dll`/`rime-arm64.dll`、`rime-data/default.yaml`。

## 发布门槛

- Windows 安装包必须通过 `scripts/verify-windows-bundle.ps1`，校验 x86/x64/ARM64/ARM64X 目标、delay-load、静态 CRT、三个内嵌图标资源、版本化 runtime staging 与 NSIS 架构选择。
- 正式公开发行须在 CI 对 TIP DLL、服务端与安装包进行可信代码签名。
- 完整 Narrator 无障碍与系统搜索集成仍需补齐 `IME_Candidate_Window` UIA automation id 及搜索候选提供者接口。
