# keytao-theme

`keytao-theme` 是 KeyTao 输入法共享的主题语言与 UI model 层。它不绘制窗口，也不直接操作 librime：负责把主题源文件（`themes/<id>.yaml`，v3）校验并编译为 `theme.yaml`（v2），将 `theme.yaml` 解析为跨平台一致的 `ResolvedImeTheme`，再把输入法状态规整为候选窗和模式提示可消费的 model。移动端软键盘布局由 `mobile_layout` 和 `keyboard_store` 从独立的 `keyboard.yaml` / `keyboards/<id>.yaml` 解析。

完整字段规范见 [主题文件规范](../../docs/theme-spec.md) 与 [移动端自定义键盘规范](../../docs/mobile-keyboard-spec.md)。

## 边界

```text
themes/<id>.yaml (v3 源)
  -> source / theme_store 编译
  -> theme.yaml (v2 编译产物)
  -> ResolvedImeTheme (含 desktop 字段与 mobile 外观)

ImeState-like input + UiCapabilities
  -> CandidatePanelModel / ModeHintModel

ResolvedImeTheme + Model
  -> macOS AppKit / Linux SHM-X11 / Windows layered window / Android & iOS 键盘与候选栏 / system lookup table

keyboards/<id>.yaml -> keyboard.yaml
  -> mobile_layout::MobileLayout
  -> Android / iOS 软键盘 adapter
```

共享的是主题语义和 model，不共享平台绘制实现。各平台 renderer 消费同一份 resolved JSON 并按自身能力降级。

## theme.yaml 与 keyboard.yaml 的职责

| 文档 | 解析入口 | 产出模型 | 消费方 |
| --- | --- | --- | --- |
| `theme.yaml` | `resolve_theme_from_paths` / `ThemeResolver` | `ResolvedImeTheme`、`CandidatePanelModel`、`ModeHintModel` | 五个平台的候选窗、模式提示与移动端外观 |
| `keyboard.yaml` | `keyboard_store::resolve_active_keyboard` / `mobile_layout::resolve_mobile_layout_from_paths` | `mobile_layout::MobileLayout` | Android / iOS 软键盘与 Flutter 预览 |

- `theme.yaml` 表达跨平台视觉外观：配色方案、强调色、字体、面板、候选、翻页、模式提示以及 `mobile`（移动键盘与候选栏外观）。它不携带软键盘布局，`ResolvedImeTheme` 及其 JSON 里没有 `keyboard` 布局字段。
- `keyboard.yaml` 表达软键盘的行、层、权重、几何尺寸与按键命令（`action`、`asciiAction`、`swipeUp`、`swipeDown`、`longPress`、`stack`、`keyboardMode` 等）。
- 兼容：`resolve_mobile_layout_from_paths` 仍可读取旧版 `theme.yaml` 中的 `keyboard:` 段，但 `light:` / `dark:` 变体不能覆盖键盘布局。
- crate 根部保留了 `KeyboardTheme`、`resolve_keyboard_from_paths`、`resolved_keyboard_json`、`default_keyboard_yaml` 别名，指向 `mobile_layout` 中对应项；新代码请直接使用 `mobile_layout` 或 `keyboard_store`。

## 主题位置

内置基础默认值位于 `default-theme.yaml`（同时随桌面发行包放置），内置预设位于 `presets/`。平台 renderer 优先读取随包文件，找不到时回退到编译进 crate 的内置版本。用户编译后的 `theme.yaml` 位于用户数据目录：

| 平台 | 用户主题路径 |
| --- | --- |
| macOS | `~/Library/keytao/theme.yaml` |
| Linux | `~/.local/share/keytao/theme.yaml` |
| Windows | `%APPDATA%/keytao/theme.yaml` |

开发调试可覆盖查找路径：

```sh
KEYTAO_IME_THEME_PATH=/path/to/theme.yaml
KEYTAO_IME_DEFAULT_THEME_PATH=/path/to/default-theme.yaml
```

## v2 编译产物与手写覆盖示例

在 `theme.yaml` 中只需要写要覆盖的字段（制作分享主题请使用 v3 源文件，见 [主题文件规范](../../docs/theme-spec.md)）：

```yaml
version: 2

ui:
  colorScheme: auto
  accentColor: "#3B73D9"

panel:
  orientation: vertical
  background: "#101820F0"
  cornerRadius: 13
  maxWidth: 320

font:
  size: 17
  labelSize: 13

candidate:
  selectedBackground: "#DCEBFF"
  foreground: "#263442"
  selectedForeground: "#243241"
  separatorVisible: true
  commentPosition: below

modeHint:
  background: "#E6F0FFF2"
  foreground: "#2F5FB8"
  duration: 0.75
```

- `ui.colorScheme` 支持 `auto`（跟随系统）、`light`（明亮）和 `dark`（夜间）。
- `ui.accentColor` 接受 `#RRGGBB` 或 `#RRGGBBAA`，解析后派生候选高亮、悬停和模式提示的强调色。
- `ui.cornerRadius` 接受 0–28 逻辑像素；设置后会设定面板圆角，并按 `9/13`、`8/13`、`11/13` 比例缩放候选、翻页按钮和模式提示圆角；未设时保留各处原值。
- `ui.backgroundColor` 接受 `#RRGGBB`，在明暗变体解析后替换面板 RGB 并保留原 alpha；留空或无效时保持主题原背景。外观覆盖都在派生强调色之前生效。
- `candidate.commentPosition` 支持 `inline`（词条旁）和 `below`（词条下），移动端可用 `mobile.candidateBar.commentPosition` 单独覆盖。
- 模式变体：`light:` 和 `dark:` 下的字段仅在对应实际外观生效，例如：

```yaml
ui:
  colorScheme: auto
  accentColor: "#46A0FF"

dark:
  panel:
    background: "#171A20F2"
  candidate:
    selectedBackground: "#2D4B63"
    foreground: "#EEF3F7"
```

## 平台接入

Rust 平台前端使用 `ThemeResolver`：

```rust
use keytao_theme::{ThemeResolver, UiCapabilities};

let resolver = ThemeResolver::from_default_locations();
let theme = resolver.current();
let model = theme.candidate_panel_model(input, &UiCapabilities::full_custom());
```

Swift/macOS 通过 `keytao-core-ffi` 获取 normalized JSON，不直接解析 YAML，保证 schema、默认值、校验与回退规则只有一份。

移动端软键盘布局走独立入口：

```rust
use keytao_theme::mobile_layout;

// 文件不存在时用内置默认；存在但读取失败时返回 Err，调用方不得把默认布局当成用户布局缓存。
let layout = mobile_layout::resolve_mobile_layout_from_paths(None, Some(&user_keyboard_yaml))?;
let json = mobile_layout::mobile_layout_json(&layout)?;
```

Android/iOS 通过 `keytao_resolve_keyboard_json`（JNI 侧 `nativeResolveKeyboardJson`）拿到同一份布局 JSON，不从 theme JSON 取键盘布局。

## 降级规则

- 自绘平台：macOS AppKit panel、Linux Wayland/X11/KDE/IBus 自绘面板、Windows layered candidate/mode hint window、Android/iOS 软键盘可完整消费颜色、圆角、边距、字号、材质、阴影、横竖排和模式提示。
- 系统候选服务：IBus/GNOME/Kimpanel 只消费候选 label、文本、comment、highlight、page 等结构，视觉由桌面环境决定。
- 主题不控制 Rime session、候选选择逻辑、按键处理、候选数量或平台窗口定位策略。
