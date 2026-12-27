# keytao-linux-ime

`keytao-linux-ime` 是 KeyTao 的 Linux 系统输入法 daemon。它不依赖 Fcitx5 进程，自己接入 Wayland、KDE、GNOME IBus、X11 XIM 和 IBus 兼容 D-Bus 路径。

跨平台通用契约先看 [输入法通用层实现规范](../../docs/ime-common-layer.md)，完整 Linux 实现细节看 [IMPL.md](IMPL.md)。

## 当前实现逻辑

Linux 入口是 `src/main.rs`：

1. 解析 `--backend=wayland,xim,ibus`、`--ibus-engine`、`--version` 等参数。
2. 初始化 `$XDG_STATE_HOME/keytao/log/keytao-ime.log` 滚动日志（默认 `~/.local/state/keytao/log/keytao-ime.log`）。
3. 创建 `CoreEngine`，也就是 `keytao_core::ImeRuntime` 的 Linux 侧别名，调用 `engine.init_without_deploy()` 初始化 librime。
4. 启动 reload watcher，监听 `~/.local/share/keytao/keytao-ime.reload`。运行版本与用户目录记录不同时，已有部署交给同一 binary 的独立子进程重新部署；成功后写版本并触发重载，无方案时只记录版本。
5. 根据 `WAYLAND_SOCKET`、`WAYLAND_DISPLAY`、`DISPLAY`、`XDG_CURRENT_DESKTOP` 选择后端。
6. 为每个输入上下文创建独立 `ImeSession`，把平台按键转成 X11 keysym + Rime modifier mask。
7. 调用通用层 `process_key_result()`，再把 `ImeState` 映射回平台提交、preedit 和候选 UI。

## 通用层与 librime 位置

- Linux 平台编排：`crates/keytao-linux-ime/src/main.rs`
- Linux runtime alias：`crates/keytao-linux-ime/src/engine.rs`
- 通用 librime runtime/wrapper：`crates/keytao-core/src/runtime/` / `crates/keytao-core/src/rime/`
- `ImeState` / `Candidate` / `KeyProcessResult`：`crates/keytao-core/src/state.rs`
- librime 调用点：`keytao_core::deploy()` 里的 `setup()`、`initialize()`、`full_deploy_and_wait()`，以及 `Engine::process_key_result()` 里的 `session.process_key(KeyEvent::new(...))`
- 候选窗像素渲染：`crates/keytao-linux-ime/src/panel.rs`

Linux 后端只是系统协议 adapter：它们把 Wayland/XIM/IBus/KDE/GNOME 的事件统一成 X11 keysym + Rime modifier mask，再调用 `ImeSession`。真正的 librime deploy、session refresh 和 state extraction 都在 `keytao-core`。

## Mermaid 简图

```mermaid
flowchart TD
    App["Flutter App<br/>crates/keytao-app-bridge/src/api/core.rs"]
    Stamp["reload stamp<br/>~/.local/share/keytao/keytao-ime.reload"]
    Main["Linux daemon entry<br/>crates/keytao-linux-ime/src/main.rs"]
    CoreEngine["CoreEngine / ImeSession aliases<br/>crates/keytao-linux-ime/src/engine.rs"]
    Runtime["ImeRuntime / ImeRuntimeSession<br/>keytao-core"]
    Core["通用层 keytao-core<br/>crates/keytao-core/src"]
    Librime["librime<br/>setup / initialize / process_key"]
    State["ImeState<br/>committed / preedit / candidates / ascii_mode"]
    Panel["PanelRenderer<br/>src/panel.rs"]

    App -->|"安装方案 + deploy"| Core
    App -->|"部署后写入"| Stamp
    Stamp -->|"watcher 触发 reload"| Main
    Main -->|"创建 / 重载"| CoreEngine
    CoreEngine --> Runtime
    Runtime -->|"deploy + Engine session"| Core
    Core --> Librime
    Librime --> Core
    Core --> State
    State --> Panel

    subgraph Backends["Linux 平台后端"]
        Wayland["Wayland input-method-v2<br/>src/wayland_backend.rs"]
        KDE["KDE input-method-v1<br/>src/wayland_backend_kde.rs"]
        Gnome["GNOME IBus engine<br/>src/gnome_ibus_engine.rs"]
        IBus["IBus D-Bus shim<br/>src/ibus_backend.rs"]
        XIM["X11 XIM<br/>src/x11_backend.rs"]
    end

    Main --> Wayland
    Main --> KDE
    Main --> Gnome
    Main --> IBus
    Main --> XIM
    Wayland -->|"X11 keysym + modifiers"| CoreEngine
    KDE -->|"X11 keysym + modifiers"| CoreEngine
    Gnome -->|"X11 keysym + modifiers"| CoreEngine
    IBus -->|"X11 keysym + modifiers"| CoreEngine
    XIM -->|"X11 keysym + modifiers"| CoreEngine
    State -->|"commit / preedit / lookup table"| Wayland
    State -->|"commit / preedit / Kimpanel / overlay"| KDE
    State -->|"IBus signals"| Gnome
    State -->|"IBus signals + X11 overlay"| IBus
    State -->|"XIM commit + XCB overlay"| XIM
```

## 后端职责

| 后端 | 文件 | 职责 |
| --- | --- | --- |
| Wayland input-method-v2 | `src/wayland_backend.rs` | wlroots/非 KDE Wayland，keyboard grab、virtual keyboard 转发、popup surface 候选窗 |
| KDE input-method-v1 | `src/wayland_backend_kde.rs` | KWin 私有虚拟键盘进程，input panel overlay，Kimpanel/impanel2 候选服务 |
| GNOME IBus engine | `src/gnome_ibus_engine.rs` | 连接现有 `ibus-daemon`，注册 KeyTao engine，发送 IBus preedit/lookup table signals |
| IBus D-Bus shim | `src/ibus_backend.rs` | 给 Chromium/CEF/Electron 等 IBus 客户端提供轻量兼容服务 |
| X11 XIM | `src/x11_backend.rs` | 注册 `@im=keytao`，处理 XIM input context，使用 XCB overlay 显示候选 |
| Candidate renderer | `src/panel.rs` | 消费 `keytao-theme` 的主题/model，并用 FreeType + tiny-skia 渲染 BGRA buffer |

## 数据流

```text
native key event
  -> platform backend
  -> X11 keysym + Rime modifier mask
  -> ImeRuntimeSession::process_key_result()
  -> keytao-core::Engine
  -> librime session.process_key()
  -> ImeState
  -> platform commit/preedit/candidate adapter
```

## 运行与排查

```sh
keytao-ime --version
keytao-ime --backend=wayland,xim,ibus
pgrep -af keytao-ime
tail -f "${XDG_STATE_HOME:-$HOME/.local/state}/keytao/log/keytao-ime.log"
```

正式发行走仓库根目录的 `scripts/build-linux.sh`，产物只包含 deb 和 rpm，不产出 AppImage 或 tarball。builder 保持 `ubuntu:24.04`，通过 `scripts/build-linux-librime.sh` 从源码构建 `scripts/librime-versions.env` 固定的 librime 和 librime-lua，不安装 apt librime。依赖静态合并，Lua 内置于单个 stripped `runtime/lib/librime.so.1`，Snappy 仍为系统运行依赖；`runtime/` 另含 OpenCC 数据和基础 `rime-data`。

KDE 原生 Wayland 使用发行包安装的 `/usr/share/applications/keytao-wayland-launcher.desktop`，由用户在 KDE 虚拟键盘设置中选择，即 `kwinrc [Wayland] InputMethod=keytao-wayland-launcher.desktop`；App 只读取 `kwinrc` 显示状态。普通 daemon 仍负责 XIM/IBus fallback；KWin 私有进程只负责 KDE 原生 Wayland 输入法槽位。
