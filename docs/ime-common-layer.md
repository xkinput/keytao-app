# 输入法通用层实现规范

本文定义 KeyTao 系统输入法前端的通用层边界。平台实现只处理系统协议、原生按键转换、光标定位与 UI 渲染，稳定行为统一收敛到 `keytao-core`、`keytao-core-ffi`、`keytao-theme` 与 `keytao-handwriting`。

## 架构边界

所有直接操作 librime 的代码都在 `crates/keytao-core/src/rime/`：

- `deploy()` / `isolated_deploy::deploy_packages()` 负责 `setup()`、`initialize()`、`full_deploy_and_wait()` 与部署校验。
- `setup()` 每个进程只执行一次，librime 首次设置的日志目录不会随 finalize 或目录切换重置；每次 maintenance 前必须确保该目录存在，失败返回 Rust 错误。
- `ImeBackend` 抽象单会话后端（默认 `RimeBackend`，键道6 可选内置 `libjd-engine` 的 `JdBackend`），统一产出 `ImeState`。

平台层不得直接操作 librime，也不得复制通用层已实现的规则：

- 方案包目录解析与切换（`RuntimeDirs`、`isolated_deploy`、`switcher_model`，见《数据目录与部署》）。
- reload stamp 的路径、签名与变更检测（`ReloadStamp` / `ReloadStampGate`，见《Reload 规范》）。
- 候选选择、高亮、删除、翻页、提交、清空、Enter（走 librime 官方 API，见《候选交互规范》）。
- 文本到 keysym 映射、Enter 判定、空 composition bypass、CapsLock 归一（`key_policy`，见《按键事件规范》）。
- 光标与选区偏移换算（`char_offset_from_utf8` / `utf16_offset_from_chars`，见《统一状态模型》）。
- 密码与隐私输入上下文策略（`InputContextPolicy`，见《敏感输入上下文》）。
- 输入习惯、输入记忆、预测行与移动端手写状态机（见各自章节）。

平台差异（系统协议、原生键码映射、窗口/视图绘制、reload 触发机制）留在平台层，不向 `ImeState` 或 `theme.yaml` 塞入单平台专用字段。

## 引擎通信模型

librime 是进程内 native library，通用层和引擎的通信发生在 `keytao-core` 内部：

```text
platform key event
  -> X11 keysym + Rime modifier mask
  -> ImeRuntimeSession::process_key_result()
  -> ImeBackend::process_key_result()
  -> KeyProcessResult { accepted, state: ImeState }
  -> platform commit/preedit/candidate adapter
```

部署与重载链路：

```text
App installs/materializes scheme package
  -> isolated_deploy::deploy_packages() (in deploy child / Windows server / :rime_deployer)
  -> App writes keytao-ime.reload (ReloadStamp)
  -> running IME calls ImeRuntime::reload_without_deploy()
  -> generation += 1
  -> ImeRuntimeSession refreshes internal backend lazily
```

按键输入只有两个参数进入通用层：

- `keycode`：X11 keysym（如 Return `0xff0d`、Escape `0xff1b`）。
- `mask`：Rime modifier mask（Shift、Control、Alt、Super/Hyper/Meta、Lock、Repeat、Release；NumLock/鼠标状态等在通用层过滤）。

通用层返回两类输出：

- `accepted`：引擎是否接受该按键，平台据此决定是否吞掉原生事件。
- `ImeState`：提交文本、preedit、cursor、选区、候选、预测状态、highlight、page、select keys、ascii mode 等。

### 英文模式与可选方案

- **Easy English（`easy_en`）**：独立 Rime 方案，安装器从 [rime-easy-en](https://github.com/BlindingDark/rime-easy-en) 提取方案、词典、Lua 脚本与许可证，生成关闭外部分词器的 `easy_en.custom.yaml`。直接启用会切换活动方案；从中文方案临时切英文时，默认使用已就绪的英文词库，不可用或用户显式选择 ASCII 时直通 ASCII。桌面偏好保存在 `keytao-ime.json` 的 `englishMode` 字段，修改后经 reload stamp 生效。`ImeRuntimeSession::set_english_mode()` 在词库模式切换 schema 并保存/恢复中文方案与选项；`ImeState::is_english_mode()` 驱动中英指示，`ascii_mode` 仍只表示透传（英文词库模式保持它为 `false`）。
- **万象（`wanxiang`）**：可选独立方案包，由 `crates/keytao-app-core/src/wanxiang.rs` 从 KeyTao CDN 下载 [amzxyz/rime-wanxiang](https://github.com/amzxyz/rime-wanxiang) 发布包，校验 SHA-256 与归档内容，在独立包运行目录内部署上游 Rime 源码（含 Lua），支持 `base`/`pure`/`lite` 及双拼辅助码变体，可选搭配共享语法模型 `models/wanxiang-lts-zh-hans.gram`。部署失败回滚源文件，卸载保留个人修改与学习词库。
- **嵌入预编辑**：Windows、macOS、Linux 共享 `theme.yaml` 的 `ui.embeddedComposition` 开关。开启时在输入框显示预编辑，关闭时由候选面板显示，面板以 `panel.preeditGap`（默认 `8`）分隔预编辑与候选行。

## 线程模型

librime 的 C API 无线程安全承诺。`keytao-core` 持有一把进程级可重入锁 `RIME_API_LOCK`，将全部 `rime_api` 调用序列化（包括 `Engine` 所有方法与 `Drop`、session 建毁、setup/initialize/finalize/deploy、schema 校验与版本查询）。

线程模型不变量：

- 平台层不得绕过 `keytao-core` 直接调用 librime。
- 多线程前端共享同一个 `ImeRuntime`，无需自建 librime 锁。
- 锁只覆盖单次引擎调用或逻辑事务（`process_key` + `extract_state`），不跨慢 IO 持有。
- reload 检测与部署在后台执行；部署/重载期间输入入口走非阻塞屏障检查，返回暂不可用并放行按键。输入上下文策略先原子记录，引擎恢复后应用，不丢失敏感限制。
- `keytao-core` 不对锁 `unwrap()`，中毒锁统一 `PoisonError::into_inner()`，防止 panic 越过 FFI 边界。

## 代码分层

| 层级 | 位置 | 职责 | 不应承担 |
| --- | --- | --- | --- |
| IME runtime + core | `crates/keytao-core`、`crates/keytao-handwriting` | librime / libjd 调度、`ImeRuntime`、reload generation、目录隔离、`ImeState`、key policy、输入习惯、预测行、手写识别与状态机 | 平台协议、窗口绘制、系统安装 |
| C FFI | `crates/keytao-core-ffi` | 为 Swift/C 前端提供 per-session C ABI、主题解析、预测/习惯/手写/语音桥接 | 平台策略、UI 样式、按键猜测 |
| Platform frontend | `crates/keytao-linux-ime`、`crates/keytao-macos-ime`、`crates/keytao-windows-ime`、`crates/keytao-windows-ime-server`、`flutter_app/android/app`、`crates/keytao-ios-ime` | 系统输入法协议、按键转换、提交/preedit/候选 UI、日志诊断 | Rime 业务状态、配置合并、跨平台视觉语义 |
| App integration | `crates/keytao-app-core`、`crates/keytao-app-bridge`、`flutter_app` | 方案包安装/迁移/部署、状态展示、`ReloadStamp::write()`、输入记忆云同步、种子写入 `theme.yaml`/`keyboard.yaml` | 接管系统按键热路径、自拼 reload stamp 签名 |

## Runtime/Core 契约

### `deploy(user_data_dir, shared_data_dir)`

- 进程内 `setup()` + `initialize()` 只在首次执行；后续部署运行 `full_deploy_and_wait()`。
- `shared_data_dir` 必须包含基础 Rime 数据（至少有 `default.yaml`）。
- 调用方应将 deploy 放在后台线程或独立部署进程中。

### `ImeRuntimeSession`

每个输入上下文创建独立 `ImeRuntimeSession`（已登记偏离见《不变量》）。公开操作分组：

| 分类 | 操作 |
| --- | --- |
| 按键 | `process_key_result(keycode, mask)`、`process_keys_result(keys)`、`process_enter()` |
| 只读 | `state()`、`raw_input()`、`is_ascii_mode()`、`input_policy()`、`all_candidates_limited(max)` |
| 候选 | `select_candidate_on_page(index)`、`select_candidate_global(index)`、`highlight_candidate_on_page(index)`、`delete_candidate_on_page_result(index)`、`change_page(backward)` |
| 组字收尾 | `commit_composition()`、`clear_composition()`（`reset()` 为别名）、`commit_raw_input()` |
| 模式与策略 | `set_ascii_mode(enabled)`、`set_english_mode(enabled)`、`set_input_policy(policy)` |
| 预测与习惯 | `mark_prediction_in_use()`、`forget_habit_suggestion(text)`、`sync_input_habits()`、`retain_inline_corrections()`、`clear_inline_corrections()` |

候选、翻页、清空、提交一律调用 librime 官方 API（`RimeSelectCandidateOnCurrentPage`、`RimeSelectCandidate`、`RimeHighlightCandidateOnCurrentPage`、`RimeDeleteCandidateOnCurrentPage`、`RimeChangePage`、`RimeCommitComposition`、`RimeClearComposition`、`RimeGetInput`），仅在旧 ABI 缺函数指针时退回合成按键。全平台（含 iOS）均基于 `scripts/librime-versions.env` 固定的 librime（当前 `1.19.0`）构建，无平台专属 API 门控。

### `ImeRuntime`

- `ImeRuntime::new()` / `with_dirs(user_data_dir, shared_data_dir)`：创建运行时。
- `init_without_deploy()` / `reload_without_deploy()`：系统输入法只加载 App 已部署产物，不自行部署。
- `init()` / `reload()`：部署并初始化/重载。
- `create_session()`：目录已就绪且未重载时创建并登记 `ImeRuntimeSession`；初始化/重载中返回错误，由宿主重试。
- 每个 session 绑定创建时解析的 user/shared 目录；另一 runtime 切换进程级 librime 目录时旧 session 暂时拒绝操作，切回所属目录后恢复。
- `reload_without_deploy()` 在全局锁与写屏障内丢弃全部存活 session 的后端（保留各自 `ascii_mode`），执行 `RimeFinalize` → 重新 `setup`/`initialize` → `generation += 1`；各 session 下次访问时懒重建并恢复 `ascii_mode` 与 `InputContextPolicy`。必须经过 finalize 是因为 librime 用 `weak_ptr` 缓存编译产物，只要存在存活 session 就无法加载新产物。
- FFI 初始化校验失败且旧 runtime 仍有效时，保留旧句柄与当前组字，不提前推进句柄 epoch。

## FFI 契约

非 Rust 平台通过 `keytao-core-ffi` 的 per-session C ABI（macOS / iOS）或 `crates/keytao-app-core/src/android_jni/mod.rs` 的对称 `Java_..._KeytaoNativeBridge_native*` JNI 导出接入。

### panic 边界与返回值所有权

- 全部 `extern "C"` 与 `Java_*` 导出均包在 `catch_unwind(AssertUnwindSafe(..))` 内；panic 返回 `null`/`false`/`0`，仅记录函数名与 panic 消息（C 侧写 stderr，Android 写 logcat TAG=`KeytaoNative`），不记按键与正文。
- 平台收到 `null`/`false` 按“本次操作未发生”处理，保留上一次 UI 状态，不得据此销毁 session。
- 所有非 null `char *` 返回值均为 UTF-8 C string，调用方必须用 `keytao_free_string()` 释放。
- 输入上下文销毁或进程退出时调用 `keytao_destroy_session()`。

### C ABI 分组

| 分组 | 主要入口 |
| --- | --- |
| 生命周期 | `keytao_init`、`keytao_is_initialized`、`keytao_prewarm`、`keytao_reload`、`keytao_create_session`、`keytao_try_create_spare_session`、`keytao_destroy_session`、`keytao_engine_enabled_at` |
| 按键 | `keytao_session_process_key_json`、`keytao_session_process_key_with_panel_json`、`keytao_session_process_modifier_tap_json`、`keytao_session_process_enter_json` |
| 候选 | `keytao_session_select_candidate_json`、`keytao_session_select_candidate_global_json`、`keytao_session_delete_candidate_json`、`keytao_session_candidate_is_user_phrase`、`keytao_session_candidate_word_action_json`、`keytao_session_change_page_json`、`keytao_session_all_candidates_json` |
| 组字收尾 | `keytao_session_commit_composition_json`、`keytao_session_clear_composition_json`、`keytao_session_reset_json` |
| 状态与模式 | `keytao_session_state_json`、`keytao_session_raw_input`、`keytao_session_get_ascii_mode`、`keytao_session_set_ascii_mode_json`、`keytao_session_get_english_mode`、`keytao_session_set_input_policy_json` |
| 方案与包切换 | `keytao_session_list_schemas_json`、`keytao_session_list_switcher_packages_json`、`keytao_session_select_package_schema_json`、`keytao_session_schema_switches_json`、`keytao_session_current_schema_json`、`keytao_session_select_schema_json`、`keytao_session_get_option`、`keytao_session_set_option_json`、`keytao_session_set_switch_options_json` |
| 能力与 key policy | `keytao_engine_capabilities`、`keytao_session_capabilities`、`keytao_text_to_keysym`、`keytao_key_policy_is_enter`、`keytao_key_policy_should_bypass`、`keytao_utf16_offset_from_chars` |
| Reload 与部署态 | `keytao_reload_stamp_path_at`、`keytao_loaded_reload_stamp_signature`、`keytao_reload_if_stamp_changed`、`keytao_isolated_schema_state_at`、`keytao_deployment_in_progress_at`、`keytao_deployment_hint` |
| 预测、习惯与记忆 | `keytao_set_state_callback`、`keytao_set_prediction_callback`、`keytao_set_input_habits_dir`、`keytao_sync_input_habits`、`keytao_clear_prediction_context`、`keytao_session_mark_prediction_in_use`、`keytao_session_forget_habit_suggestion_json`、`keytao_memory_reminder_step`、`keytao_memory_reminder_shown` |
| 主题与键盘 | `keytao_set_ui_capabilities`、`keytao_set_theme_paths`、`keytao_set_system_color_scheme`、`keytao_resolve_theme_json`、`keytao_resolve_keyboard_json`、`keytao_list_themes_json`、`keytao_apply_theme`、`keytao_list_keyboards_json`、`keytao_apply_keyboard` |
| 手写（iOS） | `keytao_handwriting_model_info_json`、`keytao_handwriting_model_is_ready`、`keytao_handwriting_models_dir`、`keytao_handwriting_load_file`、`keytao_handwriting_load_bytes`、`keytao_handwriting_unload`、`keytao_handwriting_recognize_json`、`keytao_handwriting_session_*` |
| 日志与释放 | `keytao_log_enabled`、`keytao_log_event`、`keytao_log_keystroke`、`keytao_log_drain_key_stats`、`keytao_log_flush`、`keytao_free_string` |

### 进程级注入前置条件

自绘前端在首次获取 JSON 状态或 UI model 之前，必须完成三项进程级注入（默认值面向软键盘候选条，不注入会导致桌面端静默错配）：

1. `keytao_set_ui_capabilities(...)`：未声明时 `supports_vertical = false`，`orientation: vertical` 会静默失效。
2. `keytao_set_theme_paths(default, user)`：不注入时只用内置默认主题，不读用户 `theme.yaml`。
3. `keytao_set_system_color_scheme("dark" / "light" / null)`：不注入时 `keytao-theme` 会探测系统外观（macOS/Linux 会起子进程），输入法进程应直接注入系统外观。

## 统一状态模型

`ImeState`（`crates/keytao-core/src/state.rs`）是所有平台前端的唯一 UI 与提交输入：

| 字段 | 含义 | 平台应用规则 |
| --- | --- | --- |
| `committed` | 本次操作产生的提交文本 | 非空时先清旧 preedit，再写入宿主；若 `delete_before > 0`（行内纠错），先删前 `delete_before` 个字符再提交 |
| `preedit` / `commit_preview` | 当前预编辑与完整提交预览 | 用平台 composition/marked text 更新；为空时清除 |
| `cursor` / `sel_start` / `sel_end` | preedit 光标与已转换选区，**单位为 Unicode 标量（char）偏移** | 由通用层从 UTF-8 字节偏移换算；平台再换到原生单位 |
| `candidates` | 当前页候选（含 `text`、`comment` 及可选行内替换字段） | 空则隐藏候选窗或 lookup table |
| `highlighted_candidate_index` | 当前高亮候选索引 | 映射为高亮或默认空格选择目标 |
| `page` / `page_size` / `is_last_page` | 分页元数据 | 驱动翻页按钮与页态 |
| `select_keys` | Rime 候选选择键 | **只用于候选 label**；为空时 label 兜底到 `DEFAULT_SELECT_KEYS`（`1234567890`），按键拦截不得兜底 |
| `prediction` / `prediction_source` / `prediction_loading` / `cloud_start` / `cloud_focused` | 预测行与组字期 AI 候选状态 | 见《预测行》 |
| `ascii_mode` / `switch_hint` | 中英模式与开关变化提示 | 驱动状态与模式提示；`ascii_mode` 不是 bypass 判据 |
| `schema_id` / `schema_name` / `schema_shortcuts` / `modifier_taps` / `ai_shortcuts` / `ai_action` / `voice_shortcut` / `voice_toggle` | 当前方案、快捷键与动作信号 | 驱动平台快捷键透传、AI 与语音触发 |

按需拉取全量候选使用 `all_candidates_limited(max)` / `keytao_session_all_candidates_json` / `nativeAllCandidates`。

### `committed` 交付契约

- 只读查询 `state()` 不调用 `RimeGetCommit`，其 `committed` 恒为 `None`。
- 提交文本只在变更操作（按键、Enter、选词、翻页、提交/清空、切模式等）的返回值中出现一次；平台必须应用该返回值，不可丢弃后再查 `state()`。

### 偏移单位换算

| 平台 | 原生单位 | 换算方式 |
| --- | --- | --- |
| Linux IBus | Unicode 标量 | 直接使用 `cursor`，clamp 到 `preedit.chars().count()` |
| Linux Wayland v1/v2 | UTF-8 字节 | 后端 `preedit_cursor_bytes()` |
| macOS / Windows / Android / iOS | UTF-16 code unit | `keytao_core::utf16_offset_from_chars` / `keytao_utf16_offset_from_chars` / `nativeUtf16OffsetFromChars` |

### 状态应用顺序

1. 若 `committed` 非空且存在旧 preedit，先清旧 preedit。
2. 如 `delete_before > 0` 先删除宿主对应字符，再提交 `committed`。
3. 设置新的 `preedit`、`cursor` 和选区（与提交在同一次协议事务里写回，确保顶功不丢新 preedit）。
4. 更新 `ascii_mode` 与提示。
5. 根据 `candidates` 显示或隐藏候选 UI。
6. 按 `accepted` 决定是否继续将原生按键交给宿主。

`accepted = false` 时仍必须先应用返回的 `committed` 与新状态，再把原字符交回宿主（如 ExpressEditor 先提交旧组字再拒绝当前符号）。Shift release 同样必须应用完整状态。

## 按键事件规范

平台向通用层发送 `keycode`（X11 keysym）+ `mask`（Rime modifier mask，定义在 `crates/keytao-core/src/key_policy.rs`）：

| 名称 | 值 | 含义 |
| --- | --- | --- |
| `Shift` | `0x0001` | Shift |
| `Lock` | `0x0002` | CapsLock toggle；平台照传，`normalize_key_for_modifiers` 折算字母大小写并保留该位，`rime_modifier_mask` 在快捷键判定中忽略它，派发 librime 时恢复给 `ascii_composer` |
| `Control` | `0x0004` | Control |
| `Alt` / `Mod1` | `0x0008` | Alt / Option |
| `Super` | `1 << 26` | macOS Command / Windows Win |
| `Hyper` | `1 << 27` | X11 Hyper |
| `Meta` | `1 << 28` | X11 Meta |
| `Repeat` | `1 << 29` | 宿主按键重复标记；`rime_modifier_mask` 剥离，核心 AI 快捷键匹配据此防重复触发 |
| `Release` | `1 << 30` | key release（主要用于修饰键轻点释放） |

常用特殊键 keysym：Return `0xff0d`、KP_Enter `0xff8d`、Backspace `0xff08`、Delete `0xffff`、Escape `0xff1b`、Space `0x0020`、Tab `0xff09`、Left/Up/Right/Down `0xff51..=0xff54`、Home/End `0xff50`/`0xff57`、PageUp/PageDown `0xff55`/`0xff56`、F4 `0xffc1`、Shift_L/R `0xffe1`/`0xffe2`。

### 可打印键与文本映射

- 能拿到布局后字符时优先传实际字符 keysym，保留对应修饰键 mask（如 Shift+a 传 `0x41` + Shift mask）。
- NumLock 不进 mask；平台无需自写 CapsLock 大小写补偿，`normalize_key_for_modifiers` 在 Shift/Lock 有效时按 `CapsLock XOR Shift` 折叠 ASCII 字母，两者都未按下时保持传入大小写。
- 文本转 keysym 统一走 `key_policy::keysym_for_char` / `keysym_for_text`（FFI `keytao_text_to_keysym`，JNI `nativeTextToKeysym`）：ASCII 与 Latin-1 直通，其余用 `0x01000000 | codepoint`，控制字符返回 `0`/`None`。返回 `0` 时不送引擎直接上屏；送入引擎后若 `accepted == false`，平台必须把原文直接上屏。

### bypass 规则

统一契约：**任何模式下普通按键都先进引擎，未接受的可打印键再由平台放行**。空 composition 放行判定统一走 `key_policy::should_bypass_empty_composition`（FFI `keytao_key_policy_should_bypass`，JNI `nativeShouldBypassKey`）：

- 空 composition 时提前放行：导航/编辑类 nonstarter（Space、Return、Backspace、Delete、Tab、Escape、Home..Begin `0xff50..=0xff58`、方向键、翻页键）以及系统保留修饰键组合（Super/Hyper/Meta，见 `is_system_reserved_modifier`）。
- `ascii_mode` 不是 bypass 判据，按键仍需进 `ascii_composer` 以便开关键与标点规则生效。
- Ctrl / Alt 组合键：平台按已生效 Rime 配置转发 `switcher/hotkeys`、`key_binder` 声明的绑定及删除候选键（Ctrl+Delete），普通应用快捷键与系统快捷键（Ctrl+Space、AltGr、Win 等）由宿主处理。
- Windows TSF `OnTestKeyDown` 对普通可打印键保持宽松接管；引擎拒绝且处理后无组字时，为兼容 IMM32/CUAS 宿主（`VK_PROCESSKEY`），由平台补提交原字符（若有旧 commit 则追加在其后）并消费原键。
- 有 composition 时未映射键（如小键盘 Enter `0xff8d`）不得直接放行，必须送入引擎。

### 修饰键轻点（Shift / Control / Alt）

- 仅在未混入其他 keyDown 的 solo release 时送入引擎（`Shift_L`/`Shift_R` 等 keysym + `Release` mask），Shift+其他键走普通路径。
- Windows、Linux 与 Android 实体键盘同时支持有效 Rime 配置声明的同侧 Control / Alt 轻点（500 ms 内完成）；桌面英文词库模式保留切入前中文方案的单侧 Shift 禁用规则。macOS 中/英键（Caps Lock）按系统设置切换输入源。

## 候选交互规范

候选交互全部经 session API 完成：

- **Enter**：唯一语义是 `process_enter()`；先送 `XK_Return`，仅当引擎未接受且正在组字时由核心 fallback 到 `commit_raw_input()` 并保留已有 commit。平台不得自行提交 preedit 字面量。
- **数字/选择键**：平台不得本地拦截数字键选词，一律送引擎由 schema 的 `select_keys`/`key_binder` 决定。
- **方向键导航**：可见面板的方向键通过 `key_policy::candidate_arrow_key` 统一映射为候选移动/翻页动作，兼容横竖排与包切换菜单。
- **翻页 / 取消 / 点选 / 悬停**：分别调用 `change_page(backward)`、`clear_composition()`、`select_candidate_on_page(index)`、`highlight_candidate_on_page(index)`（仅视觉悬停时不要回写高亮）。Linux 自绘面板（wlroots、KDE、XIM 及 IBus `X11OverlayPanel`）均已通过 `panel_hit` 支持点击选词与翻页。

### 失焦与上下文结束矩阵

结束组字只走 `commit_composition()` 或 `clear_composition()`，不得伪造 `XK_Return`/`XK_Escape`，且必须同步清除宿主 preedit / marked text 与候选 UI：

| 平台 | 触发信号 | 处置 |
| --- | --- | --- |
| macOS | `deactivateServer:`、`commitComposition:` | 提交 |
| macOS | `cancelComposition` | 丢弃 |
| Windows | `Deactivate`、`OnKillThreadFocus` | 提交；先用同步 write session，宿主拒绝时退回 `TerminateComposition` 或异步兜底；普通 focus 切换走异步 edit session |
| Linux IBus / GNOME | `focus_out`、`reset`、`disable` | 丢弃；preedit focus mode 只发 `CLEAR(0)` |
| Linux Wayland v1 | `reset` / 失焦 | 将当前 preedit 放入 `preedit_string` 提交参数，本地 `clear_composition()` |
| Android | 输入上下文结束 | 丢弃用 `clear_composition()`，需要提交用 `commit_composition()` |
| iOS | `viewWillDisappear`、`textWillChange`、`selectionWillChange` | 丢弃并清除宿主 marked text |

### 按键重复

抓取键盘的前端必须为被消费的按键自行实现重复（Linux Wayland v2 按 `repeat_info` 与 `xkb_keymap_key_repeats` 实现；KDE v1 `wl_keyboard` 无 `repeat_info`，按 delay 600 ms、rate 25/s 兜底）。

## 敏感输入上下文

密码框与 PIN 框禁用中文组字；隐私/无痕上下文可保留组字但禁止学习。两类场景均不得写入用户词库、输入习惯、剪贴板历史或运行日志。

通用层提供 `InputContextPolicy`（`crates/keytao-core/src/state.rs`）：

```rust
pub struct InputContextPolicy {
    pub composing: bool,
    pub learning: bool,
    pub allow_explicit_word_actions: bool,
}
```

- `Default`：`composing = true, learning = true, allow_explicit_word_actions = false`。
- `InputContextPolicy::sensitive()`：三者皆 `false`。切入后先 `clear_composition()`，此后按键完全不进引擎，直接返回 `accepted = false` 与只读快照。
- `InputContextPolicy::private()`：`composing = true, learning = false, allow_explicit_word_actions = false`。
- **librime 学习抑制**：`learning == false` 时，`keytao-core` 为当前 session 设置 librime 1.19+ 的 `private_mode = true`，使 `Memory::OnCommit` 不写入 userdb，同时关闭输入习惯学习。
- **AI 预测与显式词条操作**：由 `allows_ai_prediction()` / `allows_candidate_word_actions()` 控制（`composing && (learning || allow_explicit_word_actions)`）。密码与真正无痕/隐私框保持关闭；仅设 `TYPE_TEXT_FLAG_NO_SUGGESTIONS` 的普通编辑器可设 `allow_explicit_word_actions = true` 以保留 AI 预测与显式词条操作。
- 策略存在 session 内部，跨 reload 重建存活。

平台检测来源：

| 平台 | 检测来源 | 命中规则 |
| --- | --- | --- |
| Linux IBus | `ContentType` 属性 `(uu)` | `purpose == PASSWORD(8) \|\| PIN(9) \|\| (hints & PRIVATE(1<<11)) != 0` |
| Linux Wayland v2 | `zwp_input_method_v2.content_type`（text-input-v3 编号） | purpose password=8 / pin=9；hint hidden_text=0x40 / sensitive_data=0x80 |
| Linux KDE v1 | `zwp_input_method_context_v1.content_type`（text-input-v1 编号） | purpose password=8；hint 0x40 / 0x80 / 0xc0 |
| Linux XIM | 无 | XIM 协议不表达输入用途，属协议能力缺口 |
| Windows | `GUID_COMPARTMENT_KEYBOARD_DISABLED`、`GUID_COMPARTMENT_EMPTYCONTEXT`、`GUID_PROP_INPUTSCOPE`（密码/PIN/private）及原生 RichEdit 密码状态 | 密码、PIN、禁用或空上下文直通；`IS_PRIVATE` 使用 `InputContextPolicy::private()` 与无学习路径；Word/RichEdit 对有效选区返回 `E_FAIL` 记为 `Unavailable` 并限流重试，不降级已确认的受限/隐私策略 |
| macOS | 系统 secure input | IMK 自动切走 |
| Android | `inputType` 四个 password 变体 | `sensitive()` 直通 |
| Android | `IME_FLAG_NO_PERSONALIZED_LEARNING` / `TYPE_TEXT_FLAG_NO_SUGGESTIONS` | 置 `learning = false` 并保留组字；前者为隐私上下文，后者允许显式词条操作与 AI 预测 |
| iOS | `isSecureTextEntry`；数字键盘类型（`numberPad`/`decimalPad`/`phonePad`/`asciiCapableNumberPad`） | `isSecureTextEntry` 直通；数字类型切数字层直通。`.asciiCapable` 等展示提示不旁路中文组字 |

平台切入敏感上下文时必须立即清理候选与 preedit UI，并在按键入口优先检查 `input_policy().composing`。剪贴板服务另需尊重 Android `ClipDescription.EXTRA_IS_SENSITIVE` 与 iOS `hasFullAccess` / 元数据探测。

移动端剪贴板媒体由平台层管理，不进入 Rust 状态模型：Android 最多 50 项（AES/GCM 加密存于私有 `filesDir/clipboard-history/`）、iOS 最多 8 项（存于 App Group `keytao/clipboard/`），两端均限单项 8 MiB、总计 48 MiB，按捕获时间淘汰并删文件；缩略图最长边 176 px（超过 2000 万像素显示占位符，视频/文件不解码），媒体行高为普通行的 2 倍。日志 `ui/clipboard_media` 仅允许项数与字节数，不得记录名称、MIME、尺寸或内容。

## 输入习惯

本地下一词习惯学习由 `crates/keytao-core/src/input_habits.rs` 实现，跨五端共享：

- **存储与开关**：追加式日志存在 `<root>/.keytao-input-habits`（跨进程锁 `.keytao-input-habits.lock`），开关为 `keytao-ime.json` 的 `inputHabits.enabled`（默认 `true`）。严禁在任何日志中输出词条文本。
- **热路径零阻塞**：按键路径只更新内存队列并做内存查表，落盘由后台线程合并执行（停顿 `3 s` 触发，最长 `30 s` 强制刷盘）。
- **隐私与过滤**：在 `!policy.learning`（密码/隐私上下文）与英文模式下停用；句读标点或退格删除打断学习链；自动拒绝控制/不可见字符、纯标点/空白、纯数字及分隔符、跨词拼接含连续 4 位及以上数字、邮箱与 URL/域名。
- **容量与过期**：单键最长 24 字符、候选值最长 16 字符、最多返回 5 条建议、180 天自动过期、遗忘标记上限 5,000 条；词对上限默认 20,000（iOS 为 4,000）。
- **展示与同步**：移动端随提交同步附带习惯建议，桌面端延迟 `400 ms` 显示；支持单条遗忘（`forget_habit_suggestion`）及与云端记忆的确定性合并（`merge_habit_snapshots`，同键取最大计数与时间戳，遗忘时间戳 `>=` 活跃时间戳时遗忘优先）。

## 输入记忆

输入记忆统一管理本地输入习惯与 Rime 学习词条（`*.userdb`），负责本地统计、清空、提醒与可选云同步（`crates/keytao-core/src/memory_mailbox.rs`、`crates/keytao-core/src/memory_notice.rs`、`crates/keytao-app-core/src/input_memory/`）。

- **隐私底线**：任何日志、错误消息或诊断导出均不得包含词条正文、编码或文档内容。
- **App 与 IME 邮箱协议**：双方通过权限为 `0700`/`0600` 的 `<root>/.keytao-memory/` 目录交换数据，避免争抢 LevelDB `LOCK`：
  - `on`：开启标记（关闭前先清空所有 `snapshot/` 与 `in/`）。
  - `clear` / `clear-pending`：清空令牌（App 写入，IME 离线清库后移除）。
  - `<runtime_key>/snapshot/`：IME 在空闲时写入的 `*.userdb` 完整副本与 `.meta`，App 只读。
  - `<runtime_key>/in/NNNN.userdb.txt`：App 写入的增量导入分片（每片最多 250 条），IME 导入后删除；同一分片失败 3 次移入 `<runtime_key>/failed/`。
  - 读写 `*.userdb` 前用非破坏性探测（Unix `F_GETLK`）确认无其他进程持锁。
- **未登录备份提醒**：App 与移动端键盘共享 `<root>/.keytao-memory-notice.json`（短时持有 `.keytao-memory-notice.lock`，函数返回前释放以避免 iOS `0xdead10cc`）。本地习惯与词条总数达到 `500`、`2,000`、`5,000` 及之后每 `10,000` 阶梯时提醒一次；已登录、功能关闭、文件损坏或目录只读（如 iOS 未开完全访问）时静默跳过。

## 预测行

预测行在 `crates/keytao-core/src/prediction.rs` 与 `runtime/session/prediction.rs` 中统一编排本地习惯与云端 AI 预测：

- **配置**：保存在 `keytao-ime.json` 的 `cloudPrediction` 对象中，包含 `enabled`（默认 `false`）、`composing`（默认 `true`）、`trigger`（`auto` | `space`）、`delayMs`（默认 `650`，上限 `2000`）、`digitSelect`（默认 `false`）、`contextChars`（默认 `48`，范围 `4..=64`）。
- **异步与取消**：`PredictionProvider` 在独立 `keytao-prediction` 后台线程执行，绝不持有 Rime 锁；新输入、清上下文或更换 provider 立即通过 `PredictionCancel` 取消在途请求。触发延迟按输入节奏（`Paused`/`Steady`/`Fast`）动态防抖。
- **两类展示**：
  - **组字期补全**：AI 候选（最多 3 条）追加到第 0 页末尾，`ImeState.cloud_start` 标明起始下标，`cloud_focused` 标明焦点是否位于云候选区。
  - **提交后预测行**：合并本地习惯与 AI 建议（最多 8 条），设 `prediction = true` 与 `prediction_source`（`habit` | `ai` | `mixed`）。用户开始交互（触摸/滚动）时平台调 `mark_prediction_in_use()`，锁定当前可见列表防止迟到响应重排。
- **行内纠错与隐私**：纠错项携带 `delete_before`/`replace`/`commit_text` 元数据，前端可按需过滤（`retain_inline_corrections`/`clear_inline_corrections`）。当 `!policy.allows_ai_prediction()` 时完全禁用预测与统计；采纳统计（`InputMetricsDelta`）仅含非负整数计数，不含任何文本。

## 手写输入

移动端离线手写识别与交互状态机由 `crates/keytao-handwriting/` 实现，不依赖 librime，分别通过 `crates/keytao-core-ffi/src/handwriting.rs`（iOS C FFI）与 `crates/keytao-app-core/src/android_jni/mod.rs`（Android JNI）暴露：

- **模型分发**：基于 PP-OCRv6 + `rten`，按首次使用按需从 KeyTao CDN 下载并校验精确文件大小与 SHA-256。Android 使用 `handwriting-small`（`ppocrv6-small.kthw`，18,708 字，存于 `<app_data_dir>/no_backup/handwriting-models/`）；iOS 使用 `handwriting-tiny`（`ppocrv6-tiny.kthw`，6,904 字，存于 `<AppGroup>/handwriting-models/`）。模型懒加载，`unload()` 非阻塞回收内存。
- **状态机契约（`Session`）**：纯确定性状态机（`Idle` / `Writing` / `Composing` / `Replaceable`），通过进程级单调 `generation` 令牌丢弃过期识别结果：
  - **自动上屏停顿**：高置信结果（首候选分数 `>= 0.85` 且与次候选差 `>= 0.25`）等待 `500 ms`，不确定结果等待 `700 ms`（扣除已消耗识别耗时）。
  - **上屏后可替换**：自动上屏后候选保留，点选其他候选替换已提交字，直至光标移动、按下其他键或开始新笔画（`invalidate_replace`）。
  - **退格与功能键**：有笔画时退格撤销最后一笔并重识别，无笔画时透传删字；空格/标点/回车先提交当前首选，若识别尚在进行或手指未抬起则返回 `effect: "wait"`（最长安全等待 `2,000 ms`），结束后通过 `flushPendingKeys: true` 按 FIFO 顺序重放缓冲按键。

## 数据目录与部署

控制根目录（`<root>`）由 `keytao_core::default_user_data_dir()` 或平台容器解析：

| 平台 | 控制根目录 `<root>` |
| --- | --- |
| macOS | `~/Library/keytao` |
| Linux | `$XDG_DATA_HOME/keytao`（默认 `~/.local/share/keytao`） |
| Windows | `%APPDATA%/keytao` |
| Android | 共享存储 `Environment.getExternalStorageDirectory()/keytao`（通常 `/sdcard/keytao`）；App、`:ime` 与 `:rime_deployer` 解析同一路径，无私有回退；仅缓存成功结果，输入视图显示期间最多重试 30 次 |
| iOS | App Group 容器下的 KeyTao 用户目录，主 App 与键盘扩展共享 |

### 方案包隔离契约

全部平台统一使用按包隔离目录布局（`crates/keytao-core/src/runtime_dirs.rs`、`crates/keytao-core/src/isolated_deploy.rs`）：

- **包私有目录**：只读源文件存放在 `<data>/scheme-packages/{cloud|local|addons}/<key>/files/`（内置方案为 `builtin/<key>`，指向捆绑 `rime-data`）。每个包拥有独立的 Rime 运行目录 `<root>/runtime/<key>/`（存放该包的 `*.custom.yaml`、`rime.lua`、`user.yaml`、独立 `*.userdb` 及 Lua 运行时状态）与独立编译目录 `<root>/runtime/<key>/build/`（Windows 活动包使用 `.keytao-build-current` 指向的版本化 `.keytao-build-*` 目录）。`RuntimeDirs::resolve()` 在引擎内部从控制根解析出四组 librime 路径，各前端继续只传递控制根：`shared_data_dir` 指向包的 `files/`（`builtin/*` 指向捆绑 `rime-data`），`user_data_dir` 指向 `runtime/<key>/`（librime 查找源文件优先于 `shared_data_dir`，分包隔离可防跨包文件遮蔽），`staging_dir` 指向上述编译目录，`prebuilt_data_dir` 在包自带 `files/build` 时指向该目录否则指向 `runtime/<key>/prebuilt`，`log_dir` 固定在控制根。活动包源文件缺失时报错并记 `runtime_resolve_failed`，不回退平铺目录。物化单包运行目录时，仅从捆绑 `rime-data` 补入包内缺失的基础公共文件（`default.yaml`、`key_bindings.yaml`、`punctuation.yaml`、`symbols.yaml`、`essay.txt`、`opencc`）并记为 `generated`，不覆盖包内或用户文件；附加方案叠加的冲突检查以 `runtime/<key>/` 为根。
- **全局保留项**：`log_dir`、`theme.yaml`、`keyboard.yaml`、`keytao-ime.reload`、`keytao-ime.json`、`runtime-log.json`、`installation.yaml`、`sync/`、`keytao.user.dict.yaml`、`.keytao-input-habits`、`.keytao-memory/`、`models/`、`speech-models/`、`fonts/`、`key-sounds/`、`clipboard/` 等保留在控制根全局共享。
- **活动包切换**：`scheme-packages/active-manifest.json` 的 `active_package` 指向当前活动包。切换（`isolated_deploy::switch_package`）要求目标包构建（或 libjd 词库）已就绪，原子更新 `active-manifest.json` 后写入带包键的 reload stamp（`package:<key>:<nanos>`）；IME 收到后重建引擎并切到新包的 `RuntimeDirs`。因 librime 原生 `Switcher` 无法注入候选，F4 两级切换器的第一级包列表由 `keytao-core`（`switcher_model`）维护状态并输出标准 `ImeState` 候选供各前端统一渲染；选中包后切换活动包并进入该包的 `schema_list`。
- **缓存与失败隔离**：`isolated_deploy::deploy_packages()` 按活动包优先顺序逐包在私有暂存目录编译，对照 `.keytao-desktop-inputs.json` 回执跳过未变化包（iOS 始终全量部署），仅在编译、校验与回执均成功后切换构建目录。任一包失败保留其上一次可用 build（或 `previous-build`），不影响其他包的产物。部署子进程通过 `deploy_child` 的结构化进度消息上报分包进度（含 `package_key`、`package_name`、`index`、`total` 与 `step`，其中 `step` 为 `materialize` / `compile` / `validate` / `prune` / `skip` / `done` / `failed`）。

### 旧平铺目录自动迁移

- 新安装直接写入隔离标记 `runtime/.keytao-migration.json`（`version: 1`）。当 `RuntimeDirs::needs_migration()` 检测到旧平铺 Rime 文件且缺少当前标记时，App 启动、写操作前或桌面 IME 自部署通过文件锁（`runtime/.keytao-migration.lock`）运行 `package_migration::backup_and_reset_to_isolated()`。
- 迁移先恢复未完成的旧激活事务，写入 `version: 0` 进行中标记（固定目标备份目录以便中断续跑），按归属将旧平铺目录中的单包用户词库、自定义修改与 Lua 状态迁入对应 `runtime/<key>/`，再将其余旧平铺文件与旧方案仓整体移至 `<root>/migrations/<app_version>/`（早期版本生成的 `<root>/legacy-backup/<UTC timestamp>/` 仍由 `completed_backups()` 识别供清理页展示）。
- 用户配置的 `sync` 目录、`installation.yaml` 以及全部全局配置与资源目录**永远不被移动或修改**。
- 迁移在清空旧活动状态、写出新 `active-manifest.json` 与 `ReloadStamp::write()` 之后，才最后原子提交 `runtime/.keytao-migration.json`（`version: 1`），并仅在标记提交后清理备份中的 `build/` 与托管语法模型。标记提交前 IME 继续读取旧平铺目录；标记提交后 `ReloadStamp::signature_at()` 附加 `:migrated` 后缀确保前端重载。

### 共享数据与部署校验

共享基础数据目录由 `data_dirs::default_shared_data_dir()` 查找：优先环境变量（`KEYTAO_RIME_SHARED_DATA_DIR`、`RIME_SHARED_DATA_DIR`、`RIME_DATA_DIR`），其次 App/IME 随包 `rime-data`，最后回退到系统 Rime 目录。

状态判定分三层：源文件完整为“已安装”；对应 `build/<schema>.schema.yaml` 存在为“已部署”；系统组件与已部署方案均就绪才可输入。部署完成后 `keytao-core` 递归校验主 schema 与全部 `schema/dependencies` 的编译产物，并创建真实 session 选中目标 schema 核对状态，任一环节失败均判部署失败。

## 打包规范

桌面与移动发行包必须随包携带完整 runtime（`librime`、OpenCC 数据、Lua 等插件、基础 `rime-data`），使主 App 与系统 IME 使用一致能力集：

- **macOS**：`scripts/build-macos.sh --all-archs` 构建 universal、`arm64`、`x86_64` 三份 DMG/pkg，逐包通过 `verify-macos-pkg.sh` 与 `verify-macos-dmg.sh`；pkg 同时安装主 App 与 `/Library/Input Methods/KeyTao.app`。
- **Linux**：仅构建 deb 与 rpm（`packaging/linux/build-packages.sh`），同时包含主 App、系统 IME 与 `runtime/`。
- **Windows**：NSIS 安装包包含主 App、多架构 TSF runtime（x64/x86/ARM64X）、`keytao-windows-ime-server.exe` 与完整 `rime-data`，详见 [packaging/windows/README.md](../packaging/windows/README.md)。
- **Android**：`scripts/build-android-librime.sh` 按 `scripts/librime-versions.env` 的 `LIBRIME_VERSION` 使用 NDK `27.0.12077973`、API 24、`ANDROID_STL=c++_shared` 构建 `arm64-v8a`、`armeabi-v7a`、`x86_64`，合并 Lua、grammar、predict 与 levers，仅另打包 `libc++_shared.so`，并应用 `scripts/patches/librime-android.patch`。`scripts/android-librime-runtime.sh import-fcitx5-rime` 保留为回滚入口。

## Reload 规范

输入法通过控制根目录下的 reload stamp 感知 App 部署与切包：

```text
<root>/keytao-ime.reload      // keytao_core::RELOAD_STAMP_FILE_NAME
```

路径、写入与签名统一由 `keytao_core::ReloadStamp` 与 `ReloadStampGate` 实现（`crates/keytao-core/src/reload_stamp.rs`）：

| 用途 | Rust | C ABI | JNI |
| --- | --- | --- | --- |
| 路径 | `ReloadStamp::path(root)` / `default_path()` | `keytao_reload_stamp_path_at(root)` | `nativeReloadStampPath(root)` |
| 写入（仅 App / 切包调用） | `ReloadStamp::write(root)` / `write_package` / `write_schema` | — | — |
| 签名 | `ReloadStamp::current_signature(root)` / `signature_at(path)` | `keytao_loaded_reload_stamp_signature()` | `nativeReloadStampSignature(root)` |
| 变更检测 | `ReloadStampGate::pending()` / `commit(sig)` | `keytao_reload_if_stamp_changed()` | — |

签名格式为 `<len>:<mtime_nanos>:<fnv1a64 hex16>[:migrated]`。stamp 缺失不算 reload 请求；仅在 reload 成功后才提交签名，失败或加载期间新写入的请求不会丢失。监听文件事件的前端必须监听文件本身（文件不存在时暂监听目录并在出现后重建），因为原地重写不一定触发目录事件。

检测不得放在同步按键热路径上：

| 平台 | 检测方式 |
| --- | --- |
| Linux daemon | 独立线程通过 `inotify`（`watch_stamp_dir`）与按键唤醒驱动 `ReloadStampGate::pending()`，辅以 5 秒兜底，成功后 `commit()` |
| macOS | 后台队列 `DispatchSource` 监听 stamp，`activateServer` 异步兜底 |
| Windows | 默认 Pipe 模式由服务端监听 stamp，DLL 以 250 ms 缓存查询 `Generation` RPC；进程内回退按 250 ms 节流 stat 并在焦点回调失效缓存 |
| Android | `onStartInputView`、`FileObserver` 与节流 `onKeyDown` 触发，后台线程执行 |
| iOS | 非按键路径调用 `keytao_reload_if_stamp_changed()` |

reload 时平台必须清除旧 preedit 与候选 UI、触发 session 懒重建并刷新状态，不得在 UI renderer 或候选回调中执行 deploy。

## UI 和 `theme.yaml` 边界

主题系统由 `crates/keytao-theme` 提供，五平台共享语义、默认值、校验与 UI model，各自负责原生绘制：

| 文件 | 解析入口 | 产出 | 消费方 |
| --- | --- | --- | --- |
| `theme.yaml` | `resolve_theme_from_paths` / `ThemeResolver` | `ResolvedImeTheme`、`CandidatePanelModel`、`ModeHintModel` | 五平台候选窗与模式提示 |
| `keyboard.yaml` | `keytao_theme::mobile_layout::resolve_mobile_layout_from_paths` | `MobileLayout` | 仅 Android / iOS 软键盘 |

`ResolvedImeTheme` 及其 FFI JSON 不包含移动端 `keyboard` 字段。旧 `theme.yaml` 中的根级 `keyboard:` 段仍可被 `resolve_mobile_layout_from_paths` 兼容读取，但 `light:`/`dark:` 变体不能覆盖键盘布局。Android 与 iOS 主 App 会在 `keyboard.yaml` 缺失或为空时写入默认种子，并按 hash 刷新未编辑的默认布局（用户自定义 hash 保留）；iOS 键盘扩展只读共享配置，不写入种子。

`theme.yaml` v2 表达 `ui.colorScheme`（`auto`/`light`/`dark`）、`ui.accentColor`、`ui.embeddedComposition`、`light:`/`dark:` 变体、字体、面板间距/圆角/方向/阴影、颜色与模式提示参数。主题不控制 Rime 状态、选词逻辑、候选数/分页规则、按键转发或光标可信度。

## 日志与隐私

结构化运行日志由 `crates/keytao-core/src/runtime_log.rs` 提供，默认级别为 `info`，只记录诊断所需的长度、数量、布尔值与耗时：

- **任何级别（含 verbose）严禁记录 preedit、候选/提交文本、剪贴板内容、key/keysym/keycode 值、EditorInfo 文本、设备标识、序列号、账号或 IP**；超过 128 字符的字符串自动截断并标记 `_trunc`，用户主目录替换为 `<user>`。
- 日志位于用户私有目录（Unix `0700`/`0600`），不使用 `/tmp` 固定路径；有界队列批量写入，单文件超过 2 MB 轮转，每进程最多保留 3 个文件，不做 fsync；初始化或写入失败静默关闭，绝不影响输入法启动。
- `<root>/runtime-log.json` 独立保存开关与级别，写线程每 5 秒热加载；`enabled = false` 优先于环境变量。

| 平台 | 日志位置 |
| --- | --- |
| Linux | `$XDG_STATE_HOME/keytao/log/keytao-ime.log`（默认 `~/.local/state/keytao/log`） |
| macOS | `~/Library/keytao/log/keytao-<tag>.log`（`macos-ime` / `desktop-app`） |
| Windows | `%APPDATA%\keytao\log\keytao-windows-ime.log`、`keytao-windows-ime-server.log`、`keytao-desktop-app.log` |
| Android | `/sdcard/keytao/log/keytao-<tag>.log`（`android-ime` / `android-app` / `android-deploy`）；分享时导出 ZIP 到 `Download/KeyTao` 并清理本应用超过 7 天的导出 |
| iOS | App Group 容器 `keytao/log/keytao-ios-ime.log`，通过系统分享面板导出 |

## 平台接入清单

1. **数据目录**：确认 `default_user_data_dir()` 与共享数据查找顺序。
2. **初始化**：在后台或非同步回调线程创建 `ImeRuntime` / 调 `keytao_init()`。
3. **Session**：按输入上下文创建独立 `ImeRuntimeSession` 并在销毁时释放。
4. **Key map**：原生事件转 X11 keysym + Rime modifier mask；文本转 keysym 调 `keytao_text_to_keysym` / `nativeTextToKeysym`，返回 `0` 直接上屏。
5. **Bypass**：先放行平台系统/应用快捷键，再调 `should_bypass_empty_composition`；`ascii_mode` 不是 bypass 判据。
6. **Process**：按键走 `process_key_result()` / `process_keys_result()`，Enter 走 `process_enter()`。
7. **Apply state**：按固定顺序应用 `committed`、`preedit`、`cursor`/`sel_*`、`ascii_mode`、`candidates`；偏移量走官方换算函数。
8. **候选交互**：接入选词、高亮、翻页、清空/提交、方向键映射与鼠标/触控点选。
9. **模式切换**：实现 solo 修饰键释放，必要时接入 `set_english_mode` / `set_ascii_mode`。
10. **Reload**：接入 `ReloadStamp`（非按键热路径），reload 后主动清 UI。
11. **UI model**：先完成三项进程级注入，再消费 `CandidatePanelModel` / `ModeHintModel`。
12. **敏感上下文**：接入平台密码/隐私信号并调用 `set_input_policy`，命中时清 UI 且按键直通。
13. **习惯、记忆与预测**：接入 `sync_input_habits`、`mark_prediction_in_use`、预测行回调与（移动端）手写 `Session`。
14. **日志与测试**：按《日志与隐私》配置日志；在目标平台上编译运行回归测试（跨平台 `#[cfg(target_os = ...)]` 后端代码在非目标宿主机上不会编译执行）。

## 不变量

- 一个输入上下文一个 session。已登记偏离：Windows TSF（一线程一 session，见 [crates/keytao-windows-ime/IMPL.md](../crates/keytao-windows-ime/IMPL.md)）、Linux Wayland v2 与 KDE v1（进程级单 session，见 [crates/keytao-linux-ime/IMPL.md](../crates/keytao-linux-ime/IMPL.md)）。
- 平台层不得绕过 `keytao-core` 直接调用 librime。
- 传入通用层的按键必须是 X11 keysym + Rime modifier mask。
- `ImeState` 是提交、预编辑与候选显示的唯一来源。
- `committed` 必须先于新 `preedit` 应用，并在同一次协议提交中写回新 `preedit` 与 `cursor`。
- 任何模式下普通输入均先进引擎；系统与应用保留快捷键先由平台透传，空 composition 时不吞导航键。
- 结束组字只走 `commit_composition()` 或 `clear_composition()`，不伪造 Enter/Escape。
- 密码与隐私上下文禁止学习，密码上下文必须直通，均不得泄漏正文到词库、习惯、剪贴板历史或日志。
- FFI/JNI 返回 `null`/`false` 表示本次操作未发生，不是崩溃信号。
- UI/theme 不读写引擎状态。
- App 负责方案安装与部署；系统输入法负责按键热路径。
- reload 通过控制根目录的稳定信号触发，检测与执行均不在同步按键路径上。

## 文档维护规则

平台实现变化时同步维护三处文档：

1. 本文：跨平台契约、通用状态、统一规范与接入清单。
2. 平台 `IMPL.md`：平台具体协议、进程、目录、构建、限制与排查。
3. `README.md`：用户入口链接与平台概览。

若平台因系统限制偏离本文，必须在对应平台 `IMPL.md` 标明偏离原因、影响范围与收敛方式。
