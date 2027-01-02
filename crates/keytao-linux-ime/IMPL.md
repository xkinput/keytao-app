# Linux IME 实现说明

本文记录 `crates/keytao-linux-ime` 的协议契约、并发规则与已知踩坑，面向修改代码的开发者。概览与常用命令见 [README.md](README.md)，跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)，打包与依赖规范见 [packaging/linux/README.md](../../packaging/linux/README.md)。

## 进程入口与生命周期（`src/main.rs`）

1. **内部子命令**：在正常启动前优先分流 `--preview-candidates`、`--deploy` / `--reload`（含包结构迁移 `migrate_default_if_needed`）以及 `--deploy-librime-upgrade`（`src/upgrade_deploy.rs`）。
2. **日志**：`$XDG_STATE_HOME/keytao/log/keytao-ime.log`（默认 `~/.local/state/keytao/log`，目录权限 `0700`，按天轮转保留 3 天），启动时顺手清理历史上遗留在 `/tmp` 的日志；日志打不开时退回 stderr，不阻断启动。
3. **单实例**（非 KWin 私有 `WAYLAND_SOCKET` 进程）：
   - 先对 `$XDG_RUNTIME_DIR/keytao-ime.lock`（`--ibus-engine` 用 `keytao-ime-ibus.lock`）执行非阻塞 `flock`。
   - 非 `--ibus-engine` 进程再向 session D-Bus 申请 `org.xkinput.keytao.ime.Daemon`（`DoNotQueue`）；D-Bus 不可用时仅依靠 `flock`。
   - 已有实例在运行时打印提示并 **exit 0**，不会向旧进程发 `SIGTERM`。
4. **就绪与退出**（`src/frontend.rs`）：
   - 所有选中的后端均在独立线程运行；主线程在 `frontend::wait_for_frontends` 阻塞，维护 `$XDG_RUNTIME_DIR/keytao-ime.ready`（KWin 私有进程为 `keytao-ime-kwin.ready`），内容为 `<pid> <comma-separated-backends>`。
   - 首个后端连接的启动超时 `STARTUP_DEADLINE` 为 15 秒；`SIGTERM`/`SIGINT` 通过 `eventfd` 唤醒主循环退出并删除 ready 文件。
   - KWin 私有进程若后端全部退出，必须将 `SIGTERM` 恢复默认并 `raise(SIGTERM)` 退出，以触发 KWin 的 `QProcess::CrashExit` 重启机制且不生成 core dump；普通 `exit(1)` 不会触发恢复。
5. **引擎初始化与升级重部署**：
   - `CoreEngine::new().with_ime_host()` 挂载 `HttpPredictionProvider::for_desktop()` 后调用 `init_without_deploy()`；若返回 `LIBJD_DICTIONARY_MISSING`，切入直通模式（`reload_bus::set_engine_enabled(false)`）而非退出。
   - `upgrade_deploy::prepare()` 对比运行时 librime 版本与用户目录 `keytao-librime.version`（或需要包迁移）；版本变化且已有已部署方案时，在 reload watcher 就绪后拉起子进程 `--deploy-librime-upgrade` 重新部署并写 reload stamp（拉起前关闭继承的 `WAYLAND_SOCKET`），无方案时仅记录版本。
6. **热更新自重启**（`src/hot_update.rs`）：
   - 后台线程每 30 秒检查 `/proc/self/exe` 的 dev/inode/mtime 与 `(deleted)` 后缀；发现二进制已替换时先在事件门外探活 `--version`，确认无在途事件（`activity()` 计数为 0）且全部活跃 session 无组字后，普通进程 `exec` 新二进制，KWin 私有进程走 `SIGTERM` 交由 KWin 重建 socket。
7. **KDE Wayland 自动唤醒与清理**：
   - KDE 普通自启动进程会清理旧 `~/.config/plasma-workspace/env/keytao.sh`；在 KDE Wayland 且未显式指定 `--backend` 时，延迟 3 秒调用 `keytao_app_core::ime_status::linux::ensure_kde_wayland_virtual_keyboard()`，在未配置其他虚拟键盘时通过 `kwriteconfig6` / `kwriteconfig5 --notify` 启用 KeyTao。

## 后端选择

默认规则在 `BackendSelection::for_session()` 与 `main()`：

- 存在可解析的 `WAYLAND_SOCKET`：只运行 KDE `input-method-v1`。
- `XDG_CURRENT_DESKTOP` 含 `gnome` / `unity` / `budgie` / `pantheon` / `x-cinnamon`：`gnome_ibus_engine`，若有 `DISPLAY` 再加 `xim`。
- KDE 普通会话（非 `WAYLAND_SOCKET`）：`ibus` shim + `xim`，不抢占 KWin 原生 Wayland 槽位。
- 其他 Wayland + X11：`wayland`（input-method-v2）+ `xim` + `ibus`。
- 纯 Wayland：`wayland`；纯 X11：`xim` + `ibus`。

## 数据目录、重载与广播（`src/reload_bus.rs`）

- 用户数据目录来自 `keytao_core::default_user_data_dir()`（默认 `~/.local/share/keytao`）；共享数据目录来自 `keytao_core::default_shared_data_dir()`（优先环境变量与可执行文件旁的 `runtime/rime-data`，再回退 `XDG_DATA_DIRS`、Nix store 与 `/usr/share/rime-data`）。
- reload watcher 使用 `inotify`（`watch_stamp_dir`）监听用户目录，配合每次处理按键后的 `request_claim()` 唤醒与 5 秒兜底（`PACKAGE_SWITCH_PENDING` 时退避 500 ms）。同一循环消费 Lua 词条动作（`open_word_window`）、runtime 重部署请求（`run_redeploy_child`）及 `ReloadStampGate`（peek/commit 语义，仅在 `reload_without_deploy_changed()` 成功后推进签名）。
- 重载成功后调用 `reload_bus::notify()` 广播；`reload_bus` 同时承载后台云预测广播（`subscribe_prediction` / `subscribe_prediction_async`）、引擎启停标志（`engine_enabled`）以及托盘语音菜单点击请求（`$XDG_RUNTIME_DIR/keytao-voice/request`）。

| 后端 | 订阅方式 | reload 后动作 |
| --- | --- | --- |
| Wayland input-method-v2 | `eventfd`（`subscribe()`） | `clear_composition()` + 清客户端 preedit + 隐藏 popup |
| KDE input-method-v1 | `eventfd`（`subscribe()`） | `clear_composition()` + 清 context preedit + 清 Kimpanel + 隐藏 overlay |
| X11 XIM | `eventfd`（`subscribe()`） | 隐藏候选窗并递增 `reload_epoch`，避免后续 `SetICValues` 重画旧词库候选 |
| GNOME IBus engine / IBus shim | `tokio::sync::watch`（`subscribe_async()`） | `ibus_shared::watch_reload` 异步清理 preedit、lookup table 与 overlay |
| Tray (`src/tray.rs`) | `tokio::sync::watch`（`subscribe_async()`） | 刷新 AI / 语音快捷键菜单标签 |

## 统一按键与状态契约

遵循 [docs/ime-common-layer.md](../../docs/ime-common-layer.md)，Linux 侧额外约定：

- Shift 自身按下不切模式，release 才送核心；`engine::shift_key_modifiers()` 仅对 solo Shift 剥离自身 Shift 位，Ctrl/Alt/Super+Shift 保留全部修饰位（避免先按住 Ctrl 再切焦点时把 Ctrl+Shift 误判为 solo Shift）。
- `accepted=false` 时仍须先发布完整 `ImeState` 再转发按键，防止切模式或顶功产生的 `committed` 丢失。
- `ImeState::cursor` 为 Unicode 标量偏移：IBus 直接用 `engine::ibus_cursor_pos()` 收敛，Wayland text-input（v1/v2）需转成 UTF-8 字节偏移（`preedit_cursor_bytes()`）。
- 候选词条右键/快捷菜单由 `engine::WordMenu` 统一封装：字典词条提供修改/插入/置顶/隐藏（经 `keytao-app keytao://ime/quick-add`），习惯联想词提供忘记。
- Wayland 键盘被 grab 后 compositor 不再替被消费的按键做重复；两 Wayland 后端按 `repeat_info` 自行重放被消费且 `xkb_keymap_key_repeats` 为真的键。

## 敏感输入上下文

三套协议的 content-type 常量表互不相同，**绝不能互相复用**，命中时统一调用 `ImeSession::set_input_policy(InputContextPolicy::sensitive())` 并清 UI：

| 后端 | 来源 | 敏感判据 |
| --- | --- | --- |
| GNOME IBus engine / IBus shim | `ContentType` 属性（兼容旧 `SetContentType` 方法） | `engine::ibus_content_type_policy()`：purpose `PASSWORD=8` / `PIN=9`，或 hints 含 `PRIVATE=1<<11` |
| Wayland input-method-v2 | `content_type` 事件（双缓冲，`done` 时应用） | `wayland_backend::content_type_policy()`：**text-input-v3** purpose `8`/`9`，或 hint 含 `0x40`/`0x80` |
| KDE input-method-v1 | `zwp_input_method_context_v1.content_type` | `wayland_backend_kde::content_type_policy()`：**text-input-v1** purpose `PASSWORD=8`（v1 无 PIN，`9` 为 date），hint 含 `0x40`/`0x80`/`0xc0` |
| X11 XIM | 协议无 content-type | 无法检测，依赖客户端自行在密码框禁用 IC |

## 各后端协议契约与踩坑

### Wayland input-method-v2（`src/wayland_backend.rs`、`src/wayland_common.rs`、`src/surrounding.rs`）

- 协议：`zwp_input_method_manager_v2`、`zwp_input_method_v2`、`zwp_input_method_keyboard_grab_v2`、`zwp_input_popup_surface_v2`、`zwp_virtual_keyboard_v1`、`wl_shm`，缩放使用 `wp_fractional_scale_v1`、`wp_viewporter`、`zxdg_output_v1`（见 `wayland_common.rs` + `panel_scale.rs`，范围 `[0.5, 8.0]`）。
- 未消费物理键优先经 virtual keyboard 转发（含 `NoSymbol` 原键）；无 virtual keyboard 时普通字符退回 `commit_string`，删除退回 `delete_surrounding_text`（参数为 UTF-8 字节数），且仅在 `surrounding.rs` 校验本轮 fresh 快照光标与 anchor 重合且边界合法后执行单次删除，发一次即失效，不乐观预测。
- `Deactivate` 有 180 ms debounce（立即清纠错态）；debounce 到期失焦时必须显式发 `zwp_input_method_keyboard_grab_v2.release()`（`Drop` 不会代发，漏发会在合成器堆积 grab）。debounce 内重新 `activate` 时重发当前 preedit 以与 compositor 对齐。
- 出现新候选时取消旧模式提示的超时任务，避免空状态隐藏新候选。
- compositor 返回 `Unavailable` 时仅退出 Wayland 线程，不停止 XIM/IBus fallback。

### KDE / KWin Wayland（`src/wayland_backend_kde.rs`、`src/kimpanel.rs`）

- 仅在 KWin 私有 `WAYLAND_SOCKET` 下运行；未消费按键通过 `context.key(serial, time, evdev_key, state)` 转发，**`serial` 必须用 `last_key_serial`**（不可用 `commit_state` 的 serial），且只转发 `forwarded_keys` 中按下时放行的键的 release。
- `preedit_string` 第三个参数（reset/失焦时的替换提交文本）传当前 preedit 本身；本进程 deactivate 时仅清理本地状态而不主动 `commit_string`，避免与 KWin 重复提交。
- **对象生命周期陷阱**：KWin 发送 `deactivate` 后立即销毁服务端 context 与 keyboard。本进程必须立刻清理状态并只通过 `Backend::destroy_object()` 销毁本地 proxy，**严禁**向已删除对象发 `keyboard.release()` 或 `context.destroy()`，也不能像 v2 那样延迟 180 ms 清理（否则触发 `invalid object`）。事件循环中同时到来的 deactivate 必须先于 reload 处理。
- `grab_keyboard` 拿到的是 v1 `wl_keyboard`（无 `repeat_info`），版本 `< 4` 时兜底使用 `delay=600 ms`、`rate=25/s`。
- 候选同时推送 SHM overlay（显示候选时接收点选，仅显示模式提示时设空 input region 穿透）与 Kimpanel（`UiCapabilities::system_lookup_table()`，并经 `pending_kimpanel_mode` 在事件循环更新中英属性）。

### 两个 Wayland 后端的已知偏离

1. **进程级单 session**：`wayland_backend.rs` 与 `wayland_backend_kde.rs` 均只在 `run()` 中建一个 `ImeSession`（两个 input-method 协议都不提供稳定区分应用的上下文标识）。结果是 `ascii_mode` 跨应用共享；`activate` 会重置 `InputContextPolicy`，密码框策略不会泄漏。
2. **KDE Kimpanel 光标位置**：`input-method-unstable-v1` 无光标矩形事件，KDE 路径不发 Kimpanel `UpdateSpotLocation` / `impanel2.SetSpotRect`；主候选 UI 为 KWin 自动定位的 SHM overlay。

### GNOME IBus Engine 与 IBus D-Bus Shim（`src/gnome_ibus_engine.rs`、`src/ibus_backend.rs`、`src/ibus_shared.rs`）

- 共享状态机在 `src/ibus_shared.rs`：`process_key_event`、`ContentTypeState`、`ModeIndicator`、候选点击/翻页/导航动作、异步 `watch_reload` / `watch_prediction` 以及 `UiCapabilities::system_lookup_table()`。
- **zbus 4.4.0 串行分发陷阱**：当前锁定的 `zbus 4.4.0` 宏对显式 `spawn` 参数取反，生产接口（`IBus.Engine`、`IBus.InputContext`、`IBus.Service`）必须标 `spawn = true` 以保证按键/焦点/reset/Destroy 串行执行；`ibus_shared.rs` 的 `org.keytao.DispatchContract` 测试锁死该行为以防升级回退。
- **GNOME IBus engine**：
  - 必须连接 `ibus-daemon` 自己的总线（优先 `IBUS_ADDRESS`，其次 `~/.config/ibus/bus/*` 且跳过 `IBUS_DAEMON_PID` 为自身的地址文件，最后回退 session bus）。
  - 总线名 `org.freedesktop.IBus.KeyTao` 与对象路径 `/org/freedesktop/IBus/Factory` 必须与 `keytao.xml` 一致（安装到 `/usr/share/ibus/component/keytao.xml`）。
  - `org.freedesktop.IBus.Engine.UpdatePreeditText` 签名是 **4 参数** `(v u b u)`（第 4 参固定发 `CLEAR=0`），区别于 `InputContext` 的 3 参数签名。
  - 启动时探测 `org.freedesktop.IBus.Panel`：存在系统面板时只发 lookup table 不启自绘 overlay（`KEYTAO_IME_FORCE_OVERLAY=1` 可强制自绘）。
- **IBus D-Bus shim**：
  - 申请 `org.freedesktop.IBus` 与 `org.kde.kimpanel.inputmethod`，写 `~/.config/ibus/bus/*` 供 Chromium/CEF/Electron 发现。
  - 每个 `CreateInputContext` 创建独立 `ImeSession` 并在同路径暴露 `org.freedesktop.IBus.Service`（释放上下文依赖 `Service.Destroy`，否则会泄漏 D-Bus 对象与 session）。
  - 提交前先发空 `UpdatePreeditText`，避免 Chromium/CEF 残留 preedit；`SetCursorLocation` 驱动 Kimpanel `UpdateSpotLocation` 与 X11 overlay 定位。

### X11 XIM（`src/x11_backend.rs`）

- 注册 `@im=keytao`；`DISPLAY` 暂不可连时（如 XWayland 懒启动）每秒重试。
- `keysym_at_level()` 在 shifted slot 为 `NoSymbol`（0）时必须回退到 unshifted slot，否则带 `ShiftMask` 的 Shift 抬起解析成 `NoSymbol`，solo Shift 中英切换失效。
- 首选 `PREEDIT_POSITION | STATUS_NOTHING`（over-the-spot），**刻意不提供** `PREEDIT_CALLBACKS`（会导致 Electron/Chromium X11 预编辑卡死）。预编辑与候选同画在 XCB override-redirect 窗中，按 `preedit_spot()` + `SetICValues` 定位；`filter_events` 同时监听 `KeyPress | KeyRelease` 以支持 solo Shift 与模式提示。
- 主循环先 drain XCB 缓冲事件，再 `poll()` X11 socket 与 reload/prediction `eventfd`。

## 主题渲染、语音、AI 与托盘

- **渲染**（`src/panel.rs`）：FreeType + tiny-skia 渲染 BGRA buffer，经 `ThemeResolver` 加载内置默认主题与 `~/.local/share/keytao/theme.yaml`（`KEYTAO_IME_THEME_PATH` 可覆盖）。支持环境变量 `KEYTAO_IME_FONT`、`KEYTAO_IME_SYMBOL_FONT`、`KEYTAO_IME_PANEL_SCALE`、`GDK_SCALE`、`QT_SCALE_FACTOR`、`QT_SCREEN_SCALE_FACTORS` 及 X11 `Xft.dpi`。
- **语音输入**（`src/voice.rs`、`src/voice_wiring.rs`、`src/voice_painter.rs`、`src/session_watch.rs`）：进程级懒初始化单一 `keytao_voice::Dictation`，调用同目录 `keytao-voice` 辅助程序，支持离线 `SenseVoice` 与 `TinyASR`。无修饰键 `Esc` 取消，识别结果在组字未结束或宿主拒收时最多等待 `PENDING_TEXT_TIMEOUT`（10 秒）。`session_watch.rs` 仅在听写期间连接 `org.freedesktop.login1` 与 `org.freedesktop.ScreenSaver` / `org.gnome.ScreenSaver`，在休眠、锁屏或会话失活时取消听写（不发 D-Bus 信号的独立 X11 锁屏依赖静音超时）。
- **AI 快捷键与托盘**（`src/ai_actions.rs`、`src/ai_key_tracker.rs`、`src/tray.rs`）：AI 动作通过 `keytao-app keytao://ime/ai-assistant...` 拉起主 App，`SwallowedAiKeys` 追踪被吞掉的物理键释放。`tray.rs` 使用 `ksni`（`assume_sni_available(true)`）提供 AI 润色/翻译、边输边译、边输边润色、语音输入、打开 KeyTao 与退出菜单。

## App 对接点

`crates/keytao-app-bridge/src/api/core.rs` 与 `crates/keytao-app-core/src/ime_status/linux.rs`：

- `linux_ime_status()`：返回 `kde_session`、`kde_configured`、`running`（校验 ready 文件与 `/proc/<pid>/exe`）、`managed_pid`、`command`、`kde_native_processes`、`fallback_processes`、`message`。
- `linux_start_ime()`：调用 `launch_keytao_ime(core, host, false)`，清理旧 KDE `~/.config/autostart/keytao-ime.desktop`、按需执行 `ensure_kde_wayland_virtual_keyboard()`、并在后台守护进程未运行或可执行文件 inode 已替换时拉起 `keytao-ime`。进程生命周期独立于 App，退出 App 不停止 daemon。
- `set_input_engine_enabled(enabled)`：写 `engine_choice`，由 reload watcher 同步到 `reload_bus::set_engine_enabled()`。

## 测试与排查

`src/main.rs` 中平台后端带 `#[cfg(target_os = "linux")]`，非 Linux 宿主机运行 `cargo test -p keytao-linux-ime` 仅编译纯逻辑模块（`panel_hit`、`panel_scale`、`surrounding`、`hot_update`、`ai_key_tracker`、`session_watch`、`voice` 等），不会编译协议后端。改动后端后必须在 Linux 环境或 Linux builder 容器中执行：

```bash
cargo test -p keytao-linux-ime
```

KDE 协议路径在 `src/wayland_backend_kde_protocol_tests.rs` 有基于隔离 Unix socket 的真实 dispatch 回归测试（停用清理、对象替换、旧键盘事件、焦点切换、断线与周边文本边界校验）。

排查入口：

- 日志：`$XDG_STATE_HOME/keytao/log/keytao-ime.log`（默认 `info`，详细日志用 `RUST_LOG=keytao_ime=trace`，`debug`/`trace` 仅记录事件类型、修饰位、字符数与候选数，任何级别均不输出提交文本、preedit 或按键值）；主 App `read_debug_logs` 聚合读取。
- 就绪与进程：`cat "$XDG_RUNTIME_DIR"/keytao-ime*.ready`、`pgrep -af keytao-ime`。
- IBus：`/usr/share/ibus/component/keytao.xml`、`ibus list-engine | grep keytao`、`~/.config/ibus/bus/*`。
- 重载通知：`~/.local/share/keytao/keytao-ime.reload`。
