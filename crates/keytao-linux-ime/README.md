# keytao-linux-ime

`keytao-linux-ime` 是 KeyTao 的 Linux 系统输入法守护进程 `keytao-ime`。它不依赖 Fcitx5，直接接入 Wayland input-method-v2、KDE input-method-v1、GNOME IBus engine、IBus D-Bus 兼容层和 X11 XIM，通过 `keytao-core` 使用 librime 与 `libjd-engine`，并配合同目录 `keytao-voice` 提供离线语音输入。

跨平台通用契约见 [输入法通用层实现规范](../../docs/ime-common-layer.md)，协议契约与排障细节见 [IMPL.md](IMPL.md)，打包结构见 [packaging/linux/README.md](../../packaging/linux/README.md)，用户安装步骤见 [docs/linux-install.md](../../docs/linux-install.md)。

## 整体流程

入口在 `src/main.rs`：

1. 处理内部子命令（`--deploy`、`--reload`、`--preview-candidates`、`--deploy-librime-upgrade`）以及 `--version`、`--ibus-engine`、`--backend=wayland,xim,ibus` 等参数。
2. 初始化滚动日志 `$XDG_STATE_HOME/keytao/log/keytao-ime.log`（默认 `~/.local/state/keytao/log/keytao-ime.log`，权限 `0700`，保留 3 天）。
3. 非 KWin 私有进程时，通过 `$XDG_RUNTIME_DIR/keytao-ime*.lock`（`flock`）与 D-Bus 名称 `org.xkinput.keytao.ime.Daemon` 做单实例检查；已有实例运行时提示并退出。
4. 启动热更新监控（`hot_update.rs`），初始化 `CoreEngine`（`keytao_core::ImeRuntime`）并调用 `init_without_deploy()`，挂载桌面云预测提供者。
5. 启动 `inotify` 驱动的 reload watcher 监听 `~/.local/share/keytao/keytao-ime.reload`、Lua 词条请求与重部署请求；若检测到 librime 升级且存在已部署方案，在独立子进程执行 `--deploy-librime-upgrade`。
6. 根据 `WAYLAND_SOCKET`、`WAYLAND_DISPLAY`、`DISPLAY`、`XDG_CURRENT_DESKTOP` 选择后端，所有后端各自在线程中运行，主线程通过 `frontend::wait_for_frontends` 维护 `$XDG_RUNTIME_DIR/keytao-ime*.ready` 就绪文件并处理终止信号。
7. 非 KWin 私有进程同时启动系统托盘（`tray.rs`）；KDE Wayland 普通自启动进程会延迟 3 秒检查并按需自动启用 KWin 虚拟键盘（不覆盖已配置的其他输入法）。

## 架构简图

```mermaid
flowchart TD
    App["Flutter 主 App<br/>crates/keytao-app-bridge/src/api/core.rs"]
    Stamp["reload stamp<br/>~/.local/share/keytao/keytao-ime.reload"]
    Main["入口<br/>src/main.rs"]
    ReloadBus["reload_bus.rs<br/>eventfd / tokio watch"]
    Core["通用层 keytao-core<br/>ImeRuntime / librime / libjd-engine"]
    Panel["PanelRenderer / VoicePainter<br/>src/panel.rs / voice_painter.rs"]
    Voice["VoiceController<br/>src/voice.rs -> keytao-voice"]

    App -->|"安装方案 + deploy"| Core
    App -->|"部署后写入"| Stamp
    Stamp -->|"inotify 触发 reload"| Main
    Main -->|"reload / 预测通知"| ReloadBus
    Main --> Core

    subgraph Backends["Linux 平台后端"]
        Wayland["Wayland input-method-v2<br/>src/wayland_backend.rs"]
        KDE["KDE input-method-v1<br/>src/wayland_backend_kde.rs"]
        Gnome["GNOME IBus engine<br/>src/gnome_ibus_engine.rs"]
        IBus["IBus D-Bus shim<br/>src/ibus_backend.rs"]
        XIM["X11 XIM<br/>src/x11_backend.rs"]
    end

    Main --> Wayland & KDE & Gnome & IBus & XIM
    ReloadBus --> Wayland & KDE & Gnome & IBus & XIM
    Wayland & KDE & Gnome & IBus & XIM <-->|"X11 keysym + modifiers / ImeState"| Core
    Wayland & KDE & IBus & XIM --> Panel
    Wayland & KDE & Gnome & IBus & XIM --> Voice
```

## 模块概览

| 模块 | 文件 | 职责 |
| --- | --- | --- |
| 入口与生命周期 | `src/main.rs`、`src/frontend.rs`、`src/hot_update.rs`、`src/upgrade_deploy.rs`、`src/reload_bus.rs` | 参数解析、单实例锁、就绪发布、升级自重启、librime 升级子进程部署、重载与预测广播 |
| Wayland v2 | `src/wayland_backend.rs`、`src/wayland_common.rs`、`src/surrounding.rs` | wlroots / 非 KDE Wayland，`input-method-v2` 抓键、虚拟键盘转发、SHM 候选弹窗与周边文本纠错 |
| KDE Wayland | `src/wayland_backend_kde.rs`、`src/kimpanel.rs` | KWin 私有 `WAYLAND_SOCKET` 启动的 `input-method-v1`、overlay 候选窗与 Kimpanel/impanel2 |
| IBus 双前端 | `src/gnome_ibus_engine.rs`、`src/ibus_backend.rs`、`src/ibus_shared.rs` | GNOME 系统 IBus engine 与非 GNOME IBus D-Bus 兼容层（共享按键状态机、content-type 与异步重载） |
| X11 XIM | `src/x11_backend.rs` | `@im=keytao` XIM 服务与 XCB override-redirect 候选窗 |
| 渲染与缩放 | `src/panel.rs`、`src/panel_scale.rs`、`src/panel_hit.rs` | `keytao-theme` 加载、FreeType + tiny-skia BGRA 像素渲染与分数缩放 |
| AI、语音与托盘 | `src/voice.rs`、`src/voice_wiring.rs`、`src/voice_painter.rs`、`src/session_watch.rs`、`src/ai_actions.rs`、`src/ai_key_tracker.rs`、`src/tray.rs` | `keytao-voice` 离线听写（SenseVoice / TinyASR）、休眠锁屏取消、AI 快捷键拉起主 App、StatusNotifierItem 托盘菜单 |

## 运行与排查

```sh
keytao-ime --version
keytao-ime --backend=wayland,xim,ibus
pgrep -af keytao-ime
tail -f "${XDG_STATE_HOME:-$HOME/.local/state}/keytao/log/keytao-ime.log"
```

在 KDE Wayland 上，发行包安装的 `/usr/share/applications/keytao-wayland-launcher.desktop` 供 KWin 拉起私有 Wayland 进程，普通自启动进程负责 XIM/IBus 兼容路径；两者同时运行属于正常状态。打包构建与依赖细节见 [packaging/linux/README.md](../../packaging/linux/README.md)。
