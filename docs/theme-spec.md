# KeyTao 主题文件规范

制作皮肤时使用 v3 主题源文件。可以从内置主题复制一份开始，边看桌面候选和手机键盘的预览，边对照下方字段表修改。[主题图鉴与编辑器截图](themes/README.md)

下文保留了主题系统的设计记录和分期。本文中的 `lib.rs` 指 [主题解析器](../crates/keytao-theme/src/lib.rs)。

> **主题源文件（v3）只存在于 `themes/<id>.yaml`。native 端读取的 `theme.yaml` 保持 v2 扁平结构，由 App “编译”生成。**

这样旧版 IME 二进制（例如 Windows 上宿主进程未重启、仍加载旧 TSF DLL 的情况）读到的仍是合法 v2 文件，外观正确；native 读取路径不改。

图例：✓ 已渲染；◐ 部分渲染或借用别的字段；○ 本规范新增，尚未实现；— 不适用/无法控制。
PC 列：M = macOS，W = Windows，Lp = Linux 自绘面板（`UiCapabilities::full_custom()`，`crates/keytao-linux-ime/src/panel.rs:674`），Lk = Linux kimpanel（`UiCapabilities::system_lookup_table()`，`crates/keytao-linux-ime/src/kimpanel.rs:194`，所有样式字段均不生效）。

## 2.4.0 新增

- 移动端按键支持[彩色发光和按下阴影色](#按键发光)，键盘可用[两色或三色背景渐变](#键盘背景渐变)。
- Android 12+ 可选跟随系统壁纸的 [Material You](#material-you)。
- 主题库分为[纯色、图片、DIY](#主题库分类)，新增 [13 款内置设计主题](themes/README.md#diy-设计主题)。
- Android 和 iOS 可[直接在键盘里切换主题](#在键盘里切换主题)。
- v3 主题支持在基础样式、键型和键类中配置[按键特效](#按键特效)，可在键盘编辑器的「效果测试」预览。
- 按键阴影支持横向偏移，并可叠加一层[键帽高光](#新拟态与键帽高光)，做出新拟态和立体键帽。
- 按键支持[两色或三色渐变底色](#渐变键帽)。
- 可用 `keyRows` 按行、`keyIds` 按单键覆盖按键颜色，见 [B.7](#b7-按键样式与选择器)。
- 键盘背景可叠加程序生成的[颗粒、点阵、方格或横纹纹理](#a3-mobile-键盘mobilekeyboard)，无需图片。

---

## A. 支持项罗列

数值范围以 Rust 校验为准，移动端见 [`mobile_theme.rs` 的 `sanitize_mobile_number()`](../crates/keytao-theme/src/mobile_theme.rs)，桌面字段见 `source.rs` 和 `lib.rs`。超出范围会被限制到最近的边界，并写入导入报告。

### A.1 通用（`common`）

| 项 | 字段 | 类型/取值 | 默认 | PC | Android | iOS | 现状 | 优先级 |
|---|---|---|---|---|---|---|---|---|
| 强调色 | `common.accentColor` | color | 未设 | M W Lp ✓，Lk — | ✓ | ✓ | 已有（`ui.accentColor`） | P0 |
| 全局圆角 | `common.cornerRadius` | 0–28（`lib.rs:243-247`） | 未设 | M W Lp ✓ | ✓ | ✓ | 已有（`ui.cornerRadius`） | P0 |
| 主背景色 | `common.backgroundColor` | color | 未设 | M W Lp ✓ | ✓ | ✓ | 已有（`ui.backgroundColor`），派生规则见 B.6 | P1 |
| 字体族 | `common.font.family` | 逗号分隔字符串（回退链） | 未设（系统字体） | M W Lp ✓ | ✓ | ✓ | 格式见 B.8；按回退链取设备上第一款可用字体，链中都不可用时用同类字体或系统默认（见「衬线字体回退链」配方） | P1 |
| 字重 | `common.font.weight` | ultralight\|thin\|light\|regular\|medium\|semibold\|bold\|heavy\|black | semibold | M✓ W✓ Lp✓ | ◐ | ◐ | 移动键帽继承此字重，但 semibold 在键帽上按 regular 绘制，其他档位原样生效；可用键帽的 `fontWeight` 覆盖。Android API 28 以下映射为普通或粗体 | P1 |
| 主题身份 | `meta.id`、`name`、`author` | string | 必填 id、name | — | — | — | 新增 | P0 |
| 外观适配 | `meta.appearance` | both\|light\|dark | 见 B.5 推断规则 | ✓ | ✓ | ✓ | 新增 | P0 |
| 明暗变体 | `light:` / `dark:` 块 | 子树覆盖 | 无 | ✓ | ✓ | ✓ | 已有，作用范围扩大到 mobile | P0 |

移动键盘使用解析后的字体族。可用字体取决于设备及键盘可访问的字体，详见[衬线字体回退链](#衬线字体回退链)。

### A.2 PC 候选面板（`pc`）

| 项 | 字段 | 类型/取值 | 默认 | PC | 现状 | 优先级 |
|---|---|---|---|---|---|---|
| 排列方向 | `pc.panel.orientation` | vertical\|horizontal | horizontal | M W Lp ✓ | 已有 | P0 |
| 面板背景 | `pc.panel.background` | color | `#F8FAFFF2` / dark `#171A20F2` | M W Lp ✓ | 已有 | P0 |
| 候选框与模式提示背景图 | `pc.panel.backgroundImage` | 本地图片 ID | 无 | M W Lp ✓ | 各自居中裁切，填满对应面板 | P1 |
| 面板渐变 | `pc.panel.backgroundGradient`、`backgroundGradientAngle` | 2–3 个 color，等距排列；0–360°（CSS 约定） | 无；180° | M W Lp ✓ | 候选框与模式提示都绘制。有背景图或启用磨砂、液态材质时用图片或纯色。未设 `background` 时取色标平均色 | P1 |
| 面板顶部高光 | `pc.panel.highlightColor` | color | 无 | M W Lp ✓ | 边框内侧顶部的 1 px 亮线，到圆角处淡出 | P2 |
| 面板边框色、宽 | `pc.panel.borderColor`、`borderWidth` | color、0–4 | `#B8C3D0`、1 | M W Lp ✓ | 已有 | P0 |
| 面板圆角 | `pc.panel.cornerRadius` | 0–28 | 16 | M W Lp ✓ | 已有 | P0 |
| 内边距 | `pc.panel.paddingX`、`paddingY` | 0–32、0–28 | 10、10 | M W Lp ✓ | 已有 | P0 |
| 候选间距 | `pc.panel.gap` | 0–24 | 4 | M W Lp ✓ | 已有 | P0 |
| 编码与候选的间距 | `pc.panel.preeditGap` | 0–48 | 10 | M W Lp ✓ | 已有 | P1 |
| 编码行的左右留白 | `pc.panel.preeditPaddingX` | 0–28 | 无（0） | M W Lp ✓ | 加在 `paddingX` 之内，只移动编码 | P2 |
| 编码行的最小高度 | `pc.panel.preeditMinHeight` | 0–48 | 无（文字高度） | M W Lp ✓ | 文字垂直居中 | P2 |
| 尺寸限制 | `pc.panel.minWidth`、`maxWidth`、`maxHeight`、`screenMargin` | 0–480、160–2400、80–1600、0–40 | `minWidth` 为 0 时按内容宽度，其他见默认文件 | M W Lp ✓ | 已有，`maxWidth` 照常保留（B.4） | P2 |
| 面板阴影 | `pc.panel.shadow` | bool | true | M✓ W○ Lp○ | 已有，Windows 未实现 | P1 |
| 面板阴影层 | `pc.panel.shadowLayers` | 1–2 层，每层为 `{color, offsetY, blurRadius}`，偏移 0–16、模糊 0–32 | 一层默认阴影 | M W Lp ✓ | 第一层在最上面，与 CSS 相同。`shadow: false` 时不绘制 | P2 |
| 候选字号 | `pc.font.size` | 10–36 | 20 | M W Lp ✓ | 已有（`font.size`） | P0 |
| 序号、注释、编码字号 | `pc.font.labelSize`、`commentSize`、`preeditSize` | 9–28 | 15、16、15 | M W Lp ✓ | 已有 | P1 |
| 候选底色 | `pc.candidate.background` | color | 见 `crates/keytao-theme/default-theme.yaml:42` | M W Lp ✓ | 已有（`lib.rs:409`） | P1 |
| 候选文字色 | `pc.candidate.foreground` | color | `#263442` | M W Lp ✓ | 已有 | P0 |
| 高亮候选文字和背景 | `pc.candidate.selectedForeground`、`selectedBackground` | color | `#243241`、`#E6F0FF` | M W Lp ✓ | 已有 | P0 |
| 序号色（普通、高亮） | `pc.candidate.labelColor`、`selectedLabelColor` | color | `#7F8D9C`、accent | M W Lp ✓ | 已有 | P0 |
| 注释色（普通、高亮） | `pc.candidate.commentColor`、`selectedCommentColor` | color | 以 YAML 为准（B.9） | M W Lp ✓ | 已有 | P0 |
| 悬停背景 | `pc.candidate.hoverBackground` | color | `#F1F6FF` | M✓ W✓ Lp✓ | 已有 | P1 |
| 高亮渐变 | `pc.candidate.selectedBackgroundGradient`、`selectedBackgroundGradientAngle` | 2–3 个 color；0–360° | 无；180° | M W Lp ✓ | 盖住 `selectedBackground`，手机候选栏默认沿用 | P2 |
| 按下背景、文字 | `pc.candidate.pressedBackground`、`pressedForeground` | color | `#D4E7FF`、`#14233B` | M W Lp ✓ | 已有 | P2 |
| 候选边框 | `pc.candidate.borderColor`、`selectedBorderColor`、`borderWidth` | color、0–3 | transparent、`#5DA7D7`、1 | M W Lp ✓ | 已有 | P1 |
| 高亮圆角 | `pc.candidate.cornerRadius` | 0–24 | 11 | M W Lp ✓ | 已有 | P0 |
| 候选内边距、行内距、最小高、最大宽 | `pc.candidate.paddingX/paddingY/inlineGap/minHeight/maxWidth` | 0–28、0–24、0–18、20–72、72–640 | 见默认文件 | M W Lp ✓ | 已有 | P2 |
| 候选间分隔线 | `pc.candidate.separatorVisible`、`pc.candidate.separatorColor` | bool、color | 默认关闭；浅色 `#DCE7F7`，深色 `#343C47` | M W Lp ✓ | 编辑器支持开关、颜色与不透明度 | P2 |
| 序号后缀 | `pc.candidate.labelSuffix` | ≤4 字素簇 | "." | M W Lp ✓ | 已有（`lib.rs:1005`） | P1 |
| 翻页按钮 | `pc.navigation.foreground/disabledForeground/hoverBackground/buttonSize/cornerRadius`、`hideHorizontal`、`hideHorizontalEmbedded`、`hideVertical`、`hideVerticalEmbedded` | color、18–56、0–20、bool | 默认均显示；竖排非内嵌时位于顶部编码右侧，内嵌时位于底部 | M W Lp ✓（disabledForeground 仅 M） | 编辑器支持横/竖排 × 内嵌/非内嵌隐藏开关 | P2 |
| 中英提示框 | `pc.modeHint.background/foreground/borderColor/borderWidth/fontSize/width/height/cornerRadius/shadow` | color、0–4、12–42、36–180、28–140、0–32 | 见默认文件 | M W Lp ✓ | 已有 | P1 |
| 中英提示文字 | `pc.modeHint.chineseText`、`englishText` | ≤4 字素簇 | "中"、"英" | M W Lp ✓ | 已有 | P2 |
| 提示时长 | `pc.modeHint.duration` | 0.15–4 秒 | 0.75 | M W Lp ✓ | 已有 | P2 |

Lk 列全部为 —，表中省略。

### A.3 Mobile 键盘（`mobile.keyboard`）

按键样式字段集合记作 `KeyStyle`，定义见 B.7。

| 项 | 字段 | 类型/取值 | 默认（派生见 B.6） | Android | iOS | 现状 | 优先级 |
|---|---|---|---|---|---|---|---|
| 键盘背景色 | `mobile.keyboard.background` | color | 渐变色标的平均色；无渐变时取 `pc.panel.background` 混 accent 7% | ✓ | ✓ | 纯色背景，也是渐变的回退色 | P0 |
| 键盘背景图 | `mobile.keyboard.backgroundImage` | 本地图片 ID | 无 | ✓ | ✓ | 图片铺在键帽和候选栏下面 | P1 |
| 键盘背景渐变 | `mobile.keyboard.backgroundGradient` | 2–3 个 color，等距排列 | 无 | ✓ | ✓ | Android、iOS 和 Flutter 预览按图片、渐变、纯色的顺序选择。变体可用 `[]` 关闭。未设 `background` 时以色标平均色作为纯色回退，色标 alpha 随 `backgroundOpacity` 缩放。旧版可使用显式 `background` 回退。 | P1 |
| 键盘渐变方向 | `mobile.keyboard.backgroundGradientAngle` | 0–360°（CSS 约定） | 180°，从上到下 | ✓ | ✓ | 0° 向上，90° 向右 | P1 |
| 背景整体不透明度 | `mobile.keyboard.backgroundOpacity` | 0–1 | 1 | ✓ | ✓ | 与各层背景色的 alpha 相乘 | P1 |
| 键盘背景纹理 | `mobile.keyboard.backgroundTexture` | string，区分大小写：`none`、`grain`（颗粒）、`dots`（点阵）、`grid`（方格）、`scanlines`（横纹） | 无 | ○ | ○ | 程序生成，画在图片、渐变或纯色之上、按键之下。按键、扩展页面和候选栏不继承。变体可用 `none` 关闭。未知取值导入时丢弃 | P1 |
| 纹理颜色 | `mobile.keyboard.backgroundTextureColor` | color，alpha 上限 `0x80` | 键盘背景（含渐变平均色）叠在外观底色上，亮度 ≥ 0.45 取 `#0000001F`，否则 `#FFFFFF1F` | ○ | ○ | alpha 随 `backgroundOpacity` 缩放 | P1 |
| 纹理缩放 | `mobile.keyboard.backgroundTextureScale` | 0.5–2 | 1 | ○ | ○ | 缩放纹理单元 | P1 |
| 按键底色 | `key.background` | color | B.6 | ✓ | ✓ | 支持半透明底色 | P0 |
| 按键渐变 | `key.backgroundGradient`、`backgroundGradientAngle` | 2–3 个 color，等距排列；0–360°（CSS 约定） | 无；180° | ○ | ○ | 未按下时绘制，按下时用纯色 `pressedBackground`。未设 `background` 时取色标平均色。可设在 `key`、`keyTypes.*`、`keyClasses.*`，见 B.7 | P1 |
| 按键文字色 | `key.foreground` | color | `pc.candidate.foreground` | ✓ | ✓ | 随按键样式叠加 | P0 |
| 按键提示字色 | `key.hintForeground` | color | `pc.candidate.commentColor` | ✓ | ✓ | 随按键样式叠加 | P0 |
| 按键圆角 | `key.cornerRadius` | 0–24 | `pc.candidate.cornerRadius × 10/11` | ✓ | ✓ | 可做方角、圆角和胶囊键帽 | P0 |
| 按下底色、文字 | `key.pressedBackground`、`pressedForeground` | color | `pc.candidate.pressedBackground`、`pressedForeground` | ✓ | ✓ | 按住时使用，可按类型、键类和状态覆盖 | P0 |
| 字符键 | `keyTypes.character.*` | KeyStyle | 继承 `key` | ✓ | ✓ | 作用于字符键等，见 B.7 | P0 |
| 功能键 | `keyTypes.function.*` | KeyStyle | 柔和强调底色，见 B.6 | ✓ | ✓ | 按当前 action 类型取样式 | P0 |
| 空格、回车、退格 | `keyTypes.space/enter/backspace.*` | KeyStyle | 继承 function | ✓ | ✓ | 可各自设置键帽样式 | P1 |
| Shift | `keyTypes.shift.*` | KeyStyle | 继承 character | ✓ | ✓ | 可独立设置 Shift 样式 | P1 |
| 强调键类 | `keyClasses.accent.*` | KeyStyle | 柔和强调底色，见 B.6 | ✓ | ✓ | 应用于 `style: accent` 的键 | P0 |
| 选中态 | `keyStates.selected.*` | KeyStyle 颜色子集 | B.6 | ✓ | ✓ | 可覆盖颜色，包括阴影色 | P1 |
| Shift 开 | `keyStates.shiftOn.*` | KeyStyle 颜色子集，仅作用于 shift 键 | 继承强调键类颜色；底色取 `key.background`，边框色取 `pc.candidate.selectedBorderColor` | ✓ | ✓ | 可覆盖颜色，包括阴影色 | P1 |
| 按行配色 | `keyRows."0"`–`"7"`.* | KeyStyle 颜色子集 | 无 | ○ | ○ | 字母层中键值为单个 `a`–`z`、`0`–`9` 的字符键（不含 Shift），见 B.7 | P1 |
| 单键配色 | `keyIds.<键值>`.* | KeyStyle 颜色子集，键值为 `a`–`z`、`0`–`9` | 无 | ○ | ○ | 按当前模式的键值匹配，见 B.7 | P1 |
| 键帽内缩 | `mobile.keyboard.keyInsetX`、`keyInsetY` | 0–4 dp/pt | 0 | ✓ | ✓ | 只缩小画出的键帽，触摸范围不变 | P2 |
| 回车箭头 | `mobile.keyboard.enterIcon` | bool | false | ✓ | ✓ | 把「换行」画成箭头，「发送」「搜索」等动作名仍显示文字 | P2 |
| 按键气泡 | `mobile.keyboard.bubble.*` | `background`、`backgroundGradient`、`backgroundGradientAngle`、`foreground`、`borderColor`、`cornerRadius` 0–48、`shadowLayers`、`width` 与 `height` 0–96、`gap` -12–16、`fontSize` 16–48 | 未设 `bubble` 时沿用按下的键帽 | ✓ | ✓ | `width`、`height` 为 0 时跟随按键大小；`gap` 是气泡与按键的距离，负值为重叠。Android 需 API 28 才绘制阴影 | P2 |
| 按键边框 | `key.borderColor`、`borderWidth` | color、0–2 | light `#1A222C1C`，dark `#FFFFFF16`（iOS `#FFFFFF17`）；宽 1 | ✓ | ✓ | 随按键样式叠加 | P1 |
| 按键阴影 | `key.shadowColor`、`shadowOffsetX`、`shadowOffsetY` | color、-4–4、0–4 | `#1A222C1C`、0、1.6 | ◐ | ◐ | 彩色阴影，正值向右、向下。原生端暂未绘制 `shadowOffsetX` | P1 |
| 阴影模糊 | `key.shadowBlur` | 0–8 | 0 | ✓（API 28+） | ✓ | 垂直偏移为 0 时可绘制环绕键帽的发光 | P1 |
| 按下阴影色 | `key.pressedShadowColor` | color | 沿用 `shadowColor` | ✓ | ✓ | 按住时切换为此阴影色 | P1 |
| 键帽高光 | `key.highlightColor`、`highlightOffsetX`、`highlightOffsetY`、`highlightBlur` | color、-4–4、-4–4、0–8 | 无高光 | ○ | ○ | 按下换色时不绘制（含下沉、缩放）；上浮、光晕等不换色的按键特效保留高光，见 B.7 | P1 |
| 键帽特效 | `pressEffect` | string，区分大小写，13 种效果及 `none`，见 B.7 | `sink` | ○ | ○ | `key`、`keyTypes.*`、`keyClasses.*` | P1 |
| 叠加特效 | `pressOverlay` | string，区分大小写，16 种效果及 `none`，见 B.7 | `none` | ○ | ○ | `key`、`keyTypes.*`、`keyClasses.*` | P1 |
| 邻键特效 | `pressNeighbors` | string，区分大小写，6 种效果及 `none`，见 B.7 | `none` | ○ | ○ | `key`、`keyTypes.*`、`keyClasses.*` | P1 |
| 按压时长 | `pressDuration` | number，0–200 ms | 80 ms | ○ | ○ | `key`、`keyTypes.*`、`keyClasses.*` | P1 |
| 特效色 | `pressEffectColor` | color，见 B.7 | 启用特效时取当前外观的强调色 | ○ | ○ | `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` | P1 |
| 字号缩放 | `key.fontScale`、`hintFontScale` | 0.8–1.3 | 1.0 | ✓ | ✓ | 分别缩放键字和提示字 | P1 |
| 上下滑提示字 | `key.swipeHintForeground`、`swipeHintVisible` | color、bool | `hintForeground`、true | ◐ | ◐ | 新增（布局来源 `crates/keytao-theme/src/mobile_layout.rs:83,85`） | P1 |
| 工具栏 | `mobile.keyboard.toolbar.background`、`foreground`、`selectedForeground` | color | transparent、`pc.candidate.foreground`、`pc.candidate.selectedForeground` | ✓ | ✓ | 工具栏按钮也绘制按键阴影（含光晕） | P1 |
| 扩展页面背景 | `mobile.keyboard.pageBackground` | color | `mobile.keyboard.background` | ◐ | ◐ | 新增（openPage：剪贴板、更多面板） | P1 |
| 浮动键盘外框 | `mobile.keyboard.floating.borderColor`、`shadowColor` | color | 同 `key.borderColor`、transparent | ◐ | ◐ | 新增 | P1 |
| Android 导航栏区域 | 无字段 | — | 取 `mobile.keyboard.background` | ◐ | — | 行为约定 | P1 |
| iOS 地球、麦克风区域 | 无字段 | — | 系统绘制 | — | — | 主题无法控制 | — |
| 键盘几何 | `height`、`horizontalGap`、`verticalGap`、`outerInset`、`maxKeyHeight` | — | — | ✓ | ✓ | 已有，**留在 keyboard.yaml，不进主题** | — |

纹理图块（各端使用同一套整数运算）：

- `cell = max(1, floor(scale·density+0.5))`，单位为设备像素。之后全用整数运算，`/` 为向下取整的整除，A 为渲染 JSON 中 `backgroundTextureColor` 的 alpha；
- 图块为正方形，边长：grain `n·cell`（`n = min(64, 256/cell)`），dots `8·cell`，grid `16·cell`，scanlines `3·cell`；
- grain：像素 (x, y) 所在单元 `cx = x/cell`、`cy = y/cell`，alpha = `(A·(lowbias32(((cy<<16)|cx)^0x9E3779B9) >> 24) + 127) / 255`。lowbias32 按 uint32 运算、逻辑右移：`x ^= x>>16; x *= 0x7FEB352D; x ^= x>>15; x *= 0x846CA68B; x ^= x>>16`；
- dots：圆心在 (4, 4) 个单元，半径 1.5 个单元。每个像素取 4×4 个采样点，以 1/8 像素为单位 `dx = 8x+2i+1−32·cell`、`dy = 8y+2j+1−32·cell`（i, j = 0..3），`dx²+dy² ≤ (12·cell)²` 时计入 inside；alpha = `(A·inside + 8) / 16`；
- grid：`x < cell` 或 `y < cell` 的像素 alpha 为 A，其余为 0。scanlines：`y < cell` 的像素 alpha 为 A，其余为 0；
- 像素按非预乘存储，RGB 取纹理颜色，alpha 为 0 的像素 RGB 也为 0。绘制时只预乘一次：`round(c·a/255)`。

### A.4 Mobile 候选栏（`mobile.candidateBar`）

| 项 | 字段 | 类型/取值 | 默认 | Android | iOS | 现状 | 优先级 |
|---|---|---|---|---|---|---|---|
| 栏背景 | `background` | color | transparent | ◐ | ◐ | 新增 | P0 |
| 单个普通候选底色 | `itemBackground` | color | 见 B.6 | ✓ | ✓ | 可单独调透明度，让背景图透出 | P1 |
| 候选文字色、高亮色 | `foreground`、`selectedForeground`、`selectedBackground` | color | 继承 `pc.candidate.*` | ◐ | ◐ | 新增（现在直接用 pc 值） | P0 |
| 注释色 | `commentColor` | color | 继承 `pc.candidate.commentColor` | ◐ | ◐ | 新增 | P1 |
| 字号缩放 | `fontScale` | 0.8–1.3 | 1.0 | ◐ | ◐ | 新增 | P0 |
| 显示注释 | `showComment` | bool | true | ◐ | ◐ | 新增 | P1 |
| 编码行 | `preeditForeground`、`preeditBackground` | color | 继承 `candidate.foreground`、transparent | ◐ | ◐ | 新增 | P1 |
| 展开候选面板背景 | `expandedBackground` | color | `mobile.keyboard.background` | ◐ | ◐ | 新增 | P2 |
| 高亮渐变 | `selectedBackgroundGradient`、`selectedBackgroundGradientAngle` | 2–3 个 color；0–360° | 继承 `pc.candidate.*` | ✓ | ✓ | 液态材质用纯色 | P2 |
| 序号后缀、字号 | `labelSuffix`、`labelFontSize` | ≤4 字素簇、9–24 | 继承 `pc.candidate.labelSuffix`、14 | ✓ | ✓ | 字号随候选字号缩放 | P2 |
| 候选间分隔线 | `separatorColor` | color | 无 | ✓ | ✓ | 1×22 的竖线，画在间距中央，高亮候选两侧不画 | P2 |
| 栏高 | `candidateBarHeight` | — | 52 | ✓ | ✓ | 已有，**留在 keyboard.yaml** | — |

### A.5 不属于主题的现有设置

`ui.colorScheme`、`ui.embeddedComposition`、`ui.hideCandidatePanel`、`ui.showTrayModeIndicator` 是本机设置。它们**留在 theme.yaml 的 `ui:` 原位**，不进主题源文件、不参与分享。按键音、振动、按键气泡等行为设置不在本规范范围内。

---

## B. 主题文件规范 v1（源文件 `version: 3`）

### B.1 格式

- **主题源文件** `themes/<id>.yaml`：YAML，`version: 3`。只在本机落盘，手写用户可以加注释。
- **分享与粘贴导入**：只接受分享串或 JSON（`serde_json`），见 C.1。
- 键名沿用现有 camelCase。现有别名 `mode_hint`、`night`（`lib.rs:1166,1173`）继续接受，导出只写规范名。

### B.2 文件与职责

| 文件 | 内容 | 写入方 | 是否分享 |
|---|---|---|---|
| `themes/<id>.yaml`（用户数据目录下新增） | 主题源：`version: 3`、`meta`、`common`、`pc`、`mobile`、`light`、`dark` | App 编辑器、导入 | 是 |
| `themes/.theme-adjustments.json` | 每个主题 ID 的快捷调整记录（`accentColor`、`backgroundColor`、`cornerRadius`、`fontFamily`、`fontWeight`、`fontSize`、`orientation`；未选主题使用键 `default`） | 快捷控件、同步 | 仅当前主题记录随账号同步 |
| `theme.yaml`（现有路径，`lib.rs:651-675`） | 编译产物：v2 扁平结构 + 可选 `mobile:` 块 + 顶层 `themeId`、`themeHash`；`ui:` 只保留 A.5 的本机设置 | 只由编译器写 | 否 |
| `keyboard.yaml` | 布局与几何 | 现有 | 否（v1） |

**快捷调整与绘制源**：实际绘制与编译的源始终由纯函数 `adjusted(source, record)` 从未改动主题源与 `themes/.theme-adjustments.json` 实时算出，与设置顺序无关；重置仅移除对应键，不复制主题也不写入主题源文件。写盘顺序为先写 `.theme-adjustments.json` 再原子写 `theme.yaml`，中途崩溃后启动自动修复。进入完整主题编辑器首次编辑、复制、导出或分享到市场时，当前调整会烘焙进源中，产物不再携带独立记录；删除或覆盖导入主题时一并清除其记录。

**编译（应用主题）**：Rust 新增 `compile_theme(source, base_theme_yaml) -> theme.yaml`：
1. 对 light、dark 各解析一次 v3 源，得到两份 `ResolvedImeTheme`。
2. 写出 v2 扁平文件：基础层 = light 解析结果的全部显式字段，`dark:` = dark 解析结果的全部显式字段，`mobile:` 与 `dark.mobile:` 同理。`ui:` 中**不写** `accentColor`、`cornerRadius`、`backgroundColor`（已烘焙进各字段），保留现有本机设置。
3. 写 `version: 2`、`themeId`、`themeHash = sha256(canonical_json(source))` 的前 16 位十六进制。

因为两种外观都写满显式字段，旧解析器（先内置默认 base+dark，再用户 base+dark，`lib.rs:806-841`）得到的结果与新解析器逐字段相同。旧解析器遇到未知的 `mobile:`、`themeId`、`themeHash` 会忽略（`PartialTheme` 未启用 `deny_unknown_fields`）。

App 版本升级后在启动时重新编译一次当前主题，让新版内置默认值生效。

**真源冲突**：应用主题前，先读 theme.yaml 的内容，按编译规则重算一次 hash 与 `themeHash` 比对。不一致说明用户手改过 theme.yaml，弹出：**另存为新主题**（把当前 theme.yaml 按 B.4 迁移成新源文件）或**丢弃手改**。

### B.3 顶层结构（源文件）

```yaml
version: 3
meta:
  id: example.structure
  name: 主题结构示例
  author: example
  appearance: both
common: { accentColor: "#315FA0" }
pc:
  panel: { orientation: horizontal }
mobile:
  keyboard: { backgroundGradientAngle: 180 }
  candidateBar: { showComment: true }
light:
  common: { accentColor: "#315FA0" }
dark:
  common: { accentColor: "#92B8F5" }
```

`pc` 可包含 `font`、`panel`、`candidate`、`navigation`、`modeHint`。`mobile` 可包含 `keyboard` 和 `candidateBar`，字段见 A.3、A.4 和 B.7。`light` 与 `dark` 可分别覆盖 `common`、`pc`、`mobile`。

`THEME_SCHEMA_VERSION`（`lib.rs:38`）保持 2，它描述的是 theme.yaml 与 resolved JSON；新增常量 `THEME_SOURCE_VERSION = 3`，用于源文件和分享串前缀。

### B.4 从 v2 迁移与写回函数

**迁移入口**：首次启动新版 App 时，当前 theme.yaml 迁移为 `themes/my.current.yaml`，然后编译回 theme.yaml。迁移是一次性的。

字段映射：

| v2 | v3 源 |
|---|---|
| `ui.accentColor` / `cornerRadius` / `backgroundColor` | `common.*` |
| `ui.colorScheme`、`nightMode`、`embeddedComposition`、`hideCandidatePanel`、`showTrayModeIndicator` | 留在 theme.yaml `ui:`，不进源 |
| `font.family`、`weight` | `common.font.*` |
| `font.size`、`labelSize`、`commentSize`、`preeditSize` | `pc.font.*` |
| `panel`、`candidate`、`navigation`、`modeHint`（含 `maxWidth`） | `pc.*` |
| `dark:` / `light:` 下的同名块 | `dark.pc.*` / `light.pc.*` |
| `keyboard:`（旧布局块，`lib.rs:1171`） | 迁出到 keyboard.yaml（仅当 keyboard.yaml 不存在） |

**外观等价保证**：现行三个旋钮最后施加并覆盖显式值——accent 覆盖 selected/pressed/hover 系列和 modeHint 前景（`lib.rs:887-889,1077-1094`），cornerRadius 覆盖四处圆角（`lib.rs:846-851`），backgroundColor 按对比度整套换成另一变体的配色（`lib.rs:852-884`）。v3 改为“未设才派生”（B.6），所以迁移按下列步骤做：
1. 按上表机械映射得到源 S。
2. 用**旧解析器**对原 theme.yaml 分别解析 light、dark，得到 O_light、O_dark。
3. 用新解析器解析 S，得到 N_light、N_dark。
4. 凡是 N 与 O 不相等的字段，把 O 的值显式写进 S 的 `light:` / `dark:` 块。
5. 必须有一个 golden 测试：一组 v2 夹具（含“浅色模式选深色背景”、“accent + 显式 selectedBackground”、“cornerRadius + 显式 candidate 圆角”）迁移后，新旧解析结果在两种外观下逐字段相等。

**写回函数**：

| 函数 | 现在写什么 | 改为 |
|---|---|---|
| `write_ime_ui_settings_to_path`（`lib.rs:46-92`） | `ui`、`panel.orientation`、`font.size` | `colorScheme` 等本机设置写 theme.yaml `ui:`；accent、圆角、背景、方向、字号写入 `themes/.theme-adjustments.json`，再由 `adjusted(source, record)` 重新编译 |
| `write_theme_appearance_to_path`（`lib.rs:106`） | `ui` 外观项 | accent、圆角、背景写入 `themes/.theme-adjustments.json`，`colorScheme` 写 theme.yaml，然后重新编译 |
| IME 内的调用方：Android `KeytaoNativeBridge.writeThemeUi/writeThemeAppearance`（`flutter_app/android/app/src/main/kotlin/ink/rea/keytao_app/KeytaoNativeBridge.kt:48-60`），iOS `keytao_write_theme_ui/appearance`（`crates/keytao-ios-ime/Sources/KeyTaoIOSIME/KeyTaoIOSEngine.swift:719-727`） | 直接改 theme.yaml | 签名不变，行为随上面两个 Rust 函数改变；源文件目录与 theme.yaml 同目录，扩展可写 |

**resolved JSON 冻结**：`resolved_theme_json`（`lib.rs:893`）的现有结构不变——`version`、`ui`（含 `colorScheme`、`effectiveColorScheme` 等，macOS 用 `try decode` 读取，`ImeTheme.swift:273-276`）、`panel.maxWidth` 和 `candidate.maxWidth`（macOS 非可选，`ImeTheme.swift:108,132`）、`font.family` 为字符串（`ImeTheme.swift:89`）。**只允许追加** `mobile` 子对象。

### B.5 明暗变体

- 每个字段都可以在 `light:` / `dark:` 块里按同路径覆盖。不支持内联 `{light, dark}` 值。
- **解析顺序**（每个字段先命中先用）：`源[外观].path` → `源.path` → 内置默认 `[外观].path` → 内置默认 `.path` → B.6 派生。
- **外观推断**：源文件没有 `meta.appearance` 时：
  - 有 `dark:` 或 `light:` 块，或者基础层没有设置任何颜色字段 → `both`。
  - 否则（基础层设了颜色，但没有变体块）→ 按解析后 `pc.panel.background` 的相对亮度推断：小于 0.18 为 `dark`，否则 `light`（阈值与 `lib.rs:1080` 一致）。
- `appearance: light` 时，系统处于深色也用浅色解析结果，两个外观都**不从内置另一变体补字段**。`dark` 同理。这防止“用户只在基础层设了深色文字，到深色模式拿到内置深色背景”的混色。
- 移动端明暗判断（边框、回退底色等写死值）一律以**生效外观**为准，即 resolved JSON 新增的 `mobile.isDark`，不再按 `panel.background` 亮度猜（现状：`KeytaoKeyboardView.kt:7190-7193`、`mobile_keyboard_preview.dart:54-56`）。

### B.6 默认、继承与派生

允许部分主题。最小合法源只需 `version: 3` 和 `meta.id`、`meta.name`。

派生只在 Rust 实现一次。Kotlin `withAccentHex`（`KeytaoTheme.kt:79`）、Swift `withAccent`（`crates/keytao-ios-ime/Sources/KeyTaoIOSIME/KeyTaoIOSTheme.swift:223`）、Flutter 预览里的派生改为读取 resolved JSON 的 `mobile` 对象。

| 未设字段 | 派生自 |
|---|---|
| `pc.candidate.selectedLabelColor`、`selectedBorderColor`、`selected/pressed/hoverBackground`，`pc.modeHint.borderColor`、`foreground` | `common.accentColor`，公式同 `lib.rs:1077-1094` |
| `pc.panel` / `candidate` / `navigation` / `modeHint` 的圆角 | `common.cornerRadius` × 1、11/16、10/16、14/16 |
| `pc.panel.background` | `common.backgroundColor`（保留原 alpha）。若该外观下源未设置 `pc.candidate.foreground`，按对比度选用内置 light 或 dark 的整套前景与交互色，规则同 `lib.rs:852-884` |
| `mobile.keyboard.background` | 渐变色标的 RGBA 平均值；未设渐变或用 `[]` 关闭时取 `pc.panel.background` 混 accent 7% |
| `mobile.keyboard.key.background` | 优先取非透明的 `pc.candidate.background`（iOS 调整 alpha）；否则浅色 `#FFFFFFD2`、深色 `#2A303AAA`，iOS 分别为 `#FFFFFF94`、`#1C222A61` |
| `keyTypes.function.background`、`keyClasses.accent.background` | Rust 从背景与强调色派生柔和底色，并检查派生颜色的对比度，见 [`mobile_theme.rs`](../crates/keytao-theme/src/mobile_theme.rs) |
| `keyStates.selected.background` | 默认沿用 `pc.candidate.selectedBackground` |
| `mobile.keyboard.key.cornerRadius` | `pc.candidate.cornerRadius` × 10/11 |
| `mobile.candidateBar.*` 颜色 | `pc.candidate.*` 同名字段 |

**alpha 规则**：显式配色保留自己的 alpha。输出时，`mobile.keyboard.backgroundOpacity` 统一缩放移动端各层底色和渐变色标的 alpha，文字与阴影色保持原值。

### B.7 按键样式与选择器

`KeyStyle` 字段（都可选）：

| 字段 | 类型 |
|---|---|
| `background`、`foreground`、`hintForeground` | color |
| `backgroundGradient` | 2–3 个 color，等距排列，`[]` 关闭。同一层里渐变优先于 `background`；跨层时，最后叠加且设置了其中任一项的层生效，所以 `keyTypes.function`、`keyRows`、`keyIds` 的纯色会盖住 `key` 的渐变。未设 `background` 时取色标平均色。可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |
| `backgroundGradientAngle` | 0–360°，CSS 约定，0° 向上，默认 180° |
| `pressedBackground`、`pressedForeground` | color |
| `borderColor` | color |
| `borderWidth` | 0–2 |
| `cornerRadius` | 0–24 |
| `shadowColor` | color，基础样式默认 `#1A222C1C` |
| `shadowOffsetX` | -4–4 dp/pt，默认 0，正值向右 |
| `shadowOffsetY` | 0–4 dp/pt，基础样式默认 1.6 |
| `shadowBlur` | 0–8 dp/pt，默认 0。Android 需 API 28 或更高版本才绘制模糊 |
| `pressedShadowColor` | color，按压时使用，缺省沿用 `shadowColor` |
| `highlightColor` | color，解析为 RGBA。缺省或 alpha 为 0 时不画高光。按下且换成按下配色时不画（默认的下沉、`scale` 等）；`lift`、`glow`、`bounce` 等不换色的按键特效在按住时保留高光。`backgroundOpacity` 不缩放它。可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |
| `highlightOffsetX`、`highlightOffsetY` | -4–4 dp/pt，默认 0，正值向右、向下 |
| `highlightBlur` | 0–8 dp/pt，默认 0。Android 需 API 28 或更高版本才绘制模糊 |
| `fontScale`、`hintFontScale` | 0.8–1.3 |
| `fontWeight` | 9 档字重 |
| `pressEffect` | string，`none`、`sink`、`scale`、`bounce`、`jelly`、`lift`、`glow`、`flash`、`ripple`、`outline`、`labelPop`、`colorCycle`、`shine`、`swing`，默认 `sink`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressOverlay` | string，`none`、`ring`、`sparkle`、`confetti`、`stars`、`bubble`、`wave`、`ink`、`charFly`、`firework`、`snow`、`petals`、`hearts`、`coins`、`lanterns`、`bolt`、`pixels`，默认 `none`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressNeighbors` | string，`none`、`avoid`、`shrink`、`domino`、`shake`、`lightWave`、`rainbowWave`，默认 `none`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressDuration` | number，0–200 ms，默认 80 ms，超出范围时取最近边界。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressEffectColor` | color，采用 [B.8](#b8-颜色尺寸字体) 的颜色格式，解析为 RGBA。启用特效时默认取当前外观的强调色。可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |
| `motion.keyPressDuration` | number，0–250 ms，默认 95 ms（0 为关闭）。按键按压/抬起过渡时长，采用非线性缓动 `cubic-bezier(0.22, 1.0, 0.36, 1.0)` |
| `motion.panelTransitionDuration` | number，0–500 ms，默认 220 ms（0 为关闭）。面板展开/切换过渡时长，默认非线性缓动 |
| `motion.tabSwitchDuration` | number，0–400 ms，默认 180 ms（0 为关闭）。顶部标签与符号分类切换时长，默认非线性缓动 |
| `motion.popupEnterDuration` | number，0–350 ms，默认 140 ms（0 为关闭）。长按候选弹窗入场时长，默认非线性缓动 |

**叠加顺序（低 → 高）**：`key` → `keyTypes.function` 或 `keyTypes.character` → `keyRows.<行号>` → `keyTypes.space/enter/backspace/shift` → `keyClasses.accent` → `keyIds.<键值>` → `keyStates.selected` → `keyStates.shiftOn`。高层只覆盖自己设置了的字段。每层都可以在 `light:` / `dark:` 中覆盖。布局 `keyGroups` 的配色仍在最后叠加。

`key`、`keyTypes` 和 `keyClasses` 都接受完整的阴影字段。`keyStates` 只覆盖颜色，支持 `shadowColor`、`pressedShadowColor` 和 `highlightColor`，偏移和模糊值沿用前面叠加出的样式。移动端候选项、工具栏按钮和按键预览气泡使用同一套阴影绘制逻辑。候选项和工具栏按钮绘制阴影时用基础 `key` 的阴影，气泡用对应键的样式及按下色。

**按键类型**：按**当前模式下生效的 action** 决定（与 `actionForMode` 一致，`KeytaoKeyboardView.kt:6999`；字段来源 `action`/`ascii_action`，`mobile_layout.rs:67-70,81`）。`MobileCommand.type` 是自由字符串（`mobile_layout.rs:132-139`），映射：
- `function`：`mode`、`keyboardMode`、`space`、`enter`、`backspace`（即现行柔和强调集合，`KeytaoKeyboardView.kt:7000-7011`，`KeyTaoIOSKeyboardView.swift:6816-6828`）
- `space`、`enter`、`backspace`：各自类型；未设字段继承 `function`
- `shift`：未设字段继承 `character`
- `character`：其余所有类型，包括 `input`、`directInput`、无 action、`openPage`、`floating`、`reset`、`nextInputMethod` 和任何未知类型

**内置键类（v1 只允许该类名，其他类名忽略并报告）**：
- `accent`：键的 `style == "accent"`（`mobile_layout.rs:77`）。

**行与单键（只覆盖颜色，字段同 `keyStates`）**：
- `keyRows."0"`–`"7"`：行号是布局 JSON 中 `rows` 的下标，只作用于字母层中键值为单个 `a`–`z` 或 `0`–`9` 的字符键（键值取法同 `keyIds`），不含 Shift。`，`、`。`、方向键等其他字符键，功能键、自动加入的数字行和其他层都不受影响。
- `keyIds.<键值>`：键值取当前模式下的 value（英文模式优先 `asciiValue`），缺省时取 label。只接受 `a`–`z` 和 `0`–`9`。
- 其他行号、键值和非颜色字段都会忽略并写入导入报告。

**状态**：
- `keyStates.selected`：键处于选中态时。
- `keyStates.shiftOn`：**只作用于 shift 键本身**。
- 原有按压反馈使用 `pressedBackground`、`pressedForeground` 和 `pressedShadowColor`。配置按键特效后的换色规则见下文。

#### 按键特效规则与常量

每个键可以同时使用一个键帽、一个叠加和一个邻键特效。将字段直接写在 `key`、`keyTypes.*` 或 `keyClasses.*` 里，根层、浅色和深色均可设置。省略字段会沿用前一层的值，使用 `none` 可关闭继承的对应特效。空格、回车、退格继承 `function`，Shift 继承 `character`，键类可再覆盖键型。`keyStates.*`、`keyRows`、`keyIds` 只能改特效色。

三个枚举区分大小写，非法值从源移除并写入导入报告。缺少时长时使用 80 ms，导入时丢弃非数值和 NaN。编译后的样式如果包含未知特效值，绘制时键帽回退到 `sink`，叠加和邻键回退到 `none`。编译样式的时长也限制在 0–200 ms，缺省或 NaN 使用 80 ms。

每个外观各自判断是否设置了 `pressEffect`、`pressOverlay`、`pressNeighbors` 或 `pressDuration`，其中任一字段生效且基础 `key.pressEffectColor` 缺省时，会补入该外观的强调色。键型、键类和状态仍可覆盖特效色，`shiftOn` 可继承 `keyClasses.accent` 的特效色。特效色保留自身 alpha，`backgroundOpacity` 不缩放它。缺少特效色时，依赖该颜色的特效跳过绘制。

`none`、`sink` 和 `scale` 按住时切换到按下底色和前景色。`none` 只取消键帽动画，若希望按下时颜色也保持一致，可把按下色设为对应的原色。`ripple` 用 `pressedBackground` 绘制圆形涟漪并切换前景色，`colorCycle` 只给底色着色。其余键帽特效保留原底色（含渐变）和前景色。

设置 `pressDuration: 0` 或开启系统「减少动态效果」时，已配置特效的键按住时即刻换色，全部动画停用。Android 动画时长缩放为 0 时行为相同，非零缩放乘到时长后仍受特效时长上限约束。没有配置四个动画字段的主题沿用原来的反馈。Flutter 只在键盘编辑器的测试模式播放特效。

特效不作用于堆叠键、工具栏、候选、按键预览气泡或备用键面板。叠加特效画在键盘内容上方。安卓上还盖过预览气泡和备用键面板，iPhone 上在它们下面。分类符号层只禁用邻键特效和 `wave` 的键帽下沉，展开候选面板或打开功能面板时暂停全部特效。

`bubble` 和 `charFly` 在普通输入命令派发后显示命令解析所得的单个字素簇，取值包含滑动等操作对键值的影响。它们不显示选中候选后由 Rime 上屏的文本，组合键和备用键面板也不触发。Flutter 测试模式使用松手时的单字素键面标签。`charFly` 需要可见的候选栏。

iOS 26 玻璃键的绘制约定保留 `ripple`（玻璃着色强度乘 0.48）、`colorCycle`（玻璃着色）、`flash`、`outline`、`labelPop`、`shine`、全部叠加特效、`shake`、`lightWave` 和 `rainbowWave`。`sink`、`scale`、`bounce`、`jelly`、`lift`、`glow`、`swing` 及邻键位移或缩放（包括 `wave` 下沉）在玻璃键上不生效。

以下尺寸为逻辑像素，`D` 为按压时长，单位是毫秒。`p` 为按压进度，`r` 为释放进度，`t` 为对应特效的动画进度，三个进度均取 0–1。

- 缓出函数 `e(t)` 为 `cubic-bezier(0.22, 1.0, 0.36, 1.0)`（iPhone 上原有的键帽和邻键特效用 `1 − (1 − t)³`），回弹函数为 `back(t) = 1 + 2.70158(t − 1)³ + 1.70158(t − 1)²`。
- 单次动画通用时长为 `L(m) = clamp(m × D, 120, 600)`，`m ≤ 3`；飞行类叠加粒子时长为 `F = clamp(5D, 480, 900)`。`domino` 的下限为 160 ms，其他专用时长见表。零时长关闭动画，所有时长下限都不生效。
- 调色函数 `tone(c, Δh, w)`：将特效色 `c` 的色相旋转 `Δh°`（按正模落入 `[0, 360)`，保留原 alpha），再向纯白 `#FFFFFFFF` 线性插值比例 `w`（缺省 `w = 0`）。
- 固定抖动表 `J = [.12, .83, .45, .67, .29, .91, .05, .58, .36, .74, .18, .97]`，粒子 `i` 使用索引 `(i + pressCounter) % 12`。`pressCounter` 是该键盘视图的按压计数。
- 原点是触点，滑到另一个键时取重新命中时的触点。`d` 是原点到目标键中心的距离，`R_kb` 是原点到键盘最远角的距离，`w`、`h` 是触发键的宽、高。键帽每侧最多扩张 6 个逻辑像素，附加阴影另计。

| 键帽特效 | 绘制规则 |
|---|---|
| `none` | 保持几何尺寸和位置，按住时换色 |
| `sink` | 向下移动 `d × e(p)`，其中有硬阴影（`shadowBlur == 0` 且 `shadowOffsetY > 0`）时 `d = max(1, shadowOffsetY)`，其余情况 `d = 1`；硬阴影随下沉缩入键帽底部直至完全消失，按下和恢复各用 `D` |
| `scale` | 绕键心缩放至 `1 − 0.08 × e(p)`，可逆且无过冲，按下和恢复各用 `D` |
| `bounce` | 按下时缩放至 `1 − 0.10 × e(p)`，松开后用 `back(r)` 从当前缩放值插值回 1，时长 `D`，约过冲 1% |
| `jelly` | `clamp(2D, 200, 400)` 内依次到达 0%、30%、50%、70%、100% 的横纵缩放 `(1,1)`、`(1.18,.82)`、`(.9,1.1)`、`(1.05,.95)`、`(1,1)`。各轴缩放上限为 `1 + 12 / 该轴尺寸` |
| `lift` | 上移 `3 × e(p)`，叠加 `#00000040` 阴影，向下偏移 `3 × e(p)`，模糊 6 |
| `glow` | 叠加特效色阴影，偏移 0、模糊 8，alpha 乘 `e(p)`，松手后在 `D` 内淡出 |
| `flash` | 从按下开始在标签之上绘制按键轮廓内的特效色，alpha 乘 `0.6 × (1 − t)`，时长 `L(1.6)` |
| `ripple` | 以触点为圆心绘制按下底色，裁切到键帽轮廓。半径为 `R × e(p)`，`R` 为触点到键帽最远角的距离。松开后在 `D` 内扩张到 `R` 并淡出，再按会替换旧涟漪 |
| `outline` | 特效色内描边宽 `2.5 × e(p)`，松手后在 `D` 内淡出 |
| `labelPop` | 仅标签缩放 `1 + k × (min(1.45, 1 + 12/w) − 1)` 并上移 `3k`，`k = sin(πt)`，时长 `clamp(2D, 120, 400)` |
| `colorCycle` | 按住时将特效色色相旋转 `47° × pressCounter` 后作为底色，松开后在 `clamp(3D, 300, 600)` 内插值回底色 |
| `shine` | 宽 `band = max(14, 0.45w)`、高 `h` 的倾斜光带（横向斜切 `−0.35`）裁切在键帽圆角轮廓内，中心横坐标由 `−band` 按 `e(t)` 扫至 `w + band`；水平渐变色标为特效色 alpha 依次乘 `0`、`0.75`、`0`，时长 `L(2.6)` |
| `swing` | 绕键心按等距关键帧 `[0, −6, 5, −3, 1.5, 0]°` 摇摆，时长 `clamp(3D, 240, 480)`，iPhone 上长键两端位移最多约 12 逻辑像素 |

| 叠加特效 | 绘制规则 |
|---|---|
| `none` | 关闭叠加 |
| `ring` | 键帽圆角矩形从 1 倍扩大到 1.7 倍，特效色描边保持 2，alpha 从 0.9 降到 0，时长 `L(1.8)` |
| `sparkle` | 8 个半径为 3 的特效色圆点沿 `i × π/4 + 0.5J` 飞出 `(30 + 22J) × e(t)`，缩至 0.5 倍并淡出，时长 `L(2.2)` |
| `confetti` | 12 个 5×9 的矩形径向飞出，再下落 18，旋转 `J × 360°`。固定调色板为 `#FF6FA5`、`#3CCFA8`、`#FFC93C`、`#6C8CFF`、`#B98CFF`，时长 `L(2.2)` |
| `stars` | 5 颗四角星路径，横向偏移为 `(J[(i + c) % 12] − 0.5) × 1.8w`，纵向偏移为 `(J[(2i + c + 8) % 12] − 0.5) × 1.6h`，其中 `c` 为按压计数。尺寸为 `10 + 8 × J[(i + c) % 12]`。alpha 在各自进度 30% 时达到峰值，再淡出。缩放从 0.2 到 1，旋转 90°。每颗延迟 `40 × i`，各持续 `max(120, L(2.4) − 160)` |
| `bubble` | 特效色字形以主题字体、字号 18 显示，上升 40，缩放从 1 到 1.4，逐渐淡出，时长 `L(3)` |
| `wave` | 以触点为圆心，线宽 3，半径从 0 线性增至 `R_kb`，alpha 从 0.8 降到 0，时长 `L = L(3)`。其他键在 `(d/R_kb) × max(0, L − 180 ms)` 后开始缩至 0.94 倍，缩小与恢复各用 90 ms |
| `ink` | 3 个旋转的椭圆，尺寸 `w × (0.9 + 0.7J)`，长宽比 0.8–1.2。缩放在 `L(2.4)` 内从 0.2 到 1.3，alpha 在 `L(3)` 内从 0.35 淡出 |
| `charFly` | 特效色字形用 `e(t)` 从键心飞到候选栏固定位置 `(20, barH/2)`，其中 `barH` 是候选栏高度。缩至 0.6 倍并淡出，时长 `L(2.5)` |
| `firework` | 顶点为 `(x₀, max(18, y₀ − 54))`，时长 `F`。前 26% 进度内按 `up = e(t/0.26)` 上升绘制 `tone(c, 0, 0.4)` 尾迹线，线宽 `2.4`、尾长 `14(1 − up) + 3`（圆头圆角）；后 74%（`q = (t − 0.26)/0.74`）从顶点沿 `i × π/6 + 0.35J[i]` 炸开 12 条射线，最远距离 `(30 + 20J[i]) × e(q)`，尾端取 `mix(0.25, 0.8, q)` 倍距离，下落 `12q²`，线宽由 `2.8` 线性降至 `1`，颜色按 `i % 3` 取 `tone(c, [0, 0, 42], [0, 0.5, 0.1])`，alpha 乘 `1 − q²` |
| `snow` | 8 片 6 瓣分叉雪花（主枝长 1，在半径 0.5 处向两侧分叉至 `(0.76, ±0.26)`），时长 `F`。第 `i` 片进度 `p = (t − 0.05 × ((3i) % 8)) / 0.65`（仅 `0 < p < 1` 绘制），尺寸 `s = 5 + 7J[3i + 4]`，偏移 `((i/7 − 0.5) × 104 + 12(J[i] − 0.5) + 5 sin(2π(p + J[i])), −34 + 26J[2i + 5] + (40 + 26J[i])p)`，旋转 `J[i]π + 1.2p` 弧度，特效色圆头描边宽 `1.5`（局部 `1.5/s`），alpha 在 `p < 0.2` 从 0 增至 1，其余取 `min(1, (1 − p)/0.4)` |
| `petals` | 8 片顶端带缺口的花瓣路径（底尖 `(0, 0.5)`，左右三次贝塞尔控制点 `(±0.62, 0.15)`、`(±0.5, −0.45)`，顶缺口 `(−0.14, −0.5) → (0, −0.36) → (0.14, −0.5)`），时长 `F`。尺寸 `s = 10 + 5J[3i + 4]`，先沿 `i × π/4 + 0.6J[i]` 飞出 `(20 + 22J[i]) × e(min(1, 2.2t))`，再叠加 `(26t, 46t² + 4 sin(2π(t + J[i])))`；翻转 `f = cos(2π(1.1t + J[i]))`，横缩放取 `|f| < 0.3 ? 0.3s : fs`、纵缩放 `s`，旋转 `2πJ[i] + 2.6t` 弧度；颜色按 `i % 3` 取 `tone(c, 0, [0, 0.35, 0.15])`，`t ≥ 0.6` 后按 `(1 − t)/0.4` 淡出 |
| `hearts` | 6 颗心形路径（底尖 `(0, 0.46)`，左右对称双段三次贝塞尔经 `(±0.75, −0.06)`、`(±0.48, −0.56)`、`(±0.2, −0.46)`、`(±0.08, −0.42)`、`(0, −0.3)` 汇至顶凹 `(0, −0.22)`），时长 `F`。每颗延迟 `40i` ms、持续 `F − 200` ms（仅 `0 < p < 1` 绘制），尺寸 `(11 + 8J[3i + 4]) × clamp(back(min(1, p/0.3)), 0, 1.3)`，偏移 `((i/5 − 0.5) × 70 + 5 sin(2π(p + J[i])), −6 − (34 + 30J[i])e(p))`，旋转 `0.8(J[i] − 0.5)` 弧度；颜色按 `i % 2` 取 `tone(c, 0, [0, 0.3])`，`p ≥ 0.55` 后按 `(1 − p)/0.45` 淡出 |
| `coins` | 5 枚方孔古铜钱（奇偶填充：半径 `0.5`、`0.41`、`0.36` 三个同心圆加 `[−0.13, 0.13]²` 中心方孔），时长 `F`。尺寸 `s = 17 + 5J[3i + 4]`，抛物线 `arc = (t − 0.4)/0.4`，偏移 `(((i/4 − 0.5) × 128 + 14(J[i] − 0.5))e(min(1, 1.3t)), −(30 + 30J[i])(1 − arc²))`；翻转 `f = cos(2π(1.6t + J[i]))`，横缩放 `s × max(0.18, |f|)`、纵缩放 `s`，旋转 `0.7(J[i] − 0.5)` 弧度；`f > 0` 用 `tone(c, 0, 0.25)` 否则用原色，`t ≥ 0.65` 后按 `(1 − t)/0.35` 淡出 |
| `lanterns` | 3 盏灯笼（顶盖 `[−0.2, −0.5, 0.2, −0.38]`、灯身椭圆 `[−0.5, −0.4, 0.5, 0.32]`、底托 `[−0.2, 0.3, 0.2, 0.42]`、穗子 `[−0.04, 0.42, 0.04, 0.72]`），时长 `F`。尺寸 `s = 19 + 7J[3i + 4]`，偏移 `((i/2 − 0.5) × 78 + 3 sin(2π(t + J[i])), −4 − (30 + 32J[i])e(t))`，摆角 `0.12 sin(2π(t + J[i]))` 弧度，透明度 `a` 在 `t < 0.15` 淡入、`< 0.6` 为 `1`、其余 `(1 − t)/0.4`；依次绘制半径 `1.15s` 与 `0.8s` 的光晕（`tone(c, 25, 0.2)`，alpha 乘 `0.12a`）、特效色灯身（alpha 乘 `a`）与中心上移 `0.04s` 的 `0.42s × 0.5s` 亮芯椭圆（`tone(c, 30, 0.6)`，alpha 乘 `0.75a`） |
| `bolt` | 4 条 5 段折线电光，时长 `clamp(2D, 200, 360)`。步进 `step = ⌊age/55⌋`，闪烁系数 `[1, 0.45, 0.95, 0.3, 0.7, 0.4, 0.2][min(step, 6)]`；第 `i` 条方向 `i × π/2 + 1.1J[i + step]`、长度 `34 + 26J[2i + step + 1]`，第 `k = 1..4` 节点向法向交替偏移 `(−1)^(k+1) × (3 + 6J[i + k + step])`，`k = 5` 归零；先画线宽 `6` 的特效色光晕（alpha 乘 `0.32 × flicker`），再画线宽 `2` 的 `tone(c, 0, 0.65)` 电芯（alpha 乘 `flicker`），均圆头圆角 |
| `pixels` | 12 颗像素方块，时长 `L(3)`。边长 `J[i] > 0.5 ? 8 : 5`，沿 `i × π/6 + 0.5J[i]` 飞出 `(28 + 26J[i])e(t)` 并下落 `16t²`，中心对齐到 `4` 逻辑像素网格；颜色按 `i % 4` 取 `tone(c, [0, 60, 180, −60])`，alpha 按 4 阶递减 `1 − ⌊4t⌋/4` |

| 邻键特效 | 绘制规则 |
|---|---|
| `none` | 关闭邻键特效 |
| `avoid` | 半径 `R = 2.1 × min(w,h)` 内的键沿原点到键心方向推出 `7f`，`f = 1 − d/R`。推出用 `max(D, 60)`，恢复用 `D`，按住不会延长动画。每键位移合计最多 7，Android 还受横向键距限制 |
| `shrink` | 沿用 `avoid` 的范围、衰减和时间，绕各自键心缩至 `1 − 0.12f`，合成缩放至少为 0.88 |
| `domino` | `L = clamp(3D, 160, 600)`，每个其他键延迟 `(d/R_kb) × 0.6L` 后开始，持续 `0.4L`。竖向偏移在起点、40%、终点依次为 0、−6、0 |
| `shake` | 键盘内容横向偏移依次为 `[0, −4, 4, −3, 2, 0]`，时长 `clamp(1.6D, 180, 600)`。只在按下时启动，连发不触发 |
| `lightWave` | 需存在特效色，时长 `L = clamp(5D, 400, 900)`，绘制在键帽之上、叠加粒子之下。对键盘全部键（含触发键）按归一化距离 `d = clamp(dist/R_kb, 0, 1)` 计算波前进度 `k = (age − 0.6Ld)/(0.4L)`（仅 `0 < k < 1` 绘制），强度 `a = sin(πk)(1 − 0.45d)`；特效色填充键帽圆角矩形（alpha 乘 `0.34a`）并内缩 `0.75` 绘制线宽 `1.5` 的描边（alpha 乘 `a`） |
| `rainbowWave` | 几何、时序与强度同 `lightWave`，基色改为按距离与按压计数 `c` 计算的满明度彩虹色 `HSV(h = (330d + 47c) % 360, s = 0.78, v = 1)`（不透明基色分别乘 `0.34a` 和 `a` 绘制填充与描边） |

预览中每个键最多一个键帽状态。平台的状态上限为 iOS 4 个、Android 8 个，满时结束最早进入释放阶段的状态，全部按住时新按键使用普通 `sink`。叠加特效同时最多 6 组、72 个图元，超出时移除最早的一组。`lightWave` 和 `rainbowWave` 共用上限，同时最多保留 2 道光浪，超出时移除最早的一道，触发时跳过 `wave` 的键帽下沉。`wave` 和 `domino` 各只保留最新一次，`shake` 从头重播且位移不叠加，`avoid` 和 `shrink` 每键最多叠加两个脉冲。全键盘动效适合放在回车、空格或退格，字符键也可配置。

**角标提示内缩（圆角避让）**：当键帽圆角较大（如胶囊键帽）时，角落里的小提示字按如下公式向内缩进，避免被圆角裁切：

- `e = max(0, min(cornerRadius, keyWidth / 2) − 8)`
- `x = 5 + e × 0.45`（距左/右边距）
- `y = 3 + e × 0.18`（距上/下边距）

### B.8 颜色、尺寸、字体

- **颜色**：`#RGB`、`#RRGGBB`、`#RRGGBBAA`（RGBA 顺序，`crates/keytao-theme/default-theme.yaml:27`）或 `transparent`。大小写不敏感，导出统一大写 8 位。
- **尺寸**：逻辑像素（Apple pt、Android dp、Windows/Linux DIP）。
- **字体族**：规范形式是逗号分隔字符串，例如 `"PingFang SC, Microsoft YaHei UI"`。解析时也接受字符串数组，拼接成逗号分隔字符串。resolved JSON 永远输出字符串。最多 8 项，每项最多 64 字符。
- **字重**：9 档全部保留，平台不支持时向下取最近一档。

桌面候选框和中英文模式提示共用 `pc.panel.backgroundImage`。候选框的图片透明度取自 `pc.panel.background` 的 alpha，模式提示取自 `pc.modeHint.background` 的 alpha。移动键盘用 `mobile.keyboard.backgroundImage`。内置背景以 PNG 随 App 提供（共 12 张，存放在 `crates/keytao-theme/backgrounds/`），图片 ID 是原图去掉 `.png` 后的文件名，包括 `ridge-day`、`ridge-day-panel`、`ridge-night`、`ridge-night-panel`、`sky-day`、`sky-day-panel`、`sky-night`、`sky-night-panel`、`leaves-day`、`leaves-day-panel`、`leaves-night`、`leaves-night-panel`。旧版已安装到用户目录 `theme-backgrounds/` 的历史配图（`ink-mist`、`tidal-blue`、`dune-light`）仍可被用户副本读取，但不再随 App 捆绑，导出、分享和同步时按用户自选图片处理。两个图片字段都可在 `light`、`dark` 中分别覆盖，空字符串清除该外观继承的图。

编辑器的「导入图片」接受 PNG、JPEG 和 WebP，最大 24 MiB、6400 万像素。导入会按比例缩至最长边 1600 像素以内，保存为用户数据目录下的 `theme-backgrounds/custom-<SHA-256>.png`。哈希取自转换后的 PNG。分享串和导出的主题 JSON 携带图片 ID；跨设备使用自选图片时，还需带上该 PNG，或在目标设备的编辑器里重新选择照片。

图片居中裁切铺满，按对应 `background` 颜色的 alpha 显示。桌面候选高亮的透明度由 `pc.candidate.selectedBackground` 独立控制。手机可将 `mobile.candidateBar.background` 和 `itemBackground` 设为透明或半透明，让候选项下方露出键盘图片。整体不透明度乘到键盘、键帽、工具栏和候选栏各自的背景 alpha 上，文字与图标保留原色。

横排候选之间的细竖线、竖排候选之间的细横线，均由 `pc.candidate.separatorVisible` 控制。带背景图的示例配方默认关闭分隔线，靠间距和选中底色区分词条。需要显示时可单独打开，并用八位颜色指定线条透明度。下面的片段将重新开启时的线色设为大约 13% 不透明度。

```yaml
version: 3
meta: { id: example.image-separators, name: 背景图与候选分隔线 }
pc:
  panel:
    backgroundImage: dune-light
  candidate:
    separatorVisible: false
light:
  pc:
    candidate: {separatorColor: "#593C3220"}
dark:
  pc:
    candidate: {separatorColor: "#F5CFB320"}
```

### B.9 默认值单一来源

`crates/keytao-theme/default-theme.yaml` 是唯一真源，Rust 已嵌入并总是先应用它（`lib.rs:39,792`）。
- Android `KeytaoImeTheme.fallback()`（`KeytaoTheme.kt:95`）和 iOS `fallback`（`KeyTaoIOSTheme.swift:158`）改为调用一次 Rust resolve（路径全传 nil；Android 走 `KeytaoNativeBridge.resolveThemeJson`，`KeytaoNativeBridge.kt:37`；iOS 走 `keytao_resolve_theme_json_with_system_scheme`，`KeyTaoIOSTheme.swift:274`）。
- 只在 FFI 失败时用硬编码常量。这些常量由脚本从 YAML 生成，并有一个一致性测试比对生成结果与 YAML。
- 漂移修正：注释色、accent（`#4A8DF6`，替换回退里的 `#3B73D9`）以 YAML 为准。

### B.10 解析、未知字段与版本

**导入解析**：先解析成 `serde_json::Value`，逐字段校验类型与取值，合法的字段组装成 Partial，非法字段丢弃并写入导入报告。不直接用 `Deserialize` 结构体，因为现有结构体任一字段类型错误都会让整份文档失败（`lib.rs:798`）。
必须有一个测试：同一主题里一个坏颜色加一个好颜色，好颜色保留。

| 情况 | 处理 |
|---|---|
| 未知字段 | 忽略并报告；源文件落盘时原样保留 |
| `version` 等于 3 | 正常解析 |
| `version` 大于 3 | 拒绝导入，提示更新 App，不保存 |
| `version` 小于等于 2 或缺失 | 拒绝导入（v2 只来自本机 theme.yaml，走 B.4 迁移） |
| 字段类型错误、颜色不合法 | 丢弃该字段并报告。fail closed：非法值从不当作“不限制” |

### B.11 校验上限

- 数值：按 Rust 校验范围 clamp 并报告（A 表）。
- 字符串：`meta.name`、`meta.author` 最多 64 个字素簇；`labelSuffix`、`chineseText`、`englishText` 最多 4 个字素簇。
- 结构：canonical JSON 最多 64 KiB，嵌套深度最多 8。
- 可读性：前景与背景对比度低于 3:1 时只警告。按键底色 alpha 为 0 允许（命中区域由几何决定）。

### B.12 安全与 id

主题是不可信输入。
- 不执行脚本或表达式，不做网络访问。
- 背景图仅接受上述内置 ID、`custom-` 加 64 位小写十六进制哈希，或用于清除的空字符串。读取基于本机资源目录；源文件里的绝对路径和 URL 都不能充当图片 ID。
- `meta.name`、`meta.author`：去掉控制字符和 bidi 覆盖字符（U+202A–U+202E、U+2066–U+2069），按纯文本渲染，不自动识别链接。
- `meta.id`：正则 `^[a-z0-9][a-z0-9_-]*(\.[a-z0-9_-]+)*$`，长度 3–64；并拒绝任一点分段等于 Windows 保留名（`con`、`prn`、`aux`、`nul`、`com1`–`com9`、`lpt1`–`lpt9`）。文件名直接用 id。
- 解压后上限 64 KiB，超出立即中止。
- 导入永远不写 theme.yaml 的 `ui:` 本机设置。

### B.13 JSON Schema 草图

Schema 只描述类型和结构，**不写数值上下限**（范围由 `sanitized()` clamp，严格校验器会把 clamp 变成拒绝），也不写 `additionalProperties: false`（未知字段只报告）。

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "required": ["version", "meta"],
  "properties": {
    "version": { "const": 3 },
    "meta": {
      "type": "object",
      "required": ["id", "name"],
      "properties": {
        "id": { "type": "string", "pattern": "^[a-z0-9][a-z0-9_-]*(\\.[a-z0-9_-]+)*$" },
        "name": { "type": "string" },
        "author": { "type": "string" },
        "appearance": { "enum": ["both", "light", "dark"] }
      }
    },
    "common": { "$ref": "#/$defs/common" },
    "pc": { "type": "object", "description": "font/panel/candidate/navigation/modeHint, fields as table A.2" },
    "mobile": { "$ref": "#/$defs/mobile" },
    "light": { "$ref": "#/$defs/variant" },
    "dark": { "$ref": "#/$defs/variant" }
  },
  "$defs": {
    "color": { "type": "string", "pattern": "^(transparent|#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}))$" },
    "imageId": { "type": "string", "pattern": "^(|(ridge|sky|leaves)-(day|night)(-panel)?|ink-mist|tidal-blue|dune-light|custom-[0-9a-f]{64})$" },
    "weight": { "enum": ["ultralight", "thin", "light", "regular", "medium", "semibold", "bold", "heavy", "black"] },
    "common": {
      "type": "object",
      "properties": {
        "accentColor": { "$ref": "#/$defs/color" },
        "backgroundColor": { "$ref": "#/$defs/color" },
        "cornerRadius": { "type": "number" },
        "font": { "type": "object", "properties": {
          "family": { "oneOf": [ { "type": "string" }, { "type": "array", "items": { "type": "string" } } ] },
          "weight": { "$ref": "#/$defs/weight" } } }
      }
    },
    "keyStyle": {
      "type": "object",
      "properties": {
        "background": { "$ref": "#/$defs/color" },
        "foreground": { "$ref": "#/$defs/color" },
        "hintForeground": { "$ref": "#/$defs/color" },
        "pressedBackground": { "$ref": "#/$defs/color" },
        "pressedForeground": { "$ref": "#/$defs/color" },
        "borderColor": { "$ref": "#/$defs/color" },
        "borderWidth": { "type": "number" },
        "cornerRadius": { "type": "number" },
        "shadowColor": { "$ref": "#/$defs/color" },
        "shadowOffsetY": { "type": "number" },
        "shadowBlur": { "type": "number" },
        "pressedShadowColor": { "$ref": "#/$defs/color" },
        "fontScale": { "type": "number" },
        "hintFontScale": { "type": "number" },
        "fontWeight": { "$ref": "#/$defs/weight" },
        "pressEffect": { "enum": ["none", "sink", "scale", "bounce", "jelly", "lift", "glow", "flash", "ripple", "outline", "labelPop", "colorCycle", "shine", "swing"] },
        "pressOverlay": { "enum": ["none", "ring", "sparkle", "confetti", "stars", "bubble", "wave", "ink", "charFly", "firework", "snow", "petals", "hearts", "coins", "lanterns", "bolt", "pixels"] },
        "pressNeighbors": { "enum": ["none", "avoid", "shrink", "domino", "shake", "lightWave", "rainbowWave"] },
        "pressDuration": { "type": "number" },
        "pressEffectColor": { "$ref": "#/$defs/color" }
      }
    },
    "mobile": {
      "type": "object",
      "properties": {
        "keyboard": {
          "type": "object",
          "properties": {
            "background": { "$ref": "#/$defs/color" },
            "backgroundImage": { "$ref": "#/$defs/imageId" },
            "backgroundGradient": { "type": "array", "items": { "$ref": "#/$defs/color" }, "oneOf": [
              { "maxItems": 0 }, { "minItems": 2, "maxItems": 3 } ] },
            "backgroundGradientAngle": { "type": "number" },
            "backgroundOpacity": { "type": "number" },
            "pageBackground": { "$ref": "#/$defs/color" },
            "key": { "allOf": [ { "$ref": "#/$defs/keyStyle" }, { "properties": {
              "swipeHintForeground": { "$ref": "#/$defs/color" },
              "swipeHintVisible": { "type": "boolean" } } } ] },
            "keyTypes": { "type": "object",
              "propertyNames": { "enum": ["character", "function", "space", "enter", "backspace", "shift"] },
              "additionalProperties": { "$ref": "#/$defs/keyStyle" } },
            "keyClasses": { "type": "object",
              "propertyNames": { "enum": ["accent"] },
              "additionalProperties": { "$ref": "#/$defs/keyStyle" } },
            "keyStates": { "type": "object",
              "propertyNames": { "enum": ["selected", "shiftOn"] },
              "additionalProperties": { "type": "object",
                "propertyNames": { "enum": ["background", "foreground", "hintForeground", "pressedBackground", "pressedForeground", "borderColor", "shadowColor", "pressedShadowColor", "pressEffectColor"] },
                "additionalProperties": { "$ref": "#/$defs/color" } } },
            "toolbar": { "type": "object" },
            "floating": { "type": "object" },
            "keyInsetX": { "type": "number" },
            "keyInsetY": { "type": "number" },
            "enterIcon": { "type": "boolean" },
            "bubble": { "type": "object" }
          }
        },
        "candidateBar": { "type": "object" }
      }
    },
    "variant": {
      "type": "object",
      "properties": { "common": { "$ref": "#/$defs/common" }, "pc": { "type": "object" }, "mobile": { "$ref": "#/$defs/mobile" } }
    }
  }
}
```

### B.14 完整示例

```yaml
version: 3
meta:
  id: rea.mint-glass
  name: 薄荷玻璃
  author: rea
  appearance: both

common:
  accentColor: "#2BB38A"
  cornerRadius: 14
  font:
    family: "PingFang SC, Microsoft YaHei UI, Noto Sans CJK SC"
    weight: medium

pc:
  font: { size: 19, labelSize: 14, commentSize: 15, preeditSize: 14 }
  panel:
    orientation: horizontal
    background: "#F4FBF8F0"
    borderColor: "#B5D8CB"
    borderWidth: 1
    paddingX: 10
    paddingY: 8
    gap: 6
    shadow: true
  candidate:
    foreground: "#1F3A31"
    selectedForeground: "#0E2A21"
    selectedBackground: "#D3F1E6"
    labelColor: "#7FA597"
    commentColor: "#4B6B60"
    labelSuffix: "."
  modeHint:
    background: "#1F5C4A"
    foreground: "#FFFFFF"
    chineseText: 中
    englishText: A

mobile:
  keyboard:
    background: "#E7F3EE"
    key:
      background: "#FFFFFFE0"
      foreground: "#1F3A31"
      hintForeground: "#7FA597"
      borderColor: "#00000014"
      borderWidth: 1
      cornerRadius: 9
      shadowColor: "#0000001F"
      shadowOffsetY: 1
    keyTypes:
      function: { background: "#CFE7DD" }
      enter: { background: "#2BB38A", foreground: "#FFFFFF" }
    keyClasses:
      accent: { background: "#2BB38A", foreground: "#FFFFFF" }
    keyStates:
      shiftOn: { background: "#2BB38A", foreground: "#FFFFFF" }
    toolbar: { foreground: "#4B6B60", selectedForeground: "#2BB38A" }
  candidateBar:
    background: transparent
    showComment: true

dark:
  pc:
    panel: { background: "#13201CF0", borderColor: "#2E4A40" }
    candidate:
      foreground: "#E3F2EC"
      selectedForeground: "#FFFFFF"
      selectedBackground: "#1F5C4A"
      labelColor: "#7FA597"
      commentColor: "#A9C7BC"
  mobile:
    keyboard:
      background: "#101A17"
      key: { background: "#24352FCC", foreground: "#E3F2EC", borderColor: "#FFFFFF14" }
      keyTypes:
        function: { background: "#1C2B26" }
```

---

## 使用说明

每段 YAML 都可以保存为用户数据目录下的 `themes/<meta.id>.yaml`，再从主题库的「DIY」选用。每个主题使用独立的 `meta.id`。

### 按键发光

把 `shadowOffsetY` 设为 0，并搭配非零的 `shadowBlur` 和带颜色的 `shadowColor`，即可在键帽周围画出光晕。按住时使用 `pressedShadowColor`，Android 仅在 API 28 及以上支持模糊。

```yaml
version: 3
meta: { id: example.glow, name: 蓝紫光晕, appearance: both }
mobile:
  keyboard:
    key:
      shadowOffsetY: 0
      shadowBlur: 6
      shadowColor: "#267BFF99"
      pressedShadowColor: "#B437EECC"
```

### 按键特效

在 `key` 配置基础特效，再用 `keyTypes` 给指定键型叠加不同特效。在键盘编辑器切到「效果测试」即可查看。下面的配方让键帽在按下时发光，并为回车额外画出扩散的圆角描边。

```yaml
version: 3
meta: { id: example.press-glow, name: 发光键帽与回车光环, appearance: both }
mobile:
  keyboard:
    key: { pressEffect: glow, pressDuration: 160, pressEffectColor: "#267BFFCC" }
    keyTypes:
      enter: { pressOverlay: ring }
```

糖果胶囊键帽可以用 `bounce` 做按下回弹，回车加上彩纸，退格单独使用果冻形变和横向晃动。

```yaml
version: 3
meta: { id: example.press-candy, name: 糖果键帽特效, appearance: both }
mobile:
  keyboard:
    key: { cornerRadius: 24, pressEffect: bounce, pressDuration: 160 }
    keyTypes:
      enter: { pressOverlay: confetti }
      backspace: { pressEffect: jelly, pressNeighbors: shake }
```

墨水屏可以把 `pressDuration` 设为 0，保留按住时的换色并关闭所有动画。

```yaml
version: 3
meta: { id: example.press-eink, name: 墨水屏按键反馈, appearance: both }
mobile:
  keyboard:
    key: { pressDuration: 0 }
```

### 键盘背景渐变

`backgroundGradient` 接受两到三个等距色标，示例用 135° 斜向渐变。显式设置 `background`，让不识别渐变的旧版本也能使用合适的底色。

```yaml
version: 3
meta: { id: example.gradient, name: 蓝紫渐变, appearance: both }
mobile:
  keyboard:
    background: "#D7DDF8"
    backgroundGradient: ["#D6E9FF", "#D7DDF8", "#EDD9FF"]
    backgroundGradientAngle: 135
```

### 渐变上的半透明键帽

用 `#RRGGBBAA` 控制键帽底色的透明度，让渐变透出来。示例的 `B3` 约为 70% 不透明度，搭配深色键字。

```yaml
version: 3
meta: { id: example.translucent-keys, name: 半透明键帽, appearance: both }
mobile:
  keyboard:
    background: "#CAD9F3"
    backgroundGradient: ["#D5F2F0", "#BFC9F6"]
    key: { background: "#FFFFFFB3", foreground: "#1A2943", hintForeground: "#435576" }
```

### 按类型和键类分色

用 `keyTypes` 给字符、功能、空格和回车键分配键帽颜色，再用 `keyClasses` 单独强调标点或布局中标为 `accent` 的键。键类样式可覆盖类型样式，顺序见 [B.7](#b7-按键样式与选择器)。

```yaml
version: 3
meta: { id: example.keycap-colors, name: 奶咖键帽配色, appearance: both }
mobile:
  keyboard:
    key: { background: "#FFF7ED", foreground: "#32261F", hintForeground: "#604736" }
    keyTypes:
      character: { background: "#FFF7ED" }
      function: { background: "#E5C7AD" }
      space: { background: "#F4DFCB" }
      enter: { background: "#67442E", foreground: "#FFFFFF", hintForeground: "#FFF1D9" }
    keyClasses:
      accent: { background: "#F0C479", foreground: "#32261F" }
```

### 渐变键帽

给 `key` 设置 `backgroundGradient`，按键未按下时显示渐变。同时设置 `background`，不识别渐变的旧版本会用它作为纯色。功能键和强调键默认有自己的纯色底色，会盖住 `key` 的渐变，可在对应的 `keyTypes` 或 `keyClasses` 中单独设置渐变。

```yaml
version: 3
meta: { id: example.gradient-keys, name: 渐变键帽, appearance: both }
mobile:
  keyboard:
    key:
      background: "#E9EEF7"
      backgroundGradient: ["#FFFFFF", "#D3DCEC"]
    keyTypes:
      enter:
        background: "#3E5E9C"
        backgroundGradient: ["#5B7FC4", "#2F4A80"]
        backgroundGradientAngle: 135
        foreground: "#FFFFFF"
dark:
  mobile:
    keyboard:
      key:
        background: "#2B323D"
        backgroundGradient: ["#414B5B", "#1C2129"]
```

### 衬线字体回退链

在 `common.font.family` 中按优先顺序列出字体，用逗号分隔。解析器依序寻找设备上可用的字体，找不到时尝试等价字体，再回到平台默认字体。

```yaml
version: 3
meta: { id: example.serif, name: 衬线字样 }
common:
  font:
    family: "Noto Serif SC, Songti SC, STSong, Georgia, serif"
    weight: regular
```

### 胶囊键帽与彩色柔影

将 `cornerRadius` 设为 24，短边较窄的键帽会呈胶囊形。给阴影少量向下偏移和模糊，得到贴近键帽的彩色柔影。

```yaml
version: 3
meta: { id: example.pill-keys, name: 糖果胶囊键帽, appearance: both }
mobile:
  keyboard:
    key:
      cornerRadius: 24
      borderWidth: 0
      shadowOffsetY: 2
      shadowBlur: 4
      shadowColor: "#DE529866"
```

### 新拟态与键帽高光

让键帽与键盘同色，阴影投向右下，高光投向左上，键帽就像从面板里浮起。功能键和强调键默认有派生的柔和底色，示例一并改为键盘色。`pressedShadowColor` 设为 `transparent` 后，按下的键既无阴影也无高光，看起来像被按进面板。

```yaml
version: 3
meta: { id: example.softui, name: 新拟态键帽, appearance: both }
mobile:
  keyboard:
    background: "#E4E9F0"
    key:
      background: "#E4E9F0"
      borderWidth: 0
      shadowColor: "#A3B1C6B3"
      shadowOffsetX: 2
      shadowOffsetY: 2
      shadowBlur: 4
      pressedShadowColor: transparent
      highlightColor: "#FFFFFFCC"
      highlightOffsetX: -2
      highlightOffsetY: -2
      highlightBlur: 4
    keyTypes:
      function: { background: "#E4E9F0" }
    keyClasses:
      accent: { background: "#E4E9F0" }
dark:
  mobile:
    keyboard:
      background: "#2B3038"
      key: { background: "#2B3038", shadowColor: "#111418CC", highlightColor: "#FFFFFF1F" }
      keyTypes:
        function: { background: "#2B3038" }
      keyClasses:
        accent: { background: "#2B3038" }
```

### 在一个外观中关闭渐变

基础层放浅色渐变，深色变体用 `[]` 清除继承的色标并设置深色底色。在 App 将「外观」设为「自动」，即可随系统在两版之间切换。

```yaml
version: 3
meta: { id: example.day-night-gradient, name: 日渐变与夜纯色, appearance: both }
mobile:
  keyboard:
    background: "#DCE7FA"
    backgroundGradient: ["#D7F1FD", "#EBDDF8"]
dark:
  mobile:
    keyboard:
      background: "#162137"
      backgroundGradient: []
```

### 检查明暗对比度

文字与实际底色的对比度建议至少为 4.5:1，半透明键帽应在叠加背景后检查。在预览中分别切到浅色和深色，核对键字、提示字、候选文字和选中项。

```yaml
version: 3
meta: { id: example.readable-keys, name: 明暗清晰键帽, appearance: both }
light:
  mobile:
    keyboard:
      key: { background: "#FFFFFF", foreground: "#202020", hintForeground: "#505050" }
dark:
  mobile:
    keyboard:
      key: { background: "#242424", foreground: "#FAFAFA", hintForeground: "#C4C4C4" }
```

### 分享与导入主题

在 App 的「皮肤与键盘 → 主题库」选中主题，点「复制分享串」或「导出文件」。接收方用「粘贴导入」读取分享串或 JSON，也可以用「导入文件」选择 `.keytao-theme.json`，导入后出现在「定制」分组的内置主题之后。[分享格式与自选配图规则](#c-分享与导入)

### 在键盘里切换主题

在手机键盘点工具栏的功能面板键（默认在左上角，可在工具栏设置里调整顺序或隐藏）打开功能面板，在「键盘切换」下方的「主题 · 纯色」「主题 · 定制」中点选，当前键盘立即应用。iOS 需要开启「允许完全访问」，未开启时会显示提示行。

列表沿用 App 主题库的分类和隐藏设置，当前主题即使已移出仍会显示。内置图片主题可直接使用 App 安装的配图。

### Material You

Material You（`keytao.material-you`）在 Android 12+ 的有效系统调色板可用时出现在「定制」分组，并作为 Android 的默认主题排在「定制」首位。App 和输入法把系统从壁纸提取的颜色写入 `themes/.system-palette.json`，主题由它生成浅色和深色配色。更换壁纸使系统调色板更新后，处于未选主题状态或已选中 Material You 时随之重新编译，键盘按新配色重绘。

使用 Material You 时，App 的强调色覆盖暂停生效。iOS 和桌面端不列出此主题。

### 默认主题

没有选过主题时，由当前平台决定默认主题（单一规则 `default_theme_id_for`）：

| 平台 | 默认主题 | 名称 |
| --- | --- | --- |
| macOS | `keytao.macos` | macOS |
| Windows | `keytao.windows` | Windows 11 |
| Linux（所有桌面，含 KDE） | `keytao.gnome` | GNOME |
| iOS | `keytao.liquid-glass` | 液态玻璃 |
| Android（有有效系统调色板） | `keytao.material-you` | Material You |
| Android（无有效系统调色板） | `keytao.flow` | 流光 |

未选主题状态不向 `theme.yaml` 写入 `themeId`，也不会作为已选主题通过云同步传给其他平台设备；只有用户显式选过主题时才记录并同步。

以下情况视为未选主题，迁移到当前平台的默认主题：

- 没有 `theme.yaml`，或文件无法读取；
- 文件没有 `themeId`（含仅改过浅色/深色/自动或行为开关）；
- 旧版的 `keytao.system`、未改动的 `keytao.standard`、自动生成的未改动 `my.current`，或任何未知的 `keytao.*` ID。

已显式选过 `keytao.macos`、`keytao.windows` 或 `keytao.gnome` 的用户直接保留该内置主题（不生成副本）。其他已退役内置主题（含 `keytao.default` 与改动过的 `keytao.standard`）会自动保留为同名用户副本并保持选中，日夜外观与个人设置不变。

在主题上通过快捷控件改强调色、底色、圆角、字体、字重、字号或横竖排时，改动记在 `themes/.theme-adjustments.json`（不改原主题文件也不生成副本），编译时从原主题源叠加计算：凡与原主题 `accentColor` 相同的强调表面/指示器一并换色，`selectedForeground` 与 `selectedBackground` 协同变化，确保明暗模式下文字对比度 ≥ 4.5:1。

### 主题库分类与展示规则

全库共 **13 款内置主题**，分为「纯色」与「定制」两组（由单一列表决定，不按是否带图片推断）：

| 分类 | 内置主题与收录规则 |
| --- | --- |
| 纯色 | 留白（`keytao.blank`）、蜜桃（`keytao.peach`）、荧屏（`keytao.phosphor`） |
| 定制 | 流光（`keytao.flow`）、键帽（`keytao.keycap`）、远山（`keytao.ridge`）、晴空（`keytao.sky`）、叶影（`keytao.leaves`）、Material You（`keytao.material-you`，仅 Android 有调色板时提供）、液态玻璃（`keytao.liquid-glass`）、macOS（`keytao.macos`，仅 macOS 提供）、Windows 11（`keytao.windows`，仅 Windows 提供）、GNOME（`keytao.gnome`，仅 Linux 提供），以及所有用户主题（排在内置主题之后） |

「定制」分组中，当当前平台的默认主题属于「定制」时排在该组第一位，其余按上表顺序排列。如果某台设备当前已选中或同步了另一款桌面系统主题（如在 macOS 上选中 `keytao.windows`），该主题仍会在列表中保留并可正常解析渲染。内置主题可用「移出主题库」隐藏，再用右上角菜单恢复；删除和改名仅适用于用户主题。[主题图鉴](themes/README.md)

---

## C. 分享与导入

### C.1 分享串

```
keytao-theme:3:<base64url_nopad(zlib(canonical_json(source)))>
```

- `3` 是 `THEME_SOURCE_VERSION`，不解压就能判断版本。
- 分享串在 Rust 中用 zlib 压缩，导入时有界解压并校验主题源文件。[分享串编解码实现](../crates/keytao-theme/src/share.rs)
- **导出的是主题源 partial，不是解析后的完整结果**，否则 accent 等派生值会被固化。
- canonical JSON：
  - 按 RFC 8785（JCS）序列化：键按 UTF-16 码元排序，数字按 JCS 规则输出（`20` 与 `20.0` 相同）。
  - 所有字符串做 Unicode NFC 归一化。
  - 颜色统一大写 8 位；`font.family` 统一为逗号分隔字符串。
  - 等于默认值的字段保留。
- **粘贴解码前清洗**：去掉所有空白、零宽字符（U+200B–U+200D、U+FEFF）和 BOM。
- **长度**：“典型主题 1–3 KB”和 QQ、微信的单条长度上限尚未实测，P1 开发时先在两端实测记录。分享串超过 4000 字符时，界面引导改用文件分享。

**粘贴导入只接受两种文本**：分享串，或以 `{` 开头的 JSON（`serde_json`）。不接受 YAML 粘贴（聊天软件会把缩进换成 NBSP、把标点换成全角，且 serde_yaml 0.9 无法关闭锚点和别名，`crates/keytao-core/Cargo.toml:9`）。YAML 只用于本机源文件。

**剪贴板**：只在用户点击“粘贴导入”时读取，启动时不探测，避免 iOS 粘贴授权弹窗和 Android 13 剪贴板提示。

**文件**：导出 `<id>.keytao-theme.json`，内容为 canonical JSON，通过系统分享面板发送。

### C.2 上限

| 检查 | 规则 |
|---|---|
| 前缀版本号 | 大于 3 拒绝 |
| 分享串长度 | 清洗后不超过 96 KiB，超出不解码 |
| 解压后大小 | 不超过 64 KiB，超出立即中止 |
| 内容校验 | B.10、B.11、B.12 |
| 导入报告 | 丢弃的字段、clamp 的值、对比度警告 |

### C.3 冲突规则

判重用 canonical JSON 的 sha256。

| 情况 | 处理 |
|---|---|
| id 不存在 | 直接安装 |
| id 相同且哈希相同 | 提示“已安装”，不写入 |
| id 相同但内容不同 | **另存为副本**（默认）或覆盖。副本 id 加 `-2`、`-3` 后缀，名称加“（副本）” |
| id 与内置主题（`keytao.*`）相同 | 只能另存为副本 |
| 覆盖的是当前主题 | 立即重新编译 theme.yaml |

### C.4 分享时排除的内容

theme.yaml 的 `ui:` 本机设置、`themeId`/`themeHash`、keyboard.yaml 的布局与几何、本机路径。

---

## D. App 编辑体验

打开「皮肤 → 编辑主题」，在「编辑目标」选择浅色或深色，然后修改对应外观。编辑器里的桌面候选和移动键盘可直接用来核对背景、文字、选中项和注释。[查看编辑器截图与操作步骤](themes/README.md#编辑主题)

### D.1 控件与字段

| 区块 | 控件 | 字段 |
|---|---|---|
| 主题库 | 纯色、定制两组同页展示；卡片菜单提供复制、导出、移出内置主题或删除用户主题 | `themes/*.yaml`、`themeId` |
| 顶部操作 | 粘贴导入、复制分享串、导出文件、导入文件；有隐藏预设时可恢复内置主题 | C.1、C.3 |
| 外观 | 分段控件：自动 / 浅色 / 深色 | theme.yaml `ui.colorScheme`（本机） |
| 编辑目标 | 分段控件：编辑浅色或深色，决定写 `light:` 还是 `dark:` | B.5 |
| 通用 | 现有 `AccentPicker`、`BackgroundPicker`（`flutter_app/lib/src/ui/color_picker.dart:19,195`）、圆角滑块、字体族输入、字重分段 | `common.*` |
| PC 面板 | 方向、字号（现有）；“高级”折叠区：背景、边框、内边距、间距、阴影、各文字色 | `pc.*` |
| 键盘 | 键盘背景；按键、功能键、空格、回车、强调键的底色和字色；圆角、边框、阴影；字号缩放 | `mobile.keyboard.*` |
| 候选栏 | 字号缩放、显示注释、栏背景 | `mobile.candidateBar.*` |

**平台能力**：控件按当前平台显示“本平台不支持”灰态。数据来自 Rust 单一能力表，替代 `UiCapabilities`（`lib.rs:459-487`）。同时修正 Windows 声明 `full_custom()`（`crates/keytao-windows-ime/src/panel.rs:645`）、却没渲染 hover 和 shadow 的问题。Linux kimpanel 路径整页灰态。

**实时预览**：`candidate_panel_preview.dart`、`mobile_keyboard_preview.dart` 读 Rust 解析后的 JSON，不再自行派生。每项提供“恢复默认”（删除该字段）。

**编辑内置主题**：第一次改动时自动 fork 为 `my.<base>-N`。

### D.2 分期

| 期 | 内容 |
|---|---|
| P0 | v3 源解析（Value 逐字段校验）；`compile_theme`；B.4 迁移与 golden 测试；写回函数改造；派生收敛到 Rust，resolved JSON 追加 `mobile`；移动端读 `mobile` 并删除 `style=="accent"` 死代码；回退改调 Rust（B.9） |
| P1 | 主题库、分享串、粘贴导入、导入报告、真源冲突提示；键盘和候选栏 P0/P1 控件；能力表；分享串长度实测 |
| P2 | 分隔线可在编辑器调整，按下态等细项见 A 表 |
| 后续设计 | 带资源的 zip 包、内嵌字体、自定义键类、`keyStates.capsLock`、从 Squirrel/Weasel/Trime/fcitx5 导入 |

---

## 附录：评审意见处理

30 条全部采纳，以下为部分采纳或改写的条目：

| # | 处理 | 理由 |
|---|---|---|
| 1 | 部分采纳：不加 `specVersion`，源文件用 `version: 3`；但 `THEME_SCHEMA_VERSION` 保持 2，新增 `THEME_SOURCE_VERSION = 3` | 采纳第 2 条后 theme.yaml 和 resolved JSON 仍是 v2 结构，把它们标成 3 会误导 |
| 5 | 采纳两个方案的组合：迁移时用旧解析器结果补显式字段，同时保留 backgroundColor 的对比度派生 | 只补字段能保证迁移等价，派生规则让新建主题也能用“只设背景色” |
| 12 | 选择删除死代码，以柔和混色为准 | 这是用户现在实际看到的效果 |
| 15 | 柔和强调的基色取 `pc.panel.background`，Flutter 预览对齐它 | Android/iOS IME 是实际渲染方，预览应跟随 |
| 18 | `keyOverrides` 部分随第 30 条移到 v2 | — |
| 22 | 采纳去掉 `shadowRadius`，实心偏移阴影两端都做 | 实心阴影只是多画一个偏移圆角矩形，开销可忽略 |
| 25 | `themeHash` 用源 canonical JSON 的 sha256 前 16 位 | 足够判别手改 |
| 26 | 选 zlib 而不是 CRC32 前缀 | Dart `dart:io` 自带，少一段格式 |
| 29 | 文件名直接用 id，靠正则和保留名拒绝保证安全 | 比哈希文件名更便于用户手动管理 |

### 未采纳的意见

无。

## 已定决策（2026-11-19）

1. 柔和强调色的基色定为 `pc.panel.background`，与 Android/iOS IME 一致；Flutter 预览改为跟随。
2. 主题文件名直接用 id（`themes/<id>.yaml`），靠 id 正则与 Windows 保留名拒绝保证安全。
3. 检测到 `theme.yaml` 被手改时，默认按钮为「另存为新主题」。
4. 实心按键阴影为 P1，Android 与 iOS 两端都做。
5. 分享串超过 4000 字符时引导改用文件分享（待 QQ/微信实测后调整）。
6. 各平台实现以视觉一致为目标：所有默认值与派生只在 Rust 计算一次，平台只按 resolved 结果渲染，不再自行改色或改 alpha；用同一份主题在各平台渲染对比验收。
