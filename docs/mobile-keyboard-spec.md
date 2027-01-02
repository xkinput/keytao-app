# KeyTao 移动端自定义键盘规范（v2）

本文档定义 KeyTao Android / iOS 软键盘的声明式配置格式、助记绑定机制、方案推荐绑定、内置键盘清单与导入导出协议。相关实现位于 `crates/keytao-theme/src/mobile_layout.rs` 与 `crates/keytao-theme/src/keyboard_store.rs`。

---

## 1. 架构与文件职责

与 `docs/theme-spec.md` 的主题源/编译分离原则一致：

| 路径 | 职责 | 写入方 | 参与分享 |
|---|---|---|---|
| `crates/keytao-theme/keyboards/*.yaml` | 内置键盘布局（随应用编译内嵌） | 仓库维护 | 可导出 |
| `<userRoot>/keyboards/<id>.yaml` | 用户导入或自定义的键盘源文件（YAML v2） | App / 导入器 | 是 |
| `<userRoot>/keyboard.yaml` | 当前生效键盘（及其已合并变体）的编译落盘文件（含 `keyboardId`、`keyboardHash`、可选 `keyboardVariant` 与 `keyboardLastVariants`） | `keyboard_store::apply_keyboard` | 否 |
| `<userRoot>/android_ime.json` / `ios_ime.json` | 本机交互与显示开关（如 `mnemonicHintsEnabled`、`numberRowEnabled`） | App / IME 面板 | 否 |

- **共享解析**：Android（JNI `resolveKeyboardJson`）、iOS（C FFI `keytao_resolve_keyboard_json`）与 Flutter 预览（`ime_settings`）全部消费 `keytao-theme::mobile_layout` 的统一解析 JSON。
- **继承默认附属层**：当 `inheritsDefaultLayers` 为 `true`（默认）时，未显式覆盖的 `numberRows`、`symbolRows`、`layers` 与几何参数自动继承 `default-keyboard.yaml`，使自定义键盘源与分享串保持精简（通常 2–8 KB）。
- **手改保护**：若用户直接手改过 `<userRoot>/keyboard.yaml`（无匹配的内置 `keyboardId`/`keyboardHash`），输入法按文件原样渲染（`builtIn: false`、`adaptiveHeight: false`）且升级 App 时不会覆盖；在 App 内切换到其他键盘时会重新生成 `keyboard.yaml`。
- **残留清理保护**：`crates/keytao-app-core/src/package_orphans.rs` 与 `crates/keytao-app-core/src/package_migration.rs` 将 `themes/`、`keyboards/`、`theme.yaml`、`keyboard.yaml` 及系统元文件排除在残留文件之外。

---

## 2. 键盘配置格式（version: 2）

### 2.1 顶层字段

```yaml
version: 2

meta:
  id: "keytao.keydo30"            # 唯一 ID；内置使用 keytao.*，用户/导入建议使用 <namespace>.<name> 或 my.*
  name: "Colemak DH"              # 界面展示名称（必填，非空；市场上传限制 1–64 字符）
  variantName: "26 键"            # 可选：主变体名称（仅含 `variants` 时需要，1–20 字符，缺省为「默认」）
  author: "KeyTao"                # 可选作者
  description: "Colemak-DH 30键，含我流音形助记"  # 可选说明
  recommendedSchemas: ["keydo"]   # 可选：推荐绑定此键盘的 Rime 方案 ID 列表（精确匹配，忽略大小写）

inheritsDefaultLayers: true       # 默认 true：未声明的 numberRows/symbolRows/layers/几何继承默认布局
numberRow: auto                   # auto（跟随常驻数字行开关）| embedded（键盘自带顶部数字行）| hidden（隐藏开关）
adaptiveHeight: true              # 可选：覆盖解析 JSON 中的 adaptiveHeight（省略时内置为 true，自定义为 false）

# 几何尺寸（可选，省略则继承默认；所有数值经 sanitize clamp）
height: 238                       # Key area only, 160–420 dp
candidateBarHeight: 50            # 36–96 dp
bottomInset: 0                    # 0–80
horizontalGap: 4                  # 0–24
verticalGap: 6                    # 0–24
outerInset: 6                     # 0–32
maxKeyHeight: 54                  # 36–84
symbolAutoReturn: false
phrases: ["谢谢", "好的", "收到", "稍等", "我在路上"]

# 键盘专属颜色分组（可选，支持明暗两套覆盖；未设字段继承当前主题）
keyGroups:
  row1:
    light: { background: "#F5DEB3", foreground: "#263442", hintForeground: "#6B5A3E", borderColor: "#E0C48D" }
    dark:  { background: "#4A3F2B", foreground: "#F5E9D3", hintForeground: "#C9B48C", borderColor: "#63543A" }

# 主键盘行（必填，非空二维按键数组）
rows:
  - [ ... ]

# 可选覆盖
numberRows: ...
symbolRows: ...
layers:
  custom_layer:
    - [ ... ]
```

### 2.2 按键定义（`MobileKey`）

| 字段 | 类型 | 说明 |
|---|---|---|
| `label` | `string` | 主显示文本。空格键仅当标签为空或 `空格`/`Space`/`スペース`（以及宽键 `weight >= 1.5` 上的 `空白`）时由方案名替换，用户手改文字始终原样显示；回车键仅当标签为空或 `↵`/`↩`/`⏎`/`换行`/`回车`/`确认`/`Return`/`Enter` 时由输入框动作名替换；`ABC` 指向主键盘时按原文字显示。 |
| `accessibilityLabel` | `string?` | 可选的无障碍朗读标签（TalkBack / VoiceOver 优先使用此值，省略时回退命令/显示标签；在编辑器中修改 `label` 时自动清除旧值） |
| `value` | `string?` | 默认输入值（省略 `action` 时自动生成 `input` 命令） |
| `asciiLabel` / `asciiValue` | `string?` | 英文 / ASCII 模式下的标签与输入值。英文模式下点击按 `asciiAction` → `asciiValue` → `action`/`value` 生效；中文模式下仅当 `asciiValue` 与 `value` 互为全半角/中英标点搭档（U+FF01–FF5E 及内置标点搭档表）且未设置显式 `action` 与 `rimeValue` 时，才作为 `rimeInput` 编码发往 Rime（回退 `value`），修改 `value` 后残留的不相关 `asciiValue` 不再劫持中文输入。 |
| `rimeValue` | `string?` | 中文模式下发往 Rime 引擎的编码串（如三拼主键发送 `q`–`b`、注音发送大千键位、日语 12 键发送 `kagiroi_flick` 单字母编码），优先级低于显式 `action`、高于 `asciiValue` 搭档与 `value`；英文模式和符号层不读取此字段。 |
| `weight` | `f32?` | 相对键宽（clamp `0.25..=8.0`，默认 `1.0`） |
| `rowSpan` | `u8?` | 纵向跨行数（`1..=8`），可用于左侧符号栈列（如三拼/九键）或行尾跨行键（如日语 12 键跨第 3–4 行的回车键） |
| `stack` | `MobileKeyStackItem[]` | 常用符号列表，按数组顺序显示，超出可见区域时可上下滑动。轻点一项输入它的内容（遵循与普通键相同的中文/英文/符号层解析顺序）。 |
| `stackItemHeight` | `f32?` | 每个符号项的高度，范围 24–96 dp（iOS 为 pt）。省略时按区域高度平均显示至多四项，每项至少 24。 |
| `style` | `string?` | 兼容 v1 `"accent"` |
| `group` | `string?` | 引用顶层 `keyGroups.<name>` 或内置语义组（如 `tone`：未定义 `keyGroups.tone` 时采用当前主题功能键配色，用户自定义 `keyGroups.tone` 优先） |
| `hint` | `string?` | 普通键的左上角提示。自定义位置使用 `slots`。 |
| `icon` | `string?` | Shift 和回删键的键面样式。未写时仅标签为空或为已知图标符号（`⇧`/`⇪`/`⌫`）显示图标，自定义文字直接显示；显式设为 `outline`（线框）或 `filled`（实心）时强制显示图标，设为 `label` 时始终显示键面文字。中英切换键设为 `label` 时固定显示 `label` 的文字，不随中英状态变成图标。 |
| `slots` | `MobileKeySlots?` | 常规键面多区域小字（见 2.3） |
| `mnemonic` | `MobileKeyMnemonic?` | 键盘助记数据（见 2.4） |
| `action` / `asciiAction` | `MobileCommand?` | 点击命令。中文模式下非符号层按 **显式 `action` → `rimeValue` → 搭档 `asciiValue` → `value`** 生效；其中文本命令（`input`、`directInput`、`rimeInput`）若其 `value` 为空或与按键 `value` 相同，不视作覆盖 `rimeValue`/搭档 `asciiValue` 的显式动作。符号层文本键维持 `directInput`。 |
| `swipeUp` / `swipeDown` | `MobileCommand?` | 上滑 / 下滑命令（退格键若显式配置 `swipeUp`/`swipeDown` 优先执行，未配置时维持上滑清空/下滑恢复手势） |
| `swipeLeft` / `swipeRight` | `MobileCommand?` | 左滑 / 右滑命令（可选；空格与退格保留内置左右滑动手势，不使用此二字段） |
| `longPress` / `asciiLongPress` | `MobileCommand?` | 当前语言的长按命令。退格键未配置长按时按住连续删除，配置了长按（无论是否与 `swipeUp` 相同）即执行长按命令；旧版未带顶层 `keyRules` 标记的文档在读取时，仅当退格键的 `swipeUp` 与 `longPress`/`asciiLongPress` 同为 `edit: clearAll` 时自动清除残留长按，其他长按命令与带 `keyRules: "v2"` 的新文档均原样保留。空格键配置长按时优先于语音输入。 |
| `alternates` / `asciiAlternates` | `MobileKeyAlternate[]` | 长按候选弹窗。若当前语言同时配置了 `longPress`/`asciiLongPress` 且候选中没有任何一项与之等价（文本命令按相等或标点搭档表判等），则自动将该长按命令插入为第一项默认候选，不再被候选列表隐藏。 |

T9 键盘、三拼和数字键盘共用这套符号栏。用 `rowSpan` 调整整栏高度，增删 `stack` 条目即可改变数量。例如，数字层可用以下按键配置。

```yaml
label: "+"
rowSpan: 3
stackItemHeight: 40
stack:
  - { label: "+", value: "+" }
  - { label: "−", value: "-" }
  - { label: "×", value: "*" }
  - { label: "÷", value: "/" }
  - { label: "=", value: "=" }
```

### 2.3 常规键面多槽位（`slots`）

```yaml
slots:
  topLeft: "Q"                  # 左上角小字
  topCenter: "ˉ"                # 顶部居中（亦用于日语 12 键上滑假名提示）
  topRight: "↑"                 # 右上角小字（未填时回退 key.hint）
  centerLeft: "い"              # 左侧居中（用于日语 12 键左滑假名提示）
  centerRight: "え"             # 右侧居中（用于日语 12 键右滑假名提示）
  labelSub: "z"                 # 主标签右侧次/加粗标记（如 "zh" + "z"）
  bottomLeft: ""                # 左下小字
  bottomCenter: "a,an,ang 一"   # 底部单行提示（亦用于笔画名称与日语 12 键下滑提示）
  bottomRight: ""               # 右下小字
  bottomLines: ["line1", "line2"] # 底部多行提示（优先于 bottomCenter）
```

### 2.4 键盘助记（`mnemonic`）

助记不再作为系统级硬编码功能绑定 `keytao` 方案 ID，而是直接声明在键盘配置的按键上：

```yaml
mnemonic:
  top: "zh"                  # 主标右上角声母/笔画标记（如 zh、ch、sh、丿、丨、丶、㇕、一、~、∅）
  topBadge: "月"             # 可选：紧邻 top 的代表字根（如我流 U 键「丿 月」、A 键「㇕ 氵」）
  bottomLines:               # 底部 1–2 行韵母或字根提示
    - "iu ua"
  tone: outer                # outer | special | brand | guide
  group: stroke              # 可选：开启助记时覆盖使用的 keyGroups 分组名
  hideRegularSlots: true     # 默认 true：开启助记时隐藏常规 hint/slots
```

- **自动检测 `hasMnemonics`**：解析器遍历全部按键，只要存在任意非空 `mnemonic`，输出 JSON 中 `hasMnemonics = true`，否则为 `false`。
- **设置项显隐**：Flutter 键盘设置页与 Android/iOS 键盘内设置面板**仅在 `hasMnemonics == true` 时显示「开启键盘助记」开关**；否则不显示。
- **默认值**：`mnemonicHintsEnabled` 默认为 `false`（即助记版键盘默认不显示助记，需用户打开开关后展示）。
- **渲染条件（Android / iOS 一致）**：`mnemonicHintsEnabled && layout.hasMnemonics && layer == "letters" && !isEnglishMode && !asciiMode`。

### 2.5 命令类型（`MobileCommand`）

支持以下标准命令类型（`{ type, value?, fallbackValue? }`）：

- **输入类**：`input`、`rimeInput`、`directInput`
- **基础功能键**：`backspace`、`enter`、`space`、`shift`、`reset`、`handwriting`（手写区）
- **层与模式**：`keyboardMode`（`letters`、`numbers`、`symbols:last`、`emoji:last`、`editor`、`back` 或自定义层名）、`mode`（`toggle`/`chinese`/`english`）
- **光标与编辑（`edit`）**：`selectAll`、`cut`、`copy`、`paste`、`tab`、`lineStart`、`lineEnd`、`cursorLeft`、`cursorRight`、`cursorUp`、`cursorDown`、`undo`、`redo`、`deleteWord`、`clearAll`、`forwardDelete`、`repeatCommit`
- **布局与系统**：`oneHanded`、`floating`、`keyboardPicker`、`nextInputMethod`、`openPage`、`panel`、`setting`、`keyboardProfile`
- **Rime 交互**：`rimeMenu`、`rimeSchema`、`rimeOption`、`nextPage`、`previousPage`

### 2.6 常驻数字行

- 保留用户可配置的「常驻数字行」（`numberRowEnabled`）：
  - 当键盘声明 `numberRow: embedded`（自带顶部数字行）或 `hidden` 时不再重复插入。
  - 当 `numberRow: auto` 且开关打开时，插入独立 10 键数字行（`1..0`，提示 `!@#$%^&*()`），不再按第一行列数截断。

### 2.7 键盘变体（`variants`）

同一个键盘可以包含多个变体。主键盘定义公共部分，每个变体以局部覆盖的方式声明差异，格式保持 `version: 2`：

```yaml
version: 2
meta:
  id: keytao.keytao26
  name: 键道6
  variantName: "26 键"          # 主变体名称（1–20 字符，仅存在 variants 时需要）
  recommendedSchemas: [keytao, keytao-dz, keytao-bj, keytao-yjl, xmjd6, txjx, snow_jiandao]
rows: ...
variants:
  - id: semicolon               # [a-z0-9_-]{1,32}，键盘内唯一，不可为 "main"，最多 8 个变体
    name: "分号键盘"             # 1–20 字符
    # recommendedSchemas: [...] # 可选；省略时继承主键盘列表
    keyGroups:
      guide:
        light: { borderColor: "#6BA3FF" }
        dark:  { borderColor: "#6BA3FF" }
    rows: ...                   # 仅写与主键盘不同的字段
```

- **继承与合并**：变体中的顶层字段替换主键盘同名字段；`keyGroups` 与 `layers` 按键名合并（变体中将对应键设为 `null` 可移除从主键盘继承的分组或层）；未声明的字段（如 `asciiRows`、`height`、`recommendedSchemas`）继承主键盘。无效或损坏的变体会被跳过并产生警告，主键盘始终可用。
- **寻址与记忆**：所有既有接口以 `<keyboard id>#<variant id>` 寻址变体（`#` 不允许出现在键盘 ID 或变体 ID 中，不改动任何 C / JNI / Dart 桥接签名）。`<id>#main` 指向主变体；不带 `#` 的纯 `<id>` 自动使用本机上次选用的变体，否则使用主变体。
- **编译产物（`keyboard.yaml`）**：写入所选变体合并后的完整文档（不含 `variants`），并附带 `keyboardVariant` 与 `keyboardLastVariants`（记住每个键盘最近使用的变体）。两者与 `keyboardId` 同样不参与 `keyboardHash` 计算，移动端键盘实现无需理解变体继承。升级 App 后未手改的内置键盘编译文件会自动刷新到新版对应变体，手改过的 `keyboard.yaml` 保持原样。
- **解析 JSON 元数据字段**：`mobile_layout_json` 与 `mobile_layout_preview_json` 输出以下字段，供 Android、iOS 与 Flutter 直接消费：
  - `builtIn`（`bool`）：当前布局是否来自内置键盘（含其变体）。手改过的 `keyboard.yaml` 或用户自定义键盘为 `false`。
  - `adaptiveHeight`（`bool`）：是否启用按屏幕高度自适应的默认总高。内置键盘及其未修改尺寸的用户副本默认为 `true`；修改尺寸后或手改 `keyboard.yaml` 时为 `false`（源文档可通过顶层 `adaptiveHeight` 显式覆盖）。
  - `variantId`（`string?`）：多变体键盘当前解析的变体 ID（如 `"main"`、`"semicolon"`、`"4x4"`、`"romaji"`）；无变体键盘省略此字段。
- **编辑与分享**：`get_keyboard_document("<id>#<variant>")` 返回合并后的布局；保存至 `<id>#<variant>` 仅把相对主键盘的差异写入该变体；保存主变体时保留各变体，并将主变体删除但变体仍在使用的 `keyGroups` 或 `layers` 复制到对应变体中。复制、导出、分享串与导入携带全部变体。不识别 `variants` 的旧版 App 会忽略该字段并使用主键盘。
- **旧 ID 迁移**：以下历史内置 ID 在编译文件、`apply`、`get/save document`、复制、导出、删除与重命名等入口自动迁移（导入时按内置 ID 冲突处理，生成 `my.<name>` 副本）：
  - `keytao.keytao30` → `keytao.keytao26#semicolon`
  - `keytao.lssp_4x4` → `keytao.lssp_3x5#4x4`
  - `keytao.calm26` → `keytao.qwerty26`

---

## 3. 内置键盘布局

按库内固定顺序排列：

| 编号 | ID | 名称 | 变体 | 含助记 | 推荐绑定方案（精确 schema ID） |
|---|---|---|---|---|---|
| 1 | `keytao.qwerty26` | 标准 26 键（默认） | — | 否 | `rime_ice`、`rime_frost`、`rime_frost_moqi_single_xh`、`rime_mint`、`rime_mint_flypy`、`wanxiang`、`wanxiang_lite`、`wanxiang_pro`、`wanxiang_pure`、全部 `double_pinyin*` 与 `rime_frost_double_pinyin*`、全部 `luna_*`、`pinyin_simp`、`snow_pinyin`、`terra_pinyin`、`terra_pinyin_12345`、`wubi86`、`wubi98`、`wubi_pinyin`、`wubi_trad`、`wubi86_jidian`、`wubi98_mint`、`rime_frost_wubi86`、全部 `wubi06_*` |
| 2 | `keytao.keytao26` | 键道6 | `main`（26 键）、`semicolon`（分号键盘） | 是 | `keytao`、`keytao-dz`、`keytao-bj`、`keytao-yjl`、`xmjd6`、`txjx`、`snow_jiandao` |
| 3 | `keytao.keydo30` | Colemak DH | — | 是 | `keydo` |
| 4 | `keytao.pinyin9` | T9 键盘 | — | 否 | `keytao_pinyin_t9`、`t9`、`rime_frost_t9`、`wanxiang_t9` |
| 5 | `keytao.lssp_3x5` | 李氏三拼 | `main`（3×5）、`4x4`（4×4） | 否 | `triple_pinyin_lssp` |
| 6 | `keytao.bopomofo` | 注音 | — | 否 | `bopomofo`、`bopomofo_tw` |
| 7 | `keytao.stroke` | 笔画 | — | 否 | `stroke`、`rime_frost_stroke_t9` |
| 8 | `keytao.handwriting` | 手写 | — | 否 | —（适配任意输入方案） |
| 9 | `keytao.japanese` | 日语 | `main`（12 键）、`romaji`（26 键） | 否 | 12 键：`kagiroi_flick`；26 键：`kagiroi`、`jaroomaji` |

辅助方案（如 `xmjd6.gbk`、`txjx.danzi`、`keytao-cx` 等）与方案包 key（如 `xmjd`、`xmjd-feiding`）不写入 `recommendedSchemas`。

- **T9 键盘**：在 Rime 模式下，从方案库添加并启用内置「九键拼音」，然后选用推荐的「T9 键盘」。每个拼音字母点一次所在的键，例如「你好」依次点 MNO、GHI、GHI、ABC、MNO（64426）。点「分词」可手动隔开两个音节，点「重输」清除正在输入的拼码。长按字母组可直接输入对应数字。
- **注音**：大千式 11 / 10 / 10 / 10+⌫ + 功能行布局，键码对应 `rime-bopomofo` 的 `zhuyin.yaml`（`1qaz2wsxedcrfv5tgbyhnujm8ik,9ol.0p;/-` 及声调 `6347`），四个声调键使用 `tone` 语义分组（默认采用当前主题的功能键配色，用户自定义 `keyGroups.tone` 时以用户配色为准），首行长按直接输入数字。
- **笔画**：五笔画九宫格布局，`一 h`、`丨 s`、`丿 p`、`丶 n`、`乛 z`、`分词 '` 并在键底标注「横、竖、撇、点捺、折」。
- **手写**：手写区跨前三行（`action: { type: handwriting }`），右侧排列回删、问号、感叹号，底行为 `123`、`，`、空格、`。`、`↵`；支持单字与连写，适配任意输入方案，隐藏常驻数字行（`numberRow: hidden`），切至英文时使用标准 26 键。
- **日语**：12 键主变体支持点击与左/上/右/下四向滑行（点击 `あ`，左 `い`、上 `う`、右 `え`、下 `お`），发送 `kagiroi_flick` 单字母编码，`゛゜小` 发送 `X`；`romaji` 变体提供 26 键罗马字布局并在底行提供直达的 `ー`（`-`）键。

「标准 26 键」和「键道6」的 26 键布局把常用符号印在键上，长按或轻滑输入。`a @`、`s #`、`d %`、`f /`、`g :`、`h ~`、`z -` 中英文状态都直接打出键上的符号（`directInput`，打字途中也不会翻页）；`j (`、`k )`、`l _`、`b "`、`n '` 在中文状态下由方案转成中文标点；`m =` 交给方案，因为键道等方案用 `=` 开头输入指令。长按 `a` 的弹出框里第二项是全选，英文状态后面还有带音符的字母。`$`、`&`、`*` 在 `r`、`u`、`i` 的长按菜单里。

`x / c / v` 长按执行剪切（`✂`）、复制（`❐`）、粘贴（`▣`），上滑输入 `/`、`:`、`;`。键道6「分号键盘」的中文层保留长按 `a` 全选，它的英文层与 26 键布局相同。其余内置键盘与用户自定义键盘不受影响。

要更换 Shift 或回删的外形，在键盘编辑器里点选对应按键，调整「功能键图标」。

Android、iOS 与 Flutter 预览根据解析 JSON 中的 `adaptiveHeight` 决定是否按屏幕高度调整默认总高（窄屏目标总高 240–280，宽度至少 600 点的平板为 280–324，含候选栏，Android 以 dp 计）。数字行共用高度预算，键位空间不足时先缩小行间距。修改尺寸后的自定义布局（`adaptiveHeight: false`）与不同于内置默认值的手动高度会保留。

---

## 4. 方案推荐与移动端切换询问

1. **推荐匹配**：只按键盘或变体显式声明的 `recommendedSchemas` 做**精确匹配（忽略大小写）**，不再使用按方案名关键词（如 `pinyin` / `shuangpin` / `wanxiang`）的启发式猜测。
   - **匹配顺序**：当前已启用键盘（优先其当前变体，其次同键盘其他变体）→ 用户自定义键盘 → 内置键盘。
   - **返回形式**：命中多变体键盘时，返回的推荐 `id` 使用 `<keyboard id>#<variant id>` 形式（如 `keytao.japanese#romaji`），无变体键盘返回纯 ID；无任何匹配时返回空，不弹出询问。
2. **列表展示（`KeyboardSummary`）**：包含 `variants: [{ id, name, current, hasMnemonics, recommendedSchemas, previewLayoutJson }]`（主变体排首位且 `id` 采用 `#` 形式，无变体键盘为空数组）。键盘自身的 `recommendedSchemas` 为全部变体的并集，`current` 在任意变体启用时为 `true`，预览图对应当前启用变体或上次使用的变体。
3. **切换方案后弹窗询问（移动端）**：
   - 在 Android / iOS 端切换输入方案成功后，若有推荐键盘且当前变体不在推荐匹配中，弹出确认弹窗；无匹配时不询问。
4. 切至英文时，字母布局自动切换为标准 QWERTY 26 键，使用英文标点。切回中文时恢复所选布局及中文标点，包括李氏三拼、注音、笔画与日语布局。

---

## 5. 导入、导出与分享

复用 `crates/keytao-theme/src/share.rs` 的规范化与压缩协议：

- **分享串**：`keytao-keyboard:2:<base64url_nopad(zlib(canonical_json(source)))>`
- **导出文件**：`<id>.keytao-keyboard.json`（RFC 8785 canonical JSON）
- **文本清洗**：导入前剥离所有空白与零宽字符（保留纯 JSON 字符串内空格），支持粘贴分享串或以 `{` 开头的 JSON，以及从文件导入。
- **体积上限**：
  - 分享串超过 `4000` 字符时提示改用文件分享。
  - 解压后源 JSON 上限 `256 KiB`（支持重度全层自定义）；清洗后输入文本上限 `384 KiB`。
- **冲突处理**：导入前调用 `preview_keyboard_import`，若 ID 与内置或已有自定义键盘冲突，提供「覆盖（非内置）」或「另存为副本（自动分配 `my.<slug>-N`）」选项。
