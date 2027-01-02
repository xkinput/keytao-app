# KeyTao 主题文件规范

制作皮肤时使用 v3 主题源文件（`themes/<id>.yaml`）。可以从内置主题复制一份开始，边看桌面候选和手机键盘预览边对照字段表修改。[主题图鉴与编辑器截图](themes/README.md)

核心解析实现位于 [crates/keytao-theme/src/lib.rs](../crates/keytao-theme/src/lib.rs)、[source.rs](../crates/keytao-theme/src/source.rs)、[mobile_theme.rs](../crates/keytao-theme/src/mobile_theme.rs) 与 [theme_store.rs](../crates/keytao-theme/src/theme_store.rs)。

> **主题源文件（v3）只存在于 `themes/<id>.yaml`。native 端读取的 `theme.yaml` 保持 v2 扁平结构，由 App 编译生成。**

这样旧版 IME 二进制（例如 Windows 上宿主进程未重启、仍加载旧 TSF DLL）读到的仍是合法 v2 文件，外观一致。

图例：✓ 已渲染；◐ 部分受限或借用字段；— 不适用/无法控制。
PC 列：M = macOS，W = Windows，Lp = Linux 自绘面板（`UiCapabilities::full_custom()`，`crates/keytao-linux-ime/src/panel.rs`），Lk = Linux kimpanel（`UiCapabilities::system_lookup_table()`，`crates/keytao-linux-ime/src/kimpanel.rs`，样式字段均不生效，下表省略）。

---

## A. 支持项罗列

数值范围以 Rust 校验为准：PC 字段见 `lib.rs` 的 `PC_NUMBER_BOUNDS` 与 `source.rs`，移动端字段见 `mobile_theme.rs` 的 `sanitize_mobile_number()`。超出范围会被限制到最近边界，并写入导入报告。

### A.1 通用（`common`）

| 项 | 字段 | 类型/取值 | 默认 | PC | Android | iOS | 说明 |
|---|---|---|---|---|---|---|---|
| 强调色 | `common.accentColor` | color | 未设 | M W Lp ✓ | ✓ | ✓ | 派生选中、悬停与提示框强调色，见 B.6 |
| 全局圆角 | `common.cornerRadius` | 0–28 | 未设 | M W Lp ✓ | ✓ | ✓ | 按比例派生面板、候选、翻页、模式提示与键帽圆角，见 B.6 |
| 主背景色 | `common.backgroundColor` | color | 未设 | M W Lp ✓ | ✓ | ✓ | 派生规则见 B.6 |
| 字体族 | `common.font.family` | 逗号分隔字符串（回退链） | 未设（系统字体） | M W Lp ✓ | ✓ | ✓ | 按回退链取设备上第一款可用字体（或用户导入字体），见 B.8 与[衬线字体回退链](#衬线字体回退链) |
| 字重 | `common.font.weight` | `ultralight`\|`thin`\|`light`\|`regular`\|`medium`\|`semibold`\|`bold`\|`heavy`\|`black` | `semibold` | M W Lp ✓ | ✓ | ✓ | 移动键帽继承此字重，但 `semibold` 在键帽上按 `regular` 绘制，可用 `key.fontWeight` 覆盖；Android API 28 以下映射为普通或粗体 |
| 主题身份 | `meta.id`、`name`、`author` | string | 必填 `id`、`name` | — | — | — | 命名与长度规则见 B.11、B.12 |
| 外观适配 | `meta.appearance` | `both`\|`light`\|`dark` | 见 B.5 推断规则 | ✓ | ✓ | ✓ | 控制单外观锁定或明暗自适应 |
| 明暗变体 | `light:` / `dark:` 块 | 子树覆盖 | 无 | ✓ | ✓ | ✓ | 可按同路径覆盖 `common`、`pc`、`mobile` |

### A.2 PC 候选面板（`pc`）

基础默认值来自 [default-theme.yaml](../crates/keytao-theme/default-theme.yaml)。

| 项 | 字段 | 类型/取值 | 默认 | PC | 说明 |
|---|---|---|---|---|---|
| 排列方向 | `pc.panel.orientation` | `vertical`\|`horizontal` | `horizontal` | M W Lp ✓ | 横排或竖排候选框 |
| 面板材质 | `pc.panel.material` | `flat`\|`frosted`\|`liquid` | `flat` | M W Lp ✓ | 磨砂与液态玻璃材质；启用材质或背景图时不画渐变与顶部高光 |
| 面板背景 | `pc.panel.background` | color | 浅 `#F8FAFFF2` / 深 `#171A20F2` | M W Lp ✓ | 背景图存在时其 alpha 控制图片不透明度 |
| 面板背景图 | `pc.panel.backgroundImage` | 图片 ID | 无 | M W Lp ✓ | 候选框与模式提示共用，各自居中裁切填满，见 B.8 |
| 面板渐变 | `pc.panel.backgroundGradient`、`backgroundGradientAngle` | 2–3 个 color（`[]` 关闭）；0–360°（CSS 约定） | 无；180° | M W Lp ✓ | 候选框与模式提示均绘制；有背景图或非 `flat` 材质时回退为图片或纯色；未设 `background` 时取色标平均色 |
| 面板顶部高光 | `pc.panel.highlightColor` | color | 无 | M W Lp ✓ | 边框内侧顶部 1 px 亮线，到圆角处淡出 |
| 面板边框 | `pc.panel.borderColor`、`borderWidth` | color、0–4 | 浅 `#B8C3D0` / 深 `#3E4652`、1 | M W Lp ✓ | 外框描边 |
| 面板圆角 | `pc.panel.cornerRadius` | 0–28 | 13 | M W Lp ✓ | 面板外圆角 |
| 面板内边距 | `pc.panel.paddingX`、`paddingY`、`paddingTop/Bottom`、`paddingLeft/Right` | X/Left/Right 0–32；Y/Top/Bottom 0–28 | 8、8（四边继承轴值） | M W Lp ✓ | 显式单边优先于 `paddingX` / `paddingY` |
| 候选间距 | `pc.panel.gap` | 0–24 | 3 | M W Lp ✓ | 候选项间距 |
| 编码与候选间距 | `pc.panel.preeditGap` | 0–48 | 8 | M W Lp ✓ | 编码行与候选区间距 |
| 编码行留白与最小高 | `pc.panel.preeditPaddingX`、`preeditMinHeight` | 0–28、0–48 | 无 | M W Lp ✓ | `preeditPaddingX` 叠加在 `paddingX` 之内；文字垂直居中 |
| 尺寸限制 | `pc.panel.minWidth`、`maxWidth`、`maxHeight`、`screenMargin` | 0–480、160–2400、80–1600、0–40 | 0、320、460、8 | M W Lp ✓ | `minWidth` 为 0 时按内容宽度；`maxWidth` 为兼容保留字段（桌面宽度优先读本机 `ui.candidatePanelMaxWidth`） |
| 面板阴影 | `pc.panel.shadow`、`shadowLayers` | bool；1–2 层 `{color, offsetY, blurRadius}`（偏移 0–16，模糊 0–32） | `true`；一层默认阴影 | M W Lp ✓ | 第一层在最上，与 CSS 一致；`shadow: false` 时不绘制 |
| 候选字号 | `pc.font.size` | 10–36 | 17 | M W Lp ✓ | 候选词字号 |
| 序号、注释、编码字号 | `pc.font.labelSize`、`commentSize`、`preeditSize` | 9–28 | 13、14、13 | M W Lp ✓ | 辅助文字字号 |
| 候选底色 | `pc.candidate.background` | color | `transparent` | M W Lp ✓ | 普通候选项底色 |
| 候选文字色 | `pc.candidate.foreground` | color | 浅 `#263442` / 深 `#EEF3F7` | M W Lp ✓ | 普通候选文字色 |
| 高亮候选文字与底色 | `pc.candidate.selectedForeground`、`selectedBackground` | color | 浅 `#243241`、`#E6F0FF` / 深 `#FFFFFF`、`#2D4B63` | M W Lp ✓ | 选中候选项配色 |
| 高亮渐变 | `pc.candidate.selectedBackgroundGradient`、`selectedBackgroundGradientAngle` | 2–3 个 color；0–360° | 无；180° | M W Lp ✓ | 盖住 `selectedBackground`，手机候选栏默认沿用 |
| 高亮指示条色 | `pc.candidate.selectedIndicatorColor` | color | 无 | M W Lp ✓ | 选中候选侧边指示色，手机候选栏默认沿用 |
| 序号色（普通、高亮） | `pc.candidate.labelColor`、`selectedLabelColor` | color | 浅 `#7F8D9C`、`#4A8DF6` / 深 `#9AA8B5`、`#B6E3FF` | M W Lp ✓ | 候选项编号颜色 |
| 注释色（普通、高亮） | `pc.candidate.commentColor`、`selectedCommentColor` | color | 浅 `#3F4E5E`、`#2E3E50` / 深 `#C9D3DC`、`#E9F2FA` | M W Lp ✓ | 候选项注释颜色 |
| 注释位置 | `pc.candidate.commentPosition` | `inline`\|`below` | `inline` | M W Lp ✓ | `below` 将注释排在词条下方，序号留在左侧 |
| 悬停与按下配色 | `pc.candidate.hoverBackground`、`pressedBackground`、`pressedForeground` | color | 浅 `#F1F6FF`、`#D4E7FF`、`#14233B` / 深 `#222A33`、`#385873`、`#FFFFFF` | M W Lp ✓ | 鼠标悬停与点击反馈 |
| 候选边框 | `pc.candidate.borderColor`、`selectedBorderColor`、`borderWidth` | color、color、0–3 | `transparent`、`#5DA7D7`、1 | M W Lp ✓ | 候选项描边 |
| 候选圆角 | `pc.candidate.cornerRadius` | 0–24 | 9 | M W Lp ✓ | 候选项圆角 |
| 候选尺寸与排布 | `pc.candidate.paddingX`、`paddingY`、`inlineGap`、`minHeight`、`maxWidth`、`verticalFullWidth` | 0–28、0–24、0–18、20–72、72–640、bool | 8、4、3、28、190、`false` | M W Lp ✓ | `verticalFullWidth` 让竖排候选项等宽铺满；`maxWidth` 为兼容保留字段 |
| 候选分隔线 | `pc.candidate.separatorVisible`、`separatorColor` | bool、color | `false`；浅 `#DCE7F7` / 深 `#343C47` | M W Lp ✓ | 横排画竖线，竖排画横线 |
| 序号后缀 | `pc.candidate.labelSuffix` | ≤4 字素簇 | `"."` | M W Lp ✓ | 紧跟序号的后缀字符 |
| 翻页按钮 | `pc.navigation.foreground`、`disabledForeground`、`hoverBackground`、`buttonSize`、`cornerRadius`、`hideHorizontal`、`hideHorizontalEmbedded`、`hideVertical`、`hideVerticalEmbedded` | color、18–56、0–20、bool | 24、8、四个隐藏开关默认 `false` | M W Lp ✓（`disabledForeground` 仅 M） | 竖排非内嵌位于顶部编码右侧，内嵌位于底部 |
| 中英提示框 | `pc.modeHint.background`、`foreground`、`textOutlineColor`、`borderColor`、`borderWidth`、`fontSize`、`width`、`height`、`cornerRadius`、`shadow` | color、0–4、10–42、28–180、22–140、0–32、bool | 见 `default-theme.yaml` | M W Lp ✓ | 切换中英文时短暂浮现的状态提示 |
| 中英提示文字与时长 | `pc.modeHint.chineseText`、`englishText`、`duration` | ≤4 字素簇、0.15–4 秒 | `"中"`、`"英"`、0.75 | M W Lp ✓ | 自定义提示字样与停留时长 |

### A.3 Mobile 键盘（`mobile.keyboard`）

按键样式字段集合记作 `KeyStyle`，定义见 B.7。

| 项 | 字段 | 类型/取值 | 默认（派生见 B.6） | Android | iOS | 说明 |
|---|---|---|---|---|---|---|
| 键盘背景色 | `mobile.keyboard.background` | color | 渐变色标平均色；无渐变时取 `pc.panel.background` 混 accent 7% | ✓ | ✓ | 纯色背景，也是渐变的回退色 |
| 键盘背景图 | `mobile.keyboard.backgroundImage` | 图片 ID | 无 | ✓ | ✓ | 铺在键帽和候选栏下方，见 B.8 |
| 键盘背景渐变 | `mobile.keyboard.backgroundGradient`、`backgroundGradientAngle` | 2–3 个 color（`[]` 关闭）；0–360°（CSS 约定） | 无；180°（从上到下） | ✓ | ✓ | 按图片 → 渐变 → 纯色顺序选择；未设 `background` 时以平均色回退；色标 alpha 随 `backgroundOpacity` 缩放 |
| 背景整体不透明度 | `mobile.keyboard.backgroundOpacity` | 0–1 | 1 | ✓ | ✓ | 统一缩放各层背景、渐变色标和纹理颜色的 alpha |
| 键盘背景纹理 | `mobile.keyboard.backgroundTexture`、`backgroundTextureColor`、`backgroundTextureScale` | `none`\|`grain`\|`dots`\|`grid`\|`scanlines`（区分大小写）；color（alpha 上限 `0x80`）；0.5–2 | 无；亮度 ≥ 0.45 取 `#0000001F`，否则 `#FFFFFF1F`；1 | ✓ | ✓ | 程序生成，画在图片/渐变/纯色之上、按键之下；扩展页面与候选栏不继承；变体可用 `none` 关闭 |
| 键帽表面模式 | `mobile.keyboard.keySurface` | `flat` | 无 | ✓ | ✓ | 校验仅接受 `flat` |
| 交互动效时长 | `mobile.keyboard.motion.keyPressDuration`、`panelTransitionDuration`、`tabSwitchDuration`、`popupEnterDuration` | 0–250、0–500、0–400、0–350 ms（0 为关闭） | 95、220、180、140 ms | ✓ | ✓ | 按键过渡、面板切换、标签切换与长按弹窗入场时长，默认缓动 `cubic-bezier(0.22, 1.0, 0.36, 1.0)` |
| 按键底色与渐变 | `key.background`、`backgroundGradient`、`backgroundGradientAngle` | color；2–3 个 color（`[]` 关闭）；0–360° | B.6；无；180° | ✓ | ✓ | 未按下时画渐变，按下时用 `pressedBackground`；可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |
| 按键文字与提示字色 | `key.foreground`、`hintForeground` | color | `pc.candidate.foreground`、`commentColor` | ✓ | ✓ | 随按键样式层叠加 |
| 按键圆角 | `key.cornerRadius` | 0–24 | `pc.candidate.cornerRadius × 10/9` | ✓ | ✓ | 可做方角、圆角和胶囊键帽 |
| 按下底色、文字 | `key.pressedBackground`、`pressedForeground` | color | `pc.candidate.pressedBackground`、`pressedForeground` | ✓ | ✓ | 按住时使用，可按类型、键类和状态覆盖 |
| 按键边框 | `key.borderColor`、`borderWidth` | color、0–2 | 浅 `#1A222C1C`、深 `#FFFFFF16`（iOS `#FFFFFF17`）；1 | ✓ | ✓ | 随按键样式层叠加 |
| 按键阴影 | `key.shadowColor`、`shadowOffsetX`、`shadowOffsetY`、`shadowBlur`、`pressedShadowColor` | color、-4–4、0–4、0–8、color | `#1A222C1C`、0、1.6、0、沿用 `shadowColor` | ✓（模糊需 API 28+） | ✓ | `shadowOffsetY: 0` 搭配 `shadowBlur` 可画彩色发光；正值向右、向下 |
| 键帽高光 | `key.highlightColor`、`highlightOffsetX`、`highlightOffsetY`、`highlightBlur` | color、-4–4、-4–4、0–8 | 无高光 | ✓（模糊需 API 28+） | ✓ | 配合右下阴影可做新拟态与立体键帽；按下换色时不画，不换色特效保留 |
| 按键特效 | `pressEffect`、`pressOverlay`、`pressNeighbors`、`pressDuration`、`pressEffectColor` | 13 种键帽 / 16 种叠加 / 6 种邻键及 `none`；0–200 ms；color | `sink`、`none`、`none`、80 ms、启用特效时取强调色 | ✓ | ✓ | 规则与常量见 B.7，编辑器「效果测试」可预览 |
| 字号缩放与字重 | `key.fontScale`、`hintFontScale`、`fontWeight` | 0.8–1.3、0.8–1.3、9 档字重 | 1.0、1.0、继承 `common.font.weight` | ✓ | ✓ | 分别缩放键字和提示字 |
| 上下滑提示字 | `key.swipeHintForeground`、`swipeHintVisible` | color、bool | `hintForeground`、`true` | ✓ | ✓ | 仅设在基础 `key` |
| 键型样式 | `keyTypes.character/function/space/enter/backspace/shift.*` | `KeyStyle` | 见 B.6、B.7 | ✓ | ✓ | 按当前模式生效命令决定；`space`/`enter`/`backspace` 继承 `function`，`shift` 继承 `character` |
| 强调键类 | `keyClasses.accent.*` | `KeyStyle` | 柔和强调底色，见 B.6 | ✓ | ✓ | 应用于布局中 `style: accent` 的键 |
| 状态样式 | `keyStates.selected.*`、`keyStates.shiftOn.*` | `KeyStyle` 颜色子集 + 渐变 | B.6 | ✓ | ✓ | `shiftOn` 仅作用于 shift 键；可覆盖颜色、阴影色、高光色、特效色与渐变 |
| 按行、单键配色 | `keyRows."0"`–`"7".*`、`keyIds.<键值>.*` | `KeyStyle` 颜色子集 | 无 | ✓ | ✓ | 仅匹配 `a`–`z`、`0`–`9` 字符键，见 B.7 |
| 键帽内缩与回车箭头 | `mobile.keyboard.keyInsetX`、`keyInsetY`、`enterIcon` | 0–4 dp/pt、bool | 0、0、`false` | ✓ | ✓ | 内缩只缩小绘制区域，触摸范围不变；`enterIcon` 把「换行」画成箭头 |
| 按键气泡 | `mobile.keyboard.bubble.*` | `background`、`backgroundGradient`、`backgroundGradientAngle`、`foreground`、`borderColor`、`cornerRadius` 0–48、`shadowLayers`、`width`/`height` 0–96、`gap` -12–16、`fontSize` 16–48 | 未设 `bubble` 时沿用按下键帽 | ✓（阴影需 API 28+） | ✓ | `width`/`height` 为 0 时跟随按键大小；`gap` 负值为重叠 |
| 工具栏 | `mobile.keyboard.toolbar.background`、`foreground`、`selectedForeground`、`buttonBackground`、`buttonBorderColor`、`activeBackground`、`selectedBackground`、`pressedBackground`、`activeBorderColor`、`buttonBorderWidth`（0–2）、`buttonCornerRadius`（0–24） | color、number | 背景 `transparent`，其余继承 `pc.candidate.*`、强调表面与基础 `key` | ✓ | ✓ | 工具栏按钮沿用基础 `key` 阴影绘制逻辑 |
| 扩展页面背景 | `mobile.keyboard.pageBackground` | color | `mobile.keyboard.background` | ✓ | ✓ | 剪贴板、功能面板等扩展页面底色 |
| 浮动键盘外框 | `mobile.keyboard.floating.borderColor`、`shadowColor` | color | 同 `key.borderColor`、`transparent` | ✓ | ✓ | 浮动模式边框与阴影 |
| 系统保留区域 | 无字段 | — | Android 导航栏取 `mobile.keyboard.background`；iOS 地球/麦克风由系统绘制 | ◐ | — | 行为约定 / 系统控制 |
| 键盘几何 | `height`、`horizontalGap`、`verticalGap`、`outerInset`、`maxKeyHeight` | — | — | ✓ | ✓ | **留在 `keyboard.yaml`，不进主题** |

纹理图块（各端使用同一套整数运算，见 `KeytaoTexture.kt`、`KeyTaoIOSTexture.swift`、`keyboard_texture.dart`）：

- `cell = max(1, floor(scale·density+0.5))`，单位为设备像素。之后全用整数运算，`/` 为向下取整的整除，A 为渲染 JSON 中 `backgroundTextureColor` 的 alpha；
- 图块为正方形，边长：grain `n·cell`（`n = min(64, 256/cell)`），dots `8·cell`，grid `16·cell`，scanlines `3·cell`；
- grain：像素 (x, y) 所在单元 `cx = x/cell`、`cy = y/cell`，alpha = `(A·(lowbias32(((cy<<16)|cx)^0x9E3779B9) >> 24) + 127) / 255`。lowbias32 按 uint32 运算、逻辑右移：`x ^= x>>16; x *= 0x7FEB352D; x ^= x>>15; x *= 0x846CA68B; x ^= x>>16`；
- dots：圆心在 (4, 4) 个单元，半径 1.5 个单元。每个像素取 4×4 个采样点，以 1/8 像素为单位 `dx = 8x+2i+1−32·cell`、`dy = 8y+2j+1−32·cell`（i, j = 0..3），`dx²+dy² ≤ (12·cell)²` 时计入 inside；alpha = `(A·inside + 8) / 16`；
- grid：`x < cell` 或 `y < cell` 的像素 alpha 为 A，其余为 0。scanlines：`y < cell` 的像素 alpha 为 A，其余为 0；
- 像素按非预乘存储，RGB 取纹理颜色，alpha 为 0 的像素 RGB 也为 0。绘制时只预乘一次：`round(c·a/255)`。

### A.4 Mobile 候选栏（`mobile.candidateBar`）

| 项 | 字段 | 类型/取值 | 默认 | Android | iOS | 说明 |
|---|---|---|---|---|---|---|
| 栏材质与背景 | `material`、`background` | `flat`\|`frosted`\|`liquid`、color | `flat`、`transparent` | ✓ | ✓ | 液态材质时高亮用纯色 |
| 普通候选项底色 | `itemBackground` | color | 继承 `pc.candidate.background`（iOS 继承 `key.background`） | ✓ | ✓ | 可调低透明度让背景图透出 |
| 候选文字与高亮色 | `foreground`、`selectedForeground`、`selectedBackground` | color | 继承 `pc.candidate.*` | ✓ | ✓ | 候选栏词条配色 |
| 高亮渐变与指示条 | `selectedBackgroundGradient`、`selectedBackgroundGradientAngle`、`selectedIndicatorColor` | 2–3 个 color；0–360°；color | 继承 `pc.candidate.*` | ✓ | ✓ | 液态材质用纯色 |
| 序号与注释色 | `labelColor`、`selectedLabelColor`、`commentColor`、`selectedCommentColor` | color | 继承 `pc.candidate.*` | ✓ | ✓ | 序号与注释颜色 |
| 候选项边框与尺寸 | `borderColor`、`selectedBorderColor`、`borderWidth`（0–2）、`selectedBorderWidth`（0–3）、`cornerRadius`（0–24）、`paddingX`（0–28）、`inlineGap`（0–18） | color、number | 边框宽 1 / `max(pc.borderWidth, 1)`，圆角 `pc.cornerRadius × 8/9`，`paddingX` 限 7–9，`inlineGap` 限 2–4 | ✓ | ✓ | 手机候选栏词条样式 |
| 字号与注释排布 | `fontScale`（0.8–1.3）、`commentFontSize`（9–24）、`showComment`、`commentPosition`（`inline`\|`below`） | number、bool、enum | 1.0、未设（跟随候选字号缩放）、`true`、继承 `pc.candidate.commentPosition` | ✓ | ✓ | 缩放词条字号与控制注释位置 |
| 序号后缀与字号 | `labelSuffix`、`labelFontSize` | ≤4 字素簇、9–24 | 继承 `pc.candidate.labelSuffix`、14 | ✓ | ✓ | 字号随候选字号缩放 |
| 编码行 | `preeditForeground`、`preeditBackground` | color | 继承 `pc.candidate.foreground`（iOS 为 `labelColor`）、`transparent` | ✓ | ✓ | 键盘上方编码行配色 |
| 候选分隔线 | `separatorColor` | color | 无 | ✓ | ✓ | 1×22 竖线画在间距中央，高亮候选两侧不画 |
| 展开面板背景 | `expandedBackground` | color | `mobile.keyboard.background` | ✓ | ✓ | 展开更多候选时的面板背景 |
| 栏高 | `candidateBarHeight` | — | 50 | ✓ | ✓ | **留在 `keyboard.yaml`，不进主题** |

### A.5 不属于主题的本机设置

`ui.colorScheme`、`ui.embeddedComposition`、`ui.hideCandidatePanel`、`ui.showTrayModeIndicator`、`ui.candidatePanelMaxWidth` 是本机设置，留在 `theme.yaml` 的 `ui:` 原位，不进主题源文件、不参与分享。按键音、振动、按键气泡开关等行为设置同样不在主题规范范围内。

---

## B. 主题文件规范（源文件 `version: 3`）

### B.1 格式

- **主题源文件** `themes/<id>.yaml`：YAML，`version: 3`。只在本机落盘，手写可加注释。
- **分享与粘贴导入**：只接受分享串或 JSON（`serde_json`），见 C.1。
- 键名使用 camelCase。兼容别名 `mode_hint`、`night`（见 `source::normalize_aliases`），导出只写规范名。

### B.2 文件与职责

| 文件 | 内容 | 写入方 | 是否分享 |
|---|---|---|---|
| `themes/<id>.yaml` | 主题源：`version: 3`、`meta`、`common`、`pc`、`mobile`、`light`、`dark` | App 编辑器、导入 | 是 |
| `themes/.theme-adjustments.json` | 每个主题 ID 的快捷调整记录（`accentColor`、`backgroundColor`、`cornerRadius`、`fontFamily`、`fontWeight`、`fontSize`、`orientation`；未选主题使用键 `default`） | 快捷控件、同步 | 仅当前主题记录随账号同步 |
| `theme.yaml` | 编译产物：v2 扁平结构 + `mobile:` + `themeId`、`themeHash`、`compiledHash`、`resolvedUi`；`ui:` 只保留 A.5 的本机设置 | 只由编译器写 | 否 |
| `keyboard.yaml` | 布局与几何 | `keyboard_store` | 否 |

**快捷调整与绘制源**：实际绘制与编译的源由纯函数从主题源与 `themes/.theme-adjustments.json` 实时算出，与设置顺序无关；重置仅移除对应键，不复制主题也不改源文件。写盘先写 `.theme-adjustments.json` 再原子写 `theme.yaml`。进入完整主题编辑器首次编辑、复制、导出或分享到市场时，当前调整会烘焙进源中；删除或覆盖导入主题时一并清除其记录。

**编译（应用主题）**：`source::compile_theme(source, base_theme_yaml)`：
1. 对 light、dark 各解析一次 v3 源，得到两份 `ResolvedImeTheme`。
2. 写出 v2 扁平文件：基础层 = light 解析结果的显式字段，`dark:` = dark 解析结果的显式字段，`mobile:` 与 `dark.mobile:` 同理。`ui:` 中不写已烘焙的 `accentColor`、`cornerRadius`、`backgroundColor`，保留本机设置。
3. 写入 `version: 2`、`themeId`、`themeHash`（源文件 canonical JSON 的 SHA-256 前 16 位十六进制）、`compiledHash`（编译外观字段哈希）与 `resolvedUi`。

App 升级后启动时会自动重新编译当前主题，使新版默认值生效。

**真源冲突**：应用主题前比对编译外观与 `themeHash`/`compiledHash`，不一致说明用户手改过 `theme.yaml`，提示**另存为新主题**（默认，按 B.4 迁移成新源文件）或**丢弃手改**。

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

`pc` 包含 `font`、`panel`、`candidate`、`navigation`、`modeHint`。`mobile` 包含 `keyboard`、`candidateBar`。`light` 与 `dark` 可分别覆盖 `common`、`pc`、`mobile`。

`THEME_SCHEMA_VERSION` 保持 `2`（描述 `theme.yaml` 与 resolved JSON），`THEME_SOURCE_VERSION` 为 `3`（用于源文件和分享串前缀）。

### B.4 从 v2 迁移与写回函数

**迁移入口**：存在历史手改 `theme.yaml` 且未迁移时，由 `theme_store::migrate_v2_theme` 迁移为 `themes/my.current.yaml` 再编译回 `theme.yaml`。

字段映射：

| v2 | v3 源 |
|---|---|
| `ui.accentColor` / `cornerRadius` / `backgroundColor` | `common.*` |
| `ui.colorScheme`、`nightMode`、`embeddedComposition`、`hideCandidatePanel`、`showTrayModeIndicator`、`candidatePanelMaxWidth` | 留在 `theme.yaml` `ui:`，不进源 |
| `font.family`、`weight` | `common.font.*` |
| `font.size`、`labelSize`、`commentSize`、`preeditSize` | `pc.font.*` |
| `panel`、`candidate`、`navigation`、`modeHint`（含 `maxWidth`） | `pc.*` |
| `dark:` / `light:` 下的同名块 | `dark.pc.*` / `light.pc.*` |
| `keyboard:`（旧布局块） | 迁出到 `keyboard.yaml`（仅当 `keyboard.yaml` 不存在） |

**外观等价保证**：v2 旋钮覆盖显式值，而 v3 为“未设才派生”（B.6）。迁移时先机械映射，再分别用旧解析器和新解析器解析 light/dark；凡结果不等的字段显式补写进 `light:` / `dark:`，确保迁移前后在两种外观下逐字段一致。

**写回函数**：
- `lib::write_ime_ui_settings_to_path`、`lib::write_theme_appearance_to_path`：本机设置写 `theme.yaml` 的 `ui:`；强调色、圆角、背景、方向、字号写入 `themes/.theme-adjustments.json` 后重新编译。
- Android（`KeytaoNativeBridge.writeThemeUi` / `writeThemeAppearance`）和 iOS（`keytao_write_theme_ui` / `appearance`）调用上述 Rust 函数。

**resolved JSON 兼容**：`resolved_theme_json` 保持 `version`、`ui`、`font`、`panel`、`candidate`、`navigation`、`modeHint` 既有结构，并在顶层附加 `mobile` 子对象。

### B.5 明暗变体

- 每个字段都可以在 `light:` / `dark:` 块按同路径覆盖，不支持内联 `{light, dark}`。
- **解析顺序**（先命中先用）：`源[外观].path` → `源.path` → 内置默认 `[外观].path` → 内置默认 `.path` → B.6 派生。
- **外观推断**：源文件未设 `meta.appearance` 时：
  - 有 `dark:` 或 `light:` 块，或基础层未设任何颜色字段 → `both`。
  - 否则按解析后 `pc.panel.background` 相对亮度推断：`< 0.18` 为 `dark`，否则为 `light`。
- `appearance: light` 时，系统处于深色也使用浅色解析结果，不从另一变体补字段；`dark` 同理。
- 移动端明暗判断一律以 resolved JSON 的 `mobile.isDark`（生效外观）为准，不按背景亮度猜测。

### B.6 默认、继承与派生

允许部分主题，最小合法源只需 `version: 3` 和 `meta.id`、`meta.name`。所有默认值与派生只在 Rust 中计算一次，各平台渲染器直接消费 resolved JSON。

| 未设字段 | 派生自 |
|---|---|
| `pc.candidate.selectedLabelColor`、`selectedBorderColor`、`selected/pressed/hoverBackground`，`pc.modeHint.borderColor`、`foreground` | `common.accentColor`（见 `ResolvedImeTheme::apply_accent_color`） |
| `pc.panel` / `candidate` / `navigation` / `modeHint` 的圆角 | `common.cornerRadius` × `1`、`9/13`、`8/13`、`11/13` |
| `pc.panel.background` | `common.backgroundColor`（未写 alpha 时保留面板原 alpha）。若源未设 `pc.candidate.foreground`，按对比度选用内置 light 或 dark 的前景与交互色 |
| `mobile.keyboard.background` | 渐变色标的 RGBA 平均值；无渐变或 `[]` 关闭时取 `pc.panel.background` 混 accent 7% |
| `mobile.keyboard.key.background` | 优先取非透明 `pc.candidate.background`（iOS 调整 alpha）；否则浅 `#FFFFFFD2`、深 `#2A303AAA`（iOS 为 `#FFFFFF94`、`#1C222A61`） |
| `keyTypes.function.background`、`keyClasses.accent.background` | 从背景与强调色派生柔和底色，并校验派生对比度 ≥ 4.5:1（见 `mobile_theme::ensure_derived_mobile_contrast`） |
| `keyStates.selected.background` | 沿用 `pc.candidate.selectedBackground` |
| `keyStates.shiftOn.*` | 继承 `keyClasses.accent` 颜色，`background` 取 `mobile.keyboard.key.background`，`borderColor` 取 `pc.candidate.selectedBorderColor` |
| `mobile.keyboard.key.cornerRadius` | `pc.candidate.cornerRadius` × `10/9` |
| `mobile.candidateBar.cornerRadius` | `pc.candidate.cornerRadius` × `8/9` |
| `mobile.candidateBar.*` 颜色 | `pc.candidate.*` 同名字段 |

**alpha 规则**：显式配色保留自身 alpha。输出渲染 JSON 时，`mobile.keyboard.backgroundOpacity` 统一缩放移动端各层背景色、渐变色标和纹理颜色的 alpha，文字、高光、阴影与特效色保持原值。

### B.7 按键样式与选择器

`KeyStyle` 字段（均可选）：

| 字段 | 类型与说明 |
|---|---|
| `background`、`foreground`、`hintForeground` | color |
| `backgroundGradient`、`backgroundGradientAngle` | 2–3 个 color（`[]` 关闭）；0–360°（CSS 约定，默认 180°）。同层渐变优先于 `background`；跨层最后设置了任一项的层生效，纯色层会盖住下层渐变。未设 `background` 时取色标平均色。可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |
| `pressedBackground`、`pressedForeground` | color |
| `borderColor`、`borderWidth` | color、0–2 |
| `cornerRadius` | 0–24 |
| `shadowColor`、`shadowOffsetX`、`shadowOffsetY`、`shadowBlur`、`pressedShadowColor` | color、-4–4、0–4（默认 1.6）、0–8（默认 0，Android 需 API 28+）、color（缺省沿用 `shadowColor`） |
| `highlightColor`、`highlightOffsetX`、`highlightOffsetY`、`highlightBlur` | color、-4–4、-4–4、0–8（Android 需 API 28+）。缺省或 alpha 为 0 时不画；按下换色时不画，不换色的按键特效保留；不受 `backgroundOpacity` 缩放 |
| `fontScale`、`hintFontScale`、`fontWeight` | 0.8–1.3、0.8–1.3、9 档字重 |
| `pressEffect` | `none`、`sink`、`scale`、`bounce`、`jelly`、`lift`、`glow`、`flash`、`ripple`、`outline`、`labelPop`、`colorCycle`、`shine`、`swing`，默认 `sink`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressOverlay` | `none`、`ring`、`sparkle`、`confetti`、`stars`、`bubble`、`wave`、`ink`、`charFly`、`firework`、`snow`、`petals`、`hearts`、`coins`、`lanterns`、`bolt`、`pixels`，默认 `none`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressNeighbors` | `none`、`avoid`、`shrink`、`domino`、`shake`、`lightWave`、`rainbowWave`，默认 `none`。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressDuration` | 0–200 ms，默认 80 ms。可设在 `key`、`keyTypes.*`、`keyClasses.*` |
| `pressEffectColor` | color。启用任一特效时基础 `key` 缺省补入当前外观强调色。可设在 `key`、`keyTypes.*`、`keyClasses.*`、`keyStates.*` |

**叠加顺序（低 → 高）**：`key` → `keyTypes.function` 或 `keyTypes.character` → `keyRows.<行号>` → `keyTypes.space/enter/backspace/shift` → `keyClasses.accent` → `keyIds.<键值>` → `keyStates.selected` → `keyStates.shiftOn`。高层只覆盖自身设置的字段，每层均可分明暗覆盖。布局 `keyGroups` 的配色最后叠加。

`key`、`keyTypes`、`keyClasses` 接受完整阴影与高光字段；`keyStates` 覆盖颜色和渐变（含 `shadowColor`、`pressedShadowColor`、`highlightColor`、`pressEffectColor`、`backgroundGradient`、`backgroundGradientAngle`），偏移与模糊沿用下层。候选项与工具栏按钮用基础 `key` 阴影，预览气泡用对应键样式与按下色。

**按键类型**（按当前模式生效命令 `action`/`asciiAction` 决定，单一真相源见 `mobile_theme::FUNCTION_KEY_COMMANDS`，同步输出在 resolved JSON 的 `mobile.keyboard.functionCommands`）：
- `function`：`mode`、`keyboardMode`、`space`、`enter`、`backspace`、`reset`、`keyboardPicker`、`nextInputMethod`
- `space`、`enter`、`backspace`：各自类型；未设字段继承 `function`
- `shift`：未设字段继承 `character`
- `character`：其余所有类型（含 `input`、`directInput`、无 action、`openPage`、`floating`、`handwriting` 等）

**内置键类**：仅允许 `accent`（对应布局中 `style == "accent"`），其余键类忽略并报告。

**行与单键（仅颜色子集）**：
- `keyRows."0"`–`"7"`：按布局 `rows` 下标，仅作用于字母层中键值为单个 `a`–`z` 或 `0`–`9` 的非 Shift 字符键。
- `keyIds.<键值>`：按当前模式键值（英文优先 `asciiValue`，缺省取 `label`）匹配，只接受 `a`–`z`、`0`–`9`。
- 其他行号、键值或非颜色字段忽略并写入导入报告。

**状态**：
- `keyStates.selected`：键处于选中态时生效。
- `keyStates.shiftOn`：仅作用于 Shift 键本身。

#### 按键特效规则与常量

每个键可同时组合一个键帽、一个叠加和一个邻键特效（共 13 种键帽、16 种叠加、6 种邻键特效，外加 `none`）。字段写在 `key`、`keyTypes.*` 或 `keyClasses.*` 中，省略沿用前一层，`none` 关闭继承。`keyStates.*`、`keyRows`、`keyIds` 仅改特效色。

三个枚举区分大小写，非法值导入时移除并报告；编译样式中若遇未知值，键帽回退到 `sink`，叠加和邻键回退到 `none`。时长限制在 0–200 ms，缺省或 NaN 用 80 ms。任一特效字段在某外观生效且基础 `key.pressEffectColor` 缺省时，自动补入该外观强调色；特效色保留原 alpha，不受 `backgroundOpacity` 缩放。

`none`、`sink`、`scale` 按住时切到按下底色和前景色（`none` 仅取消几何动画）；`ripple` 用 `pressedBackground` 画圆涟漪并切前景色；`colorCycle` 仅给底色着色；其余键帽特效保留原底色（含渐变）与前景色。

`pressDuration: 0`、系统开启「减少动态效果」或 Android 动画时长缩放为 0 时，停用全部动画并在按住时即刻换色。Flutter 仅在编辑器的测试模式播放特效。

特效不作用于堆叠键、工具栏、候选、预览气泡或备用键面板。叠加特效画在键盘内容上方（Android 位于气泡与备用键面板上方，iOS 在其下方）。分类符号层禁用邻键特效与 `wave` 下沉；展开候选面板或打开功能面板时暂停全部特效。`bubble` 和 `charFly` 仅在普通输入命令派发后显示解析出的单个字素簇，`charFly` 需要可见的候选栏。

iOS 26 玻璃键保留 `ripple`（着色强度 × 0.48）、`colorCycle`、`flash`、`outline`、`labelPop`、`shine`、全部叠加特效、`shake`、`lightWave`、`rainbowWave`；不执行 `sink`、`scale`、`bounce`、`jelly`、`lift`、`glow`、`swing` 及邻键位移/缩放（含 `wave` 下沉）。

常量与公式（逻辑像素，`D` 为按压时长 ms，`p` 按压进度、`r` 释放进度、`t` 动画进度均在 0–1）：
- 缓出 `e(t) = cubic-bezier(0.22, 1.0, 0.36, 1.0)`（iOS 原有键帽与邻键特效用 `1 − (1 − t)³`）；回弹 `back(t) = 1 + 2.70158(t − 1)³ + 1.70158(t − 1)²`。
- 通用时长 `L(m) = clamp(m × D, 120, 600)`（`m ≤ 3`）；飞行粒子时长 `F = clamp(5D, 480, 900)`；`domino` 下限 160 ms。`D = 0` 时关闭动画，所有下限不生效。
- 调色 `tone(c, Δh, w)`：色相旋转 `Δh°`（正模 `[0, 360)`，保留 alpha），再向 `#FFFFFFFF` 线性插值 `w`（缺省 0）。
- 固定抖动表 `J = [.12, .83, .45, .67, .29, .91, .05, .58, .36, .74, .18, .97]`，粒子 `i` 取索引 `(i + pressCounter) % 12`。
- 原点为触点（滑键时取重新命中触点）；`d` 为原点到目标键心距离，`R_kb` 为原点到键盘最远角距离，`w`、`h` 为触发键宽高。键帽每侧最多扩张 6 逻辑像素（阴影另计）。

| 键帽特效 | 绘制规则 |
|---|---|
| `none` | 保持几何尺寸和位置，按住时换色 |
| `sink` | 下移 `d × e(p)`：硬阴影（`shadowBlur == 0` 且 `shadowOffsetY > 0`）时 `d = max(1, shadowOffsetY)`，其余 `d = 1`；硬阴影随下沉缩入键帽底部，按下与恢复各用 `D` |
| `scale` | 绕键心缩放至 `1 − 0.08 × e(p)`，可逆无过冲，按下与恢复各用 `D` |
| `bounce` | 按下缩至 `1 − 0.10 × e(p)`，松开后用 `back(r)` 回到 1，时长 `D`（约过冲 1%） |
| `jelly` | `clamp(2D, 200, 400)` 内依次到达 0%/30%/50%/70%/100% 缩放 `(1,1)`、`(1.18,.82)`、`(.9,1.1)`、`(1.05,.95)`、`(1,1)`，各轴上限 `1 + 12 / 该轴尺寸` |
| `lift` | 上移 `3 × e(p)`，叠加 `#00000040` 阴影，下移 `3 × e(p)`、模糊 6 |
| `glow` | 叠加特效色阴影，偏移 0、模糊 8，alpha × `e(p)`，松手在 `D` 内淡出 |
| `flash` | 在标签之上按轮廓绘制特效色，alpha × `0.6 × (1 − t)`，时长 `L(1.6)` |
| `ripple` | 以触点为圆心画 `pressedBackground` 裁切到键帽轮廓，半径 `R × e(p)`（`R` 为到最远角距离），松开在 `D` 内扩至 `R` 并淡出 |
| `outline` | 特效色内描边宽 `2.5 × e(p)`，松手在 `D` 内淡出 |
| `labelPop` | 仅标签缩放 `1 + k × (min(1.45, 1 + 12/w) − 1)` 并上移 `3k`，`k = sin(πt)`，时长 `clamp(2D, 120, 400)` |
| `colorCycle` | 按住时特效色色相旋转 `47° × pressCounter` 作为底色，松开在 `clamp(3D, 300, 600)` 内插值回原底色 |
| `shine` | 宽 `band = max(14, 0.45w)`、高 `h` 的倾斜光带（横向斜切 `−0.35`）裁切在圆角内，中心由 `−band` 按 `e(t)` 扫至 `w + band`；水平渐变 alpha × `0`、`0.75`、`0`，时长 `L(2.6)` |
| `swing` | 绕键心按等距关键帧 `[0, −6, 5, −3, 1.5, 0]°` 摇摆，时长 `clamp(3D, 240, 480)`，iPhone 长键两端位移最多约 12 逻辑像素 |

| 叠加特效 | 绘制规则 |
|---|---|
| `none` | 关闭叠加 |
| `ring` | 键帽圆角矩形从 1× 扩至 1.7×，特效色描边宽 2，alpha `0.9 → 0`，时长 `L(1.8)` |
| `sparkle` | 8 个半径 3 的特效色圆点沿 `i × π/4 + 0.5J` 飞出 `(30 + 22J) × e(t)`，缩至 0.5× 并淡出，时长 `L(2.2)` |
| `confetti` | 12 个 5×9 矩形径向飞出、下落 18、旋转 `J × 360°`，固定调色板 `#FF6FA5`、`#3CCFA8`、`#FFC93C`、`#6C8CFF`、`#B98CFF`，时长 `L(2.2)` |
| `stars` | 5 颗四角星，偏移 `((J[(i+c)%12]−0.5)×1.8w, (J[(2i+c+8)%12]−0.5)×1.6h)`，尺寸 `10 + 8×J[(i+c)%12]`，30% 达峰值再淡出，缩放 `0.2 → 1` 旋转 90°；每颗延迟 `40i`，持续 `max(120, L(2.4)−160)` |
| `bubble` | 特效色字形以主题字体、字号 18 上升 40，缩放 `1 → 1.4` 淡出，时长 `L(3)` |
| `wave` | 以触点为圆心、线宽 3、半径 `0 → R_kb`、alpha `0.8 → 0`，时长 `L = L(3)`；其他键在 `(d/R_kb)×max(0, L−180 ms)` 后缩至 0.94×，缩小与恢复各 90 ms |
| `ink` | 3 个旋转椭圆，尺寸 `w × (0.9 + 0.7J)`、长宽比 0.8–1.2；缩放在 `L(2.4)` 内 `0.2 → 1.3`，alpha 在 `L(3)` 内从 0.35 淡出 |
| `charFly` | 特效色字形按 `e(t)` 从键心飞至候选栏 `(20, barH/2)`，缩至 0.6× 淡出，时长 `L(2.5)` |
| `firework` | 顶点 `(x₀, max(18, y₀ − 54))`，时长 `F`。前 26% 按 `up = e(t/0.26)` 上升画 `tone(c, 0, 0.4)` 尾迹（宽 2.4、尾长 `14(1−up)+3`）；后 74%（`q = (t−0.26)/0.74`）沿 `i×π/6 + 0.35J[i]` 炸开 12 条射线，最远 `(30+20J[i])e(q)`，尾端 `mix(0.25, 0.8, q)` 倍，下落 `12q²`，线宽 `2.8 → 1`，按 `i%3` 取 `tone(c, [0, 0, 42], [0, 0.5, 0.1])`，alpha × `1−q²` |
| `snow` | 8 片 6 瓣分叉雪花（主枝长 1，半径 0.5 处分叉至 `(0.76, ±0.26)`），时长 `F`。进度 `p = (t − 0.05×((3i)%8))/0.65`，尺寸 `s = 5 + 7J[3i+4]`，偏移 `((i/7−0.5)×104 + 12(J[i]−0.5) + 5 sin(2π(p+J[i])), −34 + 26J[2i+5] + (40+26J[i])p)`，旋转 `J[i]π + 1.2p`，描边宽 `1.5`，alpha 在 `p < 0.2` 淡入、其余 `min(1, (1−p)/0.4)` |
| `petals` | 8 片顶端带缺口花瓣（底尖 `(0, 0.5)`，控制点 `(±0.62, 0.15)`、`(±0.5, −0.45)`，顶缺口 `(−0.14, −0.5) → (0, −0.36) → (0.14, −0.5)`），时长 `F`。尺寸 `s = 10 + 5J[3i+4]`，先沿 `i×π/4 + 0.6J[i]` 飞出 `(20+22J[i])e(min(1, 2.2t))`，再叠加 `(26t, 46t² + 4 sin(2π(t+J[i])))`；翻转 `f = cos(2π(1.1t+J[i]))`，横缩放 `|f| < 0.3 ? 0.3s : fs`、纵缩放 `s`，旋转 `2πJ[i] + 2.6t`；颜色 `tone(c, 0, [0, 0.35, 0.15][i%3])`，`t ≥ 0.6` 淡出 |
| `hearts` | 6 颗心形（底尖 `(0, 0.46)`，双段贝塞尔经 `(±0.75, −0.06)`、`(±0.48, −0.56)`、`(±0.2, −0.46)`、`(±0.08, −0.42)`、`(0, −0.3)` 至 `(0, −0.22)`），时长 `F`。延迟 `40i` ms、持续 `F−200` ms，尺寸 `(11+8J[3i+4]) × clamp(back(min(1, p/0.3)), 0, 1.3)`，偏移 `((i/5−0.5)×70 + 5 sin(2π(p+J[i])), −6 − (34+30J[i])e(p))`，旋转 `0.8(J[i]−0.5)`，颜色 `tone(c, 0, [0, 0.3][i%2])`，`p ≥ 0.55` 淡出 |
| `coins` | 5 枚方孔铜钱（奇偶填充：半径 `0.5`/`0.41`/`0.36` 同心圆加 `[−0.13, 0.13]²` 方孔），时长 `F`。尺寸 `s = 17 + 5J[3i+4]`，抛物线 `arc = (t−0.4)/0.4`，偏移 `(((i/4−0.5)×128 + 14(J[i]−0.5))e(min(1, 1.3t)), −(30+30J[i])(1−arc²))`；翻转 `f = cos(2π(1.6t+J[i]))`，横缩放 `s×max(0.18, |f|)`、纵缩放 `s`，旋转 `0.7(J[i]−0.5)`；`f > 0` 用 `tone(c, 0, 0.25)`，否则原色，`t ≥ 0.65` 淡出 |
| `lanterns` | 3 盏灯笼（顶盖 `[−0.2, −0.5, 0.2, −0.38]`、灯身椭圆 `[−0.5, −0.4, 0.5, 0.32]`、底托 `[−0.2, 0.3, 0.2, 0.42]`、穗子 `[−0.04, 0.42, 0.04, 0.72]`），时长 `F`。尺寸 `s = 19 + 7J[3i+4]`，偏移 `((i/2−0.5)×78 + 3 sin(2π(t+J[i])), −4 − (30+32J[i])e(t))`，摆角 `0.12 sin(2π(t+J[i]))`，透明度 `t < 0.15` 淡入、`< 0.6` 为 1、其余 `(1−t)/0.4`；依次画半径 `1.15s`/`0.8s` 光晕（`tone(c, 25, 0.2)`，alpha × `0.12a`）、灯身（alpha × `a`）与上移 `0.04s` 的 `0.42s×0.5s` 亮芯（`tone(c, 30, 0.6)`，alpha × `0.75a`） |
| `bolt` | 4 条 5 段折线电光，时长 `clamp(2D, 200, 360)`。`step = ⌊age/55⌋`，闪烁 `[1, 0.45, 0.95, 0.3, 0.7, 0.4, 0.2][min(step, 6)]`；方向 `i×π/2 + 1.1J[i+step]`、长 `34 + 26J[2i+step+1]`，`k = 1..4` 法向交替偏移 `(−1)^(k+1)×(3+6J[i+k+step])`，`k = 5` 归零；先画宽 6 光晕（alpha × `0.32×flicker`），再画宽 2 `tone(c, 0, 0.65)` 电芯 |
| `pixels` | 12 颗像素块，时长 `L(3)`。边长 `J[i] > 0.5 ? 8 : 5`，沿 `i×π/6 + 0.5J[i]` 飞出 `(28+26J[i])e(t)` 并下落 `16t²`，中心对齐 `4` 逻辑像素网格；颜色 `tone(c, [0, 60, 180, −60][i%4])`，alpha 按 4 阶递减 `1 − ⌊4t⌋/4` |

| 邻键特效 | 绘制规则 |
|---|---|
| `none` | 关闭邻键特效 |
| `avoid` | 半径 `R = 2.1 × min(w,h)` 内的键沿原点到键心推出 `7f`（`f = 1 − d/R`），推出 `max(D, 60)`、恢复 `D`，每键合计最多 7（Android 受横向键距限制） |
| `shrink` | 同 `avoid` 的范围、衰减与时间，绕键心缩至 `1 − 0.12f`，合成缩放 ≥ 0.88 |
| `domino` | `L = clamp(3D, 160, 600)`，延迟 `(d/R_kb) × 0.6L`，持续 `0.4L`，竖向偏移 0 → −6 → 0 |
| `shake` | 键盘内容横向偏移 `[0, −4, 4, −3, 2, 0]`，时长 `clamp(1.6D, 180, 600)`，连发不触发 |
| `lightWave` | 需特效色，时长 `L = clamp(5D, 400, 900)`，画在键帽之上、叠加粒子之下。按归一化距离 `d = clamp(dist/R_kb, 0, 1)` 算 `k = (age − 0.6Ld)/(0.4L)`，`a = sin(πk)(1 − 0.45d)`；特效色填充（alpha × `0.34a`）并内缩 0.75 画宽 1.5 描边（alpha × `a`） |
| `rainbowWave` | 几何、时序与强度同 `lightWave`，基色取 `HSV(h = (330d + 47c) % 360, s = 0.78, v = 1)` |

并发上限：键帽状态 iOS 4 个、Android 8 个（满时结束最早释放态，全按住时新键用 `sink`）；叠加特效最多 6 组、72 图元；`lightWave` 与 `rainbowWave` 共用上限 2 道（触发时跳过 `wave` 下沉）；`wave` 与 `domino` 各保留最新一次；`shake` 从头重播不叠加；`avoid` 与 `shrink` 每键最多 2 脉冲。

**角标提示内缩（圆角避让）**：大圆角键帽的角标按以下公式内缩：
- `e = max(0, min(cornerRadius, keyWidth / 2) − 8)`
- `x = 5 + e × 0.45`（左右边距），`y = 3 + e × 0.18`（上下边距）

### B.8 颜色、尺寸、字体

- **颜色**：`#RGB`、`#RRGGBB`、`#RRGGBBAA`（RGBA 顺序）或 `transparent`。大小写不敏感，导出统一大写 8 位。
- **尺寸**：逻辑像素（Apple pt、Android dp、Windows/Linux DIP）。
- **字体族**：规范形式为逗号分隔字符串（如 `"PingFang SC, Microsoft YaHei UI"`），解析时也接受字符串数组。resolved JSON 固定输出字符串。最多 8 项，每项最多 64 字符。
- **字重**：9 档全部保留，平台不支持时向下取最近一档。

**背景图与市场配图**：
- 桌面候选框和模式提示共用 `pc.panel.backgroundImage`（候选框不透明度取 `pc.panel.background` 的 alpha，模式提示取 `pc.modeHint.background` 的 alpha）；移动键盘用 `mobile.keyboard.backgroundImage`。两个字段均可在 `light:` / `dark:` 覆盖，空字符串清除继承图。
- **内置背景图**：共 12 张基线 JPEG（`.jpg`），位于 `crates/keytao-theme/backgrounds/`，图片 ID 为去掉 `.jpg` 后的文件名：`ridge-day`、`ridge-day-panel`、`ridge-night`、`ridge-night-panel`、`sky-day`、`sky-day-panel`、`sky-night`、`sky-night-panel`、`leaves-day`、`leaves-day-panel`、`leaves-night`、`leaves-night-panel`。历史配图 `ink-mist`、`tidal-blue`、`dune-light` 不再随 App 捆绑，旧用户目录 `theme-backgrounds/` 中若仍存在可继续读取，导出与同步时按用户自选图处理。
- **本地导入图片**：编辑器「导入图片」接受 PNG、JPEG、WebP，上限 24 MiB、6400 万像素；按比例缩至最长边 ≤ 1600 px，保存为用户数据目录下的 `theme-backgrounds/custom-<SHA-256>.png`（哈希取自转换后的 PNG）。
- **市场主题配图**（见 `crates/keytao-app-core/src/market_pictures.rs`、`market.rs`）：上传主题到市场时，会自动打包主题引用的自定义图片（每个主题最多 **4 张**不同的 `custom-<SHA-256>` 图片）。上传前会剥离元数据并检查尺寸（最短边 ≥ 16 px、最长边 ≤ 1600 px、单张 ≤ 1 MiB）：合规范的无元数据 PNG 或基线 JPEG 直接复用，其余按槽位底色展平透明通道并重编码为基线 JPEG（质量逐级降至 ≤ 1 MiB），并按实际上传字节重写图片 ID。市场预览缩略图上限 480 px / 256 KiB，本机市场图片缓存位于 `market-pictures/`（预览 8 MiB + 原图 24 MiB）。从市场安装含配图主题时，App 自动下载对应图片到本地 `theme-backgrounds/`（支持 `.png` 与 `.jpg`）。
- **云同步与离线分享**：账号云同步同样将用户自选配图打包进主题归档（`crates/keytao-app-core/src/cloud_items/archive.rs`，单主题归档上限 12 MiB）。离线分享串与导出的 `.keytao-theme.json` 只携带图片 ID，跨设备使用自选图时需附带对应图片文件或在目标设备重新选图。

图片居中裁切铺满，按对应背景色 alpha 显示。带背景图时通常关闭候选分隔线（`pc.candidate.separatorVisible: false`），需要时可打开并用 8 位色指定不透明度：

```yaml
version: 3
meta: { id: example.image-separators, name: 背景图与候选分隔线 }
pc:
  panel:
    backgroundImage: ridge-day-panel
  candidate:
    separatorVisible: false
light:
  pc:
    candidate: { separatorColor: "#593C3220" }
dark:
  pc:
    candidate: { separatorColor: "#F5CFB320" }
```

### B.9 默认值单一来源

`crates/keytao-theme/default-theme.yaml` 是基础默认值唯一真源，Rust 编译内嵌并在解析链最底层应用。Android 与 iOS 通过 FFI 调用 Rust 解析获取默认主题，仅在 FFI 失败时回退到由测试校验一致性的静态回退 JSON。

### B.10 解析、未知字段与版本

导入解析（`source::parse_theme_source_json` / `parse_theme_source_yaml`）先反序列化为 `serde_json::Value`，再按 schema 逐字段校验：合法字段保留，非法字段丢弃并记入 `ImportReport`。

| 情况 | 处理 |
|---|---|
| 未知字段 | 忽略并报告；源文件落盘与分享时原样保留 |
| `version == 3` | 正常解析 |
| `version > 3` | 拒绝导入，提示更新 App |
| `version <= 2` 或缺失 | 拒绝导入（v2 仅用于本机 `theme.yaml` 迁移） |
| 字段类型错误、颜色不合法 | 丢弃该字段并报告（fail closed，不视为“无限制”） |

### B.11 校验上限

- 数值：按 `PC_NUMBER_BOUNDS` 与 `sanitize_mobile_number` clamp 并报告。
- 字符串：`meta.name`、`meta.author` 最多 64 字素簇；`labelSuffix`、`chineseText`、`englishText` 最多 4 字素簇。
- 结构：canonical JSON 最多 64 KiB，嵌套深度最多 8。
- 可读性：前景与背景对比度低于 3:1 时写入警告。按键底色 alpha 为 0 允许。

### B.12 安全与 id

主题视为不可信输入：不执行脚本或表达式，不做网络访问。
- 背景图仅接受上述 12 个内置 ID、3 个历史 ID、`custom-` 加 64 位小写十六进制哈希，或用于清除的空字符串；拒绝路径与 URL（见 `lib::is_theme_background_id`）。
- `meta.name`、`meta.author`：过滤控制字符和 bidi 覆盖字符（U+202A–U+202E、U+2066–U+2069），按纯文本渲染。
- `meta.id`：匹配 `^[a-z0-9][a-z0-9_-]*(\.[a-z0-9_-]+)*$`，长度 3–64，拒绝含 Windows 保留名分段（`con`、`prn`、`aux`、`nul`、`com1`–`com9`、`lpt1`–`lpt9`）。文件名直接用 `<id>.yaml`。
- 分享串解压上限 64 KiB，超出立即中止。导入永不写入 `theme.yaml` 的 `ui:` 本机设置。

### B.13 JSON Schema 草图

Schema 只描述类型和结构，数值上下限由校验器 clamp，未知字段只报告不拒绝。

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
    "colorList": { "type": "array", "items": { "$ref": "#/$defs/color" }, "oneOf": [{ "maxItems": 0 }, { "minItems": 2, "maxItems": 3 }] },
    "imageId": { "type": "string", "pattern": "^(|(ridge|sky|leaves)-(day|night)(-panel)?|ink-mist|tidal-blue|dune-light|custom-[0-9a-f]{64})$" },
    "weight": { "enum": ["ultralight", "thin", "light", "regular", "medium", "semibold", "bold", "heavy", "black"] },
    "common": {
      "type": "object",
      "properties": {
        "accentColor": { "$ref": "#/$defs/color" },
        "backgroundColor": { "$ref": "#/$defs/color" },
        "cornerRadius": { "type": "number" },
        "font": {
          "type": "object",
          "properties": {
            "family": { "oneOf": [{ "type": "string" }, { "type": "array", "items": { "type": "string" } }] },
            "weight": { "$ref": "#/$defs/weight" }
          }
        }
      }
    },
    "keyStyle": {
      "type": "object",
      "properties": {
        "background": { "$ref": "#/$defs/color" },
        "backgroundGradient": { "$ref": "#/$defs/colorList" },
        "backgroundGradientAngle": { "type": "number" },
        "foreground": { "$ref": "#/$defs/color" },
        "hintForeground": { "$ref": "#/$defs/color" },
        "pressedBackground": { "$ref": "#/$defs/color" },
        "pressedForeground": { "$ref": "#/$defs/color" },
        "borderColor": { "$ref": "#/$defs/color" },
        "borderWidth": { "type": "number" },
        "cornerRadius": { "type": "number" },
        "shadowColor": { "$ref": "#/$defs/color" },
        "shadowOffsetX": { "type": "number" },
        "shadowOffsetY": { "type": "number" },
        "shadowBlur": { "type": "number" },
        "pressedShadowColor": { "$ref": "#/$defs/color" },
        "highlightColor": { "$ref": "#/$defs/color" },
        "highlightOffsetX": { "type": "number" },
        "highlightOffsetY": { "type": "number" },
        "highlightBlur": { "type": "number" },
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
    "keyColors": {
      "type": "object",
      "propertyNames": { "enum": ["background", "foreground", "hintForeground", "pressedBackground", "pressedForeground", "borderColor", "shadowColor", "pressedShadowColor", "highlightColor", "pressEffectColor"] },
      "additionalProperties": { "$ref": "#/$defs/color" }
    },
    "mobile": {
      "type": "object",
      "properties": {
        "keyboard": {
          "type": "object",
          "properties": {
            "background": { "$ref": "#/$defs/color" },
            "backgroundImage": { "$ref": "#/$defs/imageId" },
            "backgroundGradient": { "$ref": "#/$defs/colorList" },
            "backgroundGradientAngle": { "type": "number" },
            "backgroundOpacity": { "type": "number" },
            "backgroundTexture": { "enum": ["none", "grain", "dots", "grid", "scanlines"] },
            "backgroundTextureColor": { "$ref": "#/$defs/color" },
            "backgroundTextureScale": { "type": "number" },
            "keySurface": { "const": "flat" },
            "pageBackground": { "$ref": "#/$defs/color" },
            "motion": { "type": "object" },
            "key": {
              "allOf": [
                { "$ref": "#/$defs/keyStyle" },
                { "properties": { "swipeHintForeground": { "$ref": "#/$defs/color" }, "swipeHintVisible": { "type": "boolean" } } }
              ]
            },
            "keyTypes": {
              "type": "object",
              "propertyNames": { "enum": ["character", "function", "space", "enter", "backspace", "shift"] },
              "additionalProperties": { "$ref": "#/$defs/keyStyle" }
            },
            "keyClasses": {
              "type": "object",
              "propertyNames": { "enum": ["accent"] },
              "additionalProperties": { "$ref": "#/$defs/keyStyle" }
            },
            "keyStates": {
              "type": "object",
              "propertyNames": { "enum": ["selected", "shiftOn"] },
              "additionalProperties": {
                "allOf": [
                  { "$ref": "#/$defs/keyColors" },
                  { "properties": { "backgroundGradient": { "$ref": "#/$defs/colorList" }, "backgroundGradientAngle": { "type": "number" } } }
                ]
              }
            },
            "keyRows": { "type": "object", "propertyNames": { "pattern": "^[0-7]$" }, "additionalProperties": { "$ref": "#/$defs/keyColors" } },
            "keyIds": { "type": "object", "propertyNames": { "pattern": "^[a-z0-9]$" }, "additionalProperties": { "$ref": "#/$defs/keyColors" } },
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
  id: example.mint-glass
  name: 薄荷玻璃
  author: example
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

每段 YAML 都可以保存为用户数据目录下的 `themes/<meta.id>.yaml`，再从主题库的「定制」分组选用。每个主题使用独立的 `meta.id`。

### 按键发光

将 `shadowOffsetY` 设为 0，搭配非零 `shadowBlur` 与彩色 `shadowColor`，即可在键帽周围画光晕；按住时用 `pressedShadowColor`。Android 模糊需 API 28+。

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

在 `key` 配置基础特效，再用 `keyTypes` 为指定键型叠加不同特效，可在键盘编辑器「效果测试」中预览。

![按键特效三层组合演示](images/demo/press-effects.gif)

```yaml
version: 3
meta: { id: example.press-glow, name: 发光键帽与回车光环, appearance: both }
mobile:
  keyboard:
    key: { pressEffect: glow, pressDuration: 160, pressEffectColor: "#267BFFCC" }
    keyTypes:
      enter: { pressOverlay: ring }
```

糖果胶囊键帽可用 `bounce` 回弹，回车加彩纸，退格用果冻和横向晃动：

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

墨水屏可将 `pressDuration` 设为 0，保留按住换色并关闭全部动画：

```yaml
version: 3
meta: { id: example.press-eink, name: 墨水屏按键反馈, appearance: both }
mobile:
  keyboard:
    key: { pressDuration: 0 }
```

### 键盘背景渐变

`backgroundGradient` 接受两到三个等距色标，同时设置 `background` 作为不识别渐变时的纯色回退。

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

用 `#RRGGBBAA` 控制键帽透明度让渐变透出（`B3` 约 70% 不透明度）：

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

用 `keyTypes` 给字符、功能、空格、回车分色，再用 `keyClasses` 强调 `style: accent` 按键，叠加顺序见 [B.7](#b7-按键样式与选择器)。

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

给 `key` 设 `backgroundGradient`，未按下时画渐变；功能键和强调键默认有纯色底色，会盖住 `key` 渐变，可分别覆盖：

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

在 `common.font.family` 按优先级用逗号分隔列出字体，解析器依序查找可用字体与等价字体，最终回退系统默认字体：

```yaml
version: 3
meta: { id: example.serif, name: 衬线字样 }
common:
  font:
    family: "Noto Serif SC, Songti SC, STSong, Georgia, serif"
    weight: regular
```

### 胶囊键帽与彩色柔影

`cornerRadius: 24` 可让短边较窄的键帽呈胶囊形，配合下移与模糊得到彩色柔影：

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

键帽与键盘同色，右下投阴影、左上投高光；将 `pressedShadowColor` 设为 `transparent` 后，按下时既无阴影也无高光：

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

深色变体用 `[]` 清除基础层继承的渐变色标：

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

文字与实际叠加背景后的对比度建议 ≥ 4.5:1。可在预览中分别切到浅色和深色核对键字、提示字、候选文字与选中项：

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

在 App「皮肤与键盘 → 主题库」选中主题，点「复制分享串」「导出文件」或上传至市场。接收方可「粘贴导入」分享串或 JSON，也可「导入文件」选择 `.keytao-theme.json`，导入后出现在「定制」分组内置主题之后。[分享格式与自选配图规则](#c-分享与导入)

### 在键盘里切换主题

点手机键盘工具栏功能面板键（默认左上角）打开功能面板，在「键盘切换」下方的「主题 · 纯色」「主题 · 定制」点选即可换肤。iOS 需开启「允许完全访问」。列表沿用 App 主题库分类与隐藏设置，内置图片主题直接使用随 App 提供的 12 张配图。

### Material You

Material You（`keytao.material-you`）在 Android 12+ 系统调色板可用时出现在「定制」分组并作为 Android 默认主题排在首位。系统壁纸颜色写入 `themes/.system-palette.json`；壁纸更新后，处于未选主题或选中 Material You 时自动重新编译。使用 Material You 时 App 的强调色覆盖暂停生效。iOS 与桌面端不列出此主题。

### 默认主题

未选过主题时，由 `theme_store::default_theme_id_for` 按当前平台决定默认主题：

| 平台 | 默认主题 | 名称 |
| --- | --- | --- |
| macOS | `keytao.macos` | macOS |
| Windows | `keytao.windows` | Windows 11 |
| Linux（所有桌面，含 KDE） | `keytao.gnome` | GNOME |
| iOS | `keytao.liquid-glass` | 液态玻璃 |
| Android（有有效系统调色板） | `keytao.material-you` | Material You |
| Android（无有效系统调色板） | `keytao.flow` | 流光 |

未选主题状态不向 `theme.yaml` 写入 `themeId`，也不会作为已选主题同步到其他平台；仅显式选过主题时记录并同步。

以下情况视为未选主题，使用当前平台默认主题：
- 无 `theme.yaml` 或文件不可读；
- 无 `themeId`（含仅改过外观模式或行为开关）；
- 历史 `keytao.system`、未改动的 `keytao.standard`、自动生成且未改动的 `my.current`，或未知 `keytao.*` ID。

已显式选过 `keytao.macos`、`keytao.windows`、`keytao.gnome` 的安装直接保留该内置主题；其他已退役内置主题（含 `keytao.default` 与改动过的 `keytao.standard`）自动保留同名用户副本并保持选中。

快捷控件改强调色、底色、圆角、字体、字重、字号或横竖排时，改动记在 `themes/.theme-adjustments.json`，编译时从原主题源叠加计算：与原 `accentColor` 相同的强调表面与指示器一并换色，`selectedForeground` 与 `selectedBackground` 协同保持对比度 ≥ 4.5:1。

### 主题库分类与展示规则

全库共 **13 款内置主题**，分为「纯色」与「定制」两组（见 `theme_store::BUILT_IN_THEMES` 与 `SOLID_BUILT_IN_IDS`）：

| 分类 | 内置主题与收录规则 |
| --- | --- |
| 纯色 | 留白（`keytao.blank`）、蜜桃（`keytao.peach`）、荧屏（`keytao.phosphor`） |
| 定制 | 流光（`keytao.flow`）、键帽（`keytao.keycap`）、远山（`keytao.ridge`）、晴空（`keytao.sky`）、叶影（`keytao.leaves`）、Material You（`keytao.material-you`，仅 Android 有系统调色板时提供）、液态玻璃（`keytao.liquid-glass`）、macOS（`keytao.macos`，仅 macOS 提供）、Windows 11（`keytao.windows`，仅 Windows 提供）、GNOME（`keytao.gnome`，仅 Linux 提供），以及所有用户主题（排在内置主题之后） |

当前平台默认主题属于「定制」时排在该组第一位，其余按上表顺序排列。若设备已选中或同步了另一桌面系统主题（如在 macOS 上选中 `keytao.windows`），该主题仍在列表保留并正常渲染。内置主题可「移出主题库」隐藏并从菜单恢复；删除和改名仅适用于用户主题。[主题图鉴](themes/README.md)

---

## C. 分享与导入

### C.1 分享串

```
keytao-theme:3:<base64url_nopad(zlib(canonical_json(source)))>
```

- `3` 是 `THEME_SOURCE_VERSION`，不解压即可判断版本。实现见 [share.rs](../crates/keytao-theme/src/share.rs)。
- 导出的是主题源 partial（非解析结果），避免固化派生值。
- canonical JSON：按 RFC 8785（JCS）序列化（键按 UTF-16 码元排序），字符串经 Unicode NFC 归一化，颜色统一大写 8 位，`font.family` 统一为逗号分隔字符串，等于默认值的显式字段保留。
- 粘贴解码前清洗所有空白、零宽字符（U+200B–U+200D、U+FEFF）与 BOM（保留纯 JSON 字符串内空格）。
- 分享串超过 `4000` 字符（`THEME_SHARE_FILE_THRESHOLD`）时，界面引导改用文件分享。

**粘贴导入**只接受分享串或以 `{` 开头的 JSON，不接受 YAML（避免聊天软件破坏缩进与标点）。只在用户点击“粘贴导入”时读取剪贴板。

**文件导出**为 `<id>.keytao-theme.json`（canonical JSON）。带自选背景图的跨设备分享可使用市场或账号云同步，见 [B.8](#b8-颜色尺寸字体)。

### C.2 上限

| 检查 | 规则 |
|---|---|
| 前缀版本号 | 大于 3 拒绝 |
| 分享串长度 | 清洗后 ≤ 96 KiB（`THEME_SHARE_MAX_TEXT_BYTES`） |
| 解压后大小 | ≤ 64 KiB（`MAX_THEME_SOURCE_BYTES`），超出立即中止 |
| 内容校验 | B.10、B.11、B.12 |
| 导入报告 | 丢弃字段、clamp 字段、未知字段与对比度警告 |

### C.3 冲突规则

判重基于便携源 canonical JSON 的 SHA-256（`share::resolve_import_conflict`）：

| 情况 | 处理 |
|---|---|
| id 不存在 | 直接安装 |
| id 相同且哈希相同 | 提示“已安装”，不写入 |
| id 相同但内容不同 | 默认**另存为副本**（id 加 `-2`、`-3` 后缀，名称加“（副本）”），也可选覆盖 |
| id 与内置主题（`keytao.*`）相同 | 只能另存为副本（迁入 `my.*` 命名空间） |
| 覆盖的是当前主题 | 立即重新编译 `theme.yaml` |

### C.4 分享时排除的内容

`theme.yaml` 的 `ui:` 本机设置、`themeId`/`themeHash`/`compiledHash`/`resolvedUi`、`keyboard.yaml` 布局与几何、按键行为字段及本机路径字段。

---

## D. App 编辑体验

打开「皮肤 → 编辑主题」，在「编辑目标」选浅色或深色即可修改对应外观并实时预览。[查看编辑器截图与操作步骤](themes/README.md#编辑主题)

| 区块 | 控件 | 字段 |
|---|---|---|
| 主题库 | 纯色、定制两组同页展示；菜单提供复制、导出、移出内置主题或删除用户主题 | `themes/*.yaml`、`themeId` |
| 顶部操作 | 粘贴导入、复制分享串、导出文件、导入文件、恢复内置主题 | C.1、C.3 |
| 外观 | 分段控件：自动 / 浅色 / 深色 | `theme.yaml` `ui.colorScheme`（本机） |
| 编辑目标 | 分段控件：浅色 / 深色，决定写 `light:` 还是 `dark:` | B.5 |
| 通用 | 强调色、背景色、圆角、字体族、字重 | `common.*` |
| PC 面板 | 方向、材质、字号、背景与背景图、边框、四边内边距、间距、阴影、候选/翻页/模式提示配色与开关 | `pc.*` |
| 键盘 | 背景、渐变、背景图、纹理、键帽/键型/键类/状态配色、边框、阴影、高光、特效、动效时长、工具栏 | `mobile.keyboard.*` |
| 候选栏 | 字号缩放、注释字号与位置、栏背景、展开背景、词条与边框配色 | `mobile.candidateBar.*` |

**平台能力**：编辑器字段可用性由 `editor::editor_capabilities`（[editor.rs](../crates/keytao-theme/src/editor.rs)）统一返回，不支持的平台控件显示灰态，Linux kimpanel 路径桌面项全灰。

**实时预览**：桌面候选与移动键盘预览直接读取 Rust 解析后的 JSON，每项支持恢复默认（移除该字段）。

**编辑内置主题**：首次改动时自动复制为 `my.<slug>-<10位十六进制>`（见 `theme_store::unused_copy_id`）再保存修改。
