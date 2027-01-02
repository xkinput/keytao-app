# Linux 安装与使用

官方发布提供 `deb` 和 `rpm` 安装包，内置完整 Rime / 键道运行时、登录自启动项和 KDE 虚拟键盘入口，关闭 App 窗口后输入法继续在后台运行。

## 1. 安装

### 一键安装脚本（推荐）

支持 Ubuntu 24.04+、Debian 13+、Fedora 40+、openSUSE Tumbleweed、Arch Linux：

```bash
curl -fsSL https://keytao.rea.ink/install.sh | bash
```

常用参数：

- 测试版：`curl -fsSL https://keytao.rea.ink/install.sh | bash -s -- --alpha`
- 指定版本：`curl -fsSL https://keytao.rea.ink/install.sh | bash -s -- --version <version>`
- 检查环境：`curl -fsSL https://keytao.rea.ink/install.sh | bash -s -- --check`
- 卸载（保留用户方案和词库）：`curl -fsSL https://keytao.rea.ink/install.sh | bash -s -- --uninstall`

### 手动下载安装包

从 [KeyTao Releases](https://github.com/xkinput/keytao-app/releases) 下载对应架构的包（`x64` 对应 `x86_64`，`arm64` 对应 `aarch64`，`<version>` 不带 `v`）：

| 架构 | Debian / Ubuntu | Fedora / openSUSE |
| --- | --- | --- |
| x64 | `keytao-app-<version>-linux-x64.deb` | `keytao-app-<version>-linux-x64.rpm` |
| arm64 | `keytao-app-<version>-linux-arm64.deb` | `keytao-app-<version>-linux-arm64.rpm` |

```bash
# Debian / Ubuntu
sudo apt install "./keytao-app-<version>-linux-x64.deb"

# Fedora
sudo dnf install "./keytao-app-<version>-linux-x64.rpm"

# openSUSE（包未签名）
sudo zypper install --allow-unsigned-rpm "./keytao-app-<version>-linux-x64.rpm"
```

安装内容包括：

- `keytao-app`：方案安装、部署、外观、语音与状态管理应用。
- `keytao-ime`：系统输入法守护进程（不依赖 Fcitx5）。
- `/usr/lib/KeyTao/keytao-voice` 与 `/usr/lib/KeyTao/runtime/`：离线语音助手、合并插件的 `librime.so.1`、`libjd-engine.so`、OpenCC 与基础 `rime-data`，无需额外安装系统 librime。
- `/usr/share/ibus/component/keytao.xml`：IBus 引擎描述。
- `/etc/xdg/autostart/keytao-ime.desktop`：非 GNOME 桌面的登录自启动项。
- `/usr/share/applications/keytao-wayland-launcher.desktop`：KDE 虚拟键盘入口。

### Nix / NixOS

仓库 [flake](../flake.nix) 的默认包 `keytao-app-bin` 重新打包官方已发布的 `deb`（支持 `x86_64-linux` 与 `aarch64-linux`），包含 App、`keytao-ime`、`keytao-voice` 与内置 runtime。版本以 `flake.nix` 中的 `releaseVersion` 为准。

```bash
nix build .#keytao-app-bin
nix run .
# 可选：安装到当前用户 Nix profile
nix profile install .#keytao-app-bin
```

NixOS 可直接导入 [NixOS 模块](../nix/nixos.nix)：

```nix
{ inputs, ... }: {
  imports = [ inputs.keytao-app.nixosModules.default ];
  services.keytao-app.enable = true;
}
```

该模块会安装 `keytao-app-bin`、暴露 `/share/ibus` 描述文件、写入 `/etc/xdg/autostart/keytao-ime.desktop`，并默认设置 `XMODIFIERS=@im=keytao`。

普通 `nix profile` 安装不会写入 `/etc`，如需登录自启动可复制包内桌面项（更新后需重新复制以刷新 store 路径）：

```bash
nix build .#keytao-app-bin
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/autostart"
cp result/etc/xdg/autostart/keytao-ime.desktop "${XDG_CONFIG_HOME:-$HOME/.config}/autostart/"
```

如需仅从源码构建输入法守护进程（不含 Flutter App），使用 `nix build .#keytao-linux-ime`。

## 2. 装好后启用

安装完成后**注销并重新登录一次**，打开 KeyTao（菜单或终端运行 `keytao-app`），按引导安装并部署方案，再按桌面确认启用方式。

查看当前桌面与会话类型：

```bash
printf '%s\n' "$XDG_CURRENT_DESKTOP" "$XDG_SESSION_TYPE"
```

### KDE Plasma（Wayland）

- 登录后 `keytao-ime` 会自动配置并启用 KWin 虚拟键盘；如果系统之前已选择其他虚拟键盘（如 Fcitx5、Maliit），KeyTao 不会覆盖它。
- 需要手动切换时，打开「系统设置 → 键盘 → 虚拟键盘」选择 **键道输入法 (Wayland)**，或执行命令后注销重登（Plasma 5 将 `kwriteconfig6` 改为 `kwriteconfig5`）：

```bash
kwriteconfig6 --notify --file "${XDG_CONFIG_HOME:-$HOME/.config}/kwinrc" \
  --group Wayland --key InputMethod /usr/share/applications/keytao-wayland-launcher.desktop
```

- XWayland 应用需按下一节设置 `XMODIFIERS=@im=keytao`；**不要**全局设置 `GTK_IM_MODULE` 或 `QT_IM_MODULE`。
- KWin 会单独拉起一个原生 Wayland `keytao-ime` 进程，自启动项另起一个普通 `keytao-ime` 服务 XIM/IBus 客户端，看到两个进程是正常的。

### GNOME（Wayland / X11）

- **保留系统 `ibus-daemon`**，不要设置覆盖 `IBUS_ADDRESS` 的环境变量。
- 注销重登后，打开「设置 → 键盘 → 输入源 → 添加」，在「中文 / 其他」中添加 **键道**（或使用 `ibus-setup`），按 `Super+Space` 切换。
- 列表中找不到时检查：

```bash
ls /usr/share/ibus/component/keytao.xml
ibus restart && ibus list-engine | grep keytao
```

GNOME 使用系统自带 IBus 候选面板，KeyTao 自绘主题不会覆盖系统面板样式。

### Sway / Hyprland 与其他桌面

- **Sway**：在 `~/.config/sway/config` 添加 `exec keytao-ime`，执行 `swaymsg reload`。
- **Hyprland**：在 `~/.config/hypr/hyprland.conf` 添加 `exec-once = keytao-ime`，执行 `hyprctl reload`。
- **其他 Wayland 合成器**：合成器须支持 `input-method-v2`；如不执行 XDG 自启动，请手动将 `keytao-ime` 加入会话启动项。
- **KDE X11 及其他 X11 桌面（XFCE、MATE、i3 等）**：使用自启动的 `keytao-ime`（XIM / IBus 兼容层），按下一节设置 `XMODIFIERS=@im=keytao`。
- **Unity / Budgie / Pantheon / Cinnamon**：走系统 IBus engine 路径，保留系统 IBus 并在桌面输入源设置中添加 KeyTao。

常用快捷键：单按 `Shift` 切换中英文，`F4` 打开 Rime 方案菜单。

## 3. 环境变量

deb/rpm 包不自动修改用户环境变量，按实际场景配置即可（无需设置 `RIME_LIB_DIR` 或 `LD_LIBRARY_PATH`）：

| 场景 | 设置 |
| --- | --- |
| X11 / XWayland 应用使用 KeyTao XIM | `XMODIFIERS=@im=keytao` |
| KDE / GTK 原生 Wayland | 不全局设置 `GTK_IM_MODULE`、`QT_IM_MODULE` |
| 非 GNOME 的 GTK / Qt 应用走 IBus 兼容层 | 仅对该应用设 `GTK_IM_MODULE=ibus` / `QT_IM_MODULE=ibus` |
| GNOME 正常使用 | 沿用系统 IBus 环境，不设置非 GNOME 覆盖项 |

写入会被当前桌面会话读取的一处，保存后**注销重登**（仅在终端 `source` 不会影响已启动的桌面）：

- 支持 `systemd` 用户环境的会话（如 GDM、Plasma）：创建 `~/.config/environment.d/keytao.conf`：

```ini
XMODIFIERS=@im=keytao
```

- 读取 `~/.profile` 的 X11 会话：在 `~/.profile` 添加：

```sh
export XMODIFIERS="@im=keytao"
```

重登后运行 `printenv XMODIFIERS` 确认生效。

## 4. 数据与日志

| 内容 | 默认位置 |
| --- | --- |
| 方案、词库、主题与配置 | `~/.local/share/keytao`（或 `$XDG_DATA_HOME/keytao`） |
| 重载通知文件 | 数据目录下的 `keytao-ime.reload` |
| 输入法日志 | `~/.local/state/keytao/log/keytao-ime.log`（或 `$XDG_STATE_HOME/keytao/log/keytao-ime.log`） |

查看实时日志：

```bash
tail -f "${XDG_STATE_HOME:-$HOME/.local/state}/keytao/log/keytao-ime.log"
```

升级 librime 后，`keytao-ime` 会在独立子进程自动重新部署已有方案并重载，无需手动干预。

## 5. 排查与常见应用

先运行诊断脚本，它会检查进程、桌面配置与环境变量并给出修复提示：

```bash
curl -fsSL https://keytao.rea.ink/install.sh | bash -s -- --check
```

### 常见冲突

- **非 GNOME 桌面**：停用 Fcitx5 及多余的 `ibus-daemon` 自启动，避免抢占 Wayland 输入法槽位（日志出现 `zwp_input_method_v2: Unavailable`）或 `org.freedesktop.IBus`（日志出现 `IBus: failed to request IBus name`）。
- **GNOME 及其他 IBus 桌面**：保留系统 `ibus-daemon`，不要同时启用 Fcitx5。
- 需要详细日志时，可在非 GNOME 图形会话终端临时执行 `RUST_LOG=keytao_ime=trace keytao-ime`（不会替代 KWin 私有进程）。

### Chromium / Electron（原生 Wayland）

应用原生运行于 Wayland 时可按需附加参数：

- 通用：`--enable-wayland-ime`
- Chromium：`--wayland-text-input-version=3`（KWin 上优先 `--wayland-text-input-version=1`）
- Electron：通常仅支持 text-input-v1；原生 Wayland 异常时改走 XWayland / IBus 兼容路径。

### QQ / 微信（非 GNOME XWayland wrapper）

先用 `pgrep -af keytao-ime` 确认普通 daemon 已运行，再用应用级启动脚本（不要写进全局环境，GNOME 不使用此脚本）：

```bash
#!/usr/bin/env bash
set -euo pipefail
unset WAYLAND_DISPLAY
export DISPLAY="${DISPLAY:-:0}"
export QT_QPA_PLATFORM=xcb
export GDK_BACKEND=x11
export XMODIFIERS="@im=keytao"
export QT_IM_MODULE=ibus
export GTK_IM_MODULE=ibus
export IBUS_ADDRESS="${IBUS_ADDRESS:-${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}}"
exec qq --ozone-platform-hint=x11 "$@"
```

微信将最后一行改为 `exec wechat "$@"`。如 GTK/Electron 仍无法连接 IBus，确认系统已安装 GTK 的 `im-ibus.so`，必要时在 `exec` 前生成 `immodules` 缓存并设置 `GTK_IM_MODULE_FILE`。

## 6. 备选：使用系统 `ibus-rime`

如需使用系统自带 `ibus-rime`（独立路径，使用 `~/.config/ibus/rime`，不共用 KeyTao 数据目录）：

1. 安装 `ibus-rime`（如 `sudo apt install ibus-rime` 或 `sudo dnf install ibus-rime`）。
2. 从 [键道方案 Releases](https://github.com/xkinput/KeyTao/releases) 下载 `keytao-linux` 方案包并解压到 `~/.config/ibus/rime`。
3. 在系统 IBus 中添加 Rime，重新部署并在 Rime 菜单中选择键道。

切换前请停用 `keytao-ime` 自启动及 KDE 虚拟键盘配置，避免与系统 IBus 冲突。
