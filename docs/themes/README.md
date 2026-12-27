# KeyTao 主题图鉴

[内置主题](#内置主题) · [内置背景主题](#内置背景主题) · [DIY 设计主题](#diy-设计主题) · [在键盘里切换主题](#在键盘里切换主题) · [编辑主题](#编辑主题) · [主题文件规范](../theme-spec.md)

每张对照图的左侧为日间、右侧为夜间。桌面候选框和手机键盘均由 App 的预览组件渲染，使用相同的词和键位，方便比较高亮、注释和键帽的可读性。点击图片可查看原尺寸。

## 内置主题

「皮肤与键盘」的主题库提供 42 款固定内置主题，分为 21 款纯色、7 款图片和 14 款 DIY 设计主题。「外观」设为「自动」时，主题随系统切换日间和夜间配色。下表展示纯色类的 11 款，纯色类还包括系统主题、静简主题、磨砂玻璃和系统液态玻璃。

**KeyTao 默认** · 没有选过主题时使用。旧的默认主题保留为「默认（旧版）」，选过它或在它上面改过外观的用户不受影响。[判断规则](../theme-spec.md#默认主题)

**系统主题** · iOS、macOS、Android、Windows 11、GNOME 和 KDE Plasma 各一款，配色和形状取自该系统自带的键盘与候选框。选「系统默认」会自动使用当前系统的那一款。[使用说明](../theme-spec.md#系统默认)

**Material You** · Android 12+ 在系统调色板可用时额外提供的纯色主题，随壁纸更新配色。[使用说明](../theme-spec.md#material-you)

![10 款内置主题的夜间候选框，图中标有各自的主题名称](../images/themes/presets/night-overview.webp)

| 日夜对照 | 日夜对照 |
| --- | --- |
| **KeyTao 默认** · 玻璃键帽，蓝紫渐变<br>[![KeyTao 默认日夜候选框与键盘](../images/themes/presets/keytao.standard.webp)](../images/themes/presets/keytao.standard.webp) | **默认（旧版）** · 蓝色高亮<br>[![默认（旧版）日夜候选框与键盘](../images/themes/presets/keytao.default.webp)](../images/themes/presets/keytao.default.webp) |
| **Windows11（旧版）** · 紧凑横排<br>[![Windows11（旧版）主题日夜候选框与键盘](../images/themes/presets/keytao.windows11.webp)](../images/themes/presets/keytao.windows11.webp) | **素简** · 青灰底色<br>[![素简日夜候选框与键盘](../images/themes/presets/keytao.minimal.webp)](../images/themes/presets/keytao.minimal.webp) |
| **青瓷** · 玉绿高亮<br>[![青瓷日夜候选框与键盘](../images/themes/presets/keytao.celadon.webp)](../images/themes/presets/keytao.celadon.webp) | **铅字** · 蓝灰竖排<br>[![铅字日夜候选框与键盘](../images/themes/presets/keytao.letterpress.webp)](../images/themes/presets/keytao.letterpress.webp) |
| **极光** · 紫色高亮<br>[![极光日夜候选框与键盘](../images/themes/presets/keytao.aurora.webp)](../images/themes/presets/keytao.aurora.webp) | **纸墨** · 暖褐竖排<br>[![纸墨日夜候选框与键盘](../images/themes/presets/keytao.paper-ink.webp)](../images/themes/presets/keytao.paper-ink.webp) |
| **夜航** · 海军蓝与琥珀色<br>[![夜航日夜候选框与键盘](../images/themes/presets/keytao.night-watch.webp)](../images/themes/presets/keytao.night-watch.webp) | **海盐** · 海蓝圆角<br>[![海盐日夜候选框与键盘](../images/themes/presets/keytao.sea-salt.webp)](../images/themes/presets/keytao.sea-salt.webp) |
| **朱砂** · 绛红高亮<br>[![朱砂日夜候选框与键盘](../images/themes/presets/keytao.cinnabar.webp)](../images/themes/presets/keytao.cinnabar.webp) | |

## 内置背景主题

在主题库中点选下列任一款即可应用。每款都有日间和夜间的前景、键帽和高亮配色，默认关闭候选分隔线。表中的 PNG 就是 App 随附的背景原图。[配方导入说明](recipes/)

![七款背景主题的夜间候选框对照](../images/themes/art/night-overview.webp)

| 背景 | 日间与夜间效果 |
| --- | --- |
| **雾竹青瓷**<br>[下载配方](recipes/ink.json) · [下载雾山 PNG](recipes/theme-backgrounds/ink-mist.png?raw=true) | [![雾竹青瓷的浅色和深色候选与键盘](../images/themes/art/ink.webp)](../images/themes/art/ink.webp) |
| **深海潮汐**<br>[下载配方](recipes/tide.json) · [下载潮汐 PNG](recipes/theme-backgrounds/tidal-blue.png?raw=true) | [![深海潮汐的浅色和深色候选与键盘](../images/themes/art/tide.webp)](../images/themes/art/tide.webp) |
| **落日朱砂**<br>[下载配方](recipes/dune.json) · [下载沙丘 PNG](recipes/theme-backgrounds/dune-light.png?raw=true) | [![落日朱砂的浅色和深色候选与键盘](../images/themes/art/dune.webp)](../images/themes/art/dune.webp) |
| **苔庭**<br>[下载配方](recipes/moss.json) · [下载苔石 PNG](recipes/theme-backgrounds/custom-f80ae9090305f6bd85369eb7bc27d3043777686b797c73c12c6bc2bad96c913d.png?raw=true) | [![苔庭的浅色和深色候选与键盘](../images/themes/art/moss.webp)](../images/themes/art/moss.webp) |
| **贝母微光**<br>[下载配方](recipes/pearl.json) · [下载贝母 PNG](recipes/theme-backgrounds/custom-61a9f343dfbf3ec5b7497b2852f82aaffc86e4572105f0f95c03deec0e6b756c.png?raw=true) | [![贝母微光的浅色和深色候选与键盘](../images/themes/art/pearl.webp)](../images/themes/art/pearl.webp) |
| **紫晶夜幕**<br>[下载配方](recipes/amethyst.json) · [下载紫晶星云 PNG](recipes/theme-backgrounds/custom-8f75a438425e92b4c4ab56b7e1de1e8bf09664f4360ecdd7670dae871809d665.png?raw=true) | [![紫晶夜幕的浅色和深色候选与键盘](../images/themes/art/amethyst.webp)](../images/themes/art/amethyst.webp) |
| **蓝晒花笺**<br>[下载配方](recipes/cyanotype.json) · [下载蓝晒植物 PNG](recipes/theme-backgrounds/custom-8c35907987edab6f94e4a850c1a860af159914ef5e3f7cc242f7ce0511bc6f65.png?raw=true) | [![蓝晒花笺的浅色和深色候选与键盘](../images/themes/art/cyanotype.webp)](../images/themes/art/cyanotype.webp) |

## DIY 设计主题

这 14 款主题位于「DIY」分类。可复制一份再编辑，也可用「移出主题库」隐藏预设，之后用「恢复内置主题」找回。下表为手机键盘的日夜预览。

| 日夜对照 | 日夜对照 |
| --- | --- |
| **青花瓷** · 细蓝描边搭配功能键与回车键分色<br>[![青花瓷日夜键盘](../images/themes/designer/keytao.qinghua.webp)](../images/themes/designer/keytao.qinghua.webp) | **墨金** · 墨色键帽配金色候选高亮<br>[![墨金日夜键盘](../images/themes/designer/keytao.mojin.webp)](../images/themes/designer/keytao.mojin.webp) |
| **樱梅** · 圆角键帽从日间樱粉换到夜间梅紫<br>[![樱梅日夜键盘](../images/themes/designer/keytao.sakura-plum.webp)](../images/themes/designer/keytao.sakura-plum.webp) | **掌机怀旧** · 复古绿阶搭配 Shift 选中反色<br>[![掌机怀旧日夜键盘](../images/themes/designer/keytao.handheld.webp)](../images/themes/designer/keytao.handheld.webp) |
| **赛博终端** · 等宽字体回退链与近直角键帽<br>[![赛博终端日夜键盘](../images/themes/designer/keytao.terminal.webp)](../images/themes/designer/keytao.terminal.webp) | **高对比** · 黑白大字、粗边框与黄色强调<br>[![高对比日夜键盘](../images/themes/designer/keytao.high-contrast.webp)](../images/themes/designer/keytao.high-contrast.webp) |
| **霓虹** · 零偏移发光，夜间按下换成洋红光晕<br>[![霓虹日夜键盘](../images/themes/designer/keytao.neon.webp)](../images/themes/designer/keytao.neon.webp) | **日落** · 三色斜向渐变透过半透明键帽<br>[![日落日夜键盘](../images/themes/designer/keytao.sunset.webp)](../images/themes/designer/keytao.sunset.webp) |
| **敦煌** · 砂岩渐变衬出青绿功能键与石青回车键<br>[![敦煌日夜键盘](../images/themes/designer/keytao.dunhuang.webp)](../images/themes/designer/keytao.dunhuang.webp) | **星云** · 三色渐变、半透明键帽与光晕（夜间按下变紫）<br>[![星云日夜键盘](../images/themes/designer/keytao.nebula.webp)](../images/themes/designer/keytao.nebula.webp) |
| **奶咖键帽** · 键型与键类分色，实心偏移阴影增加键帽层次<br>[![奶咖键帽日夜键盘](../images/themes/designer/keytao.keycap-latte.webp)](../images/themes/designer/keytao.keycap-latte.webp) | **糖果胶囊** · 大圆角键帽配彩色柔影与横向渐变<br>[![糖果胶囊日夜键盘](../images/themes/designer/keytao.candy-pill.webp)](../images/themes/designer/keytao.candy-pill.webp) |
| **墨水屏** · 衬线字体回退链、细描边与透明键帽<br>[![墨水屏日夜键盘](../images/themes/designer/keytao.eink.webp)](../images/themes/designer/keytao.eink.webp) | **新拟态** · 键帽与键盘同色，右下阴影配左上高光<br>[![新拟态日夜键盘](../images/themes/designer/keytao.softui.webp)](../images/themes/designer/keytao.softui.webp) |

## 在键盘里切换主题

点手机键盘工具栏的功能面板键（默认在左上角），打开功能面板。在「键盘切换」下方的「主题 · 纯色」「主题 · 图片」「主题 · DIY」中点选，当前键盘立即换肤。iOS 需要开启「允许完全访问」，未开启时会显示提示行。

列表与 App 的主题库一致，已移出的预设仅在它是当前主题时保留。内置图片主题使用 App 安装的配图，可直接切换。

## 编辑主题

在「皮肤」选择主题，点「编辑主题」。若只想改夜间效果，在「编辑目标」选「深色」。「外观」决定实际使用哪一版，「编辑目标」决定改动写到哪一版。

**桌面候选框。** 进入「PC → 候选」。相邻词之间的细线由「显示候选分隔线」控制，「分隔线颜色」的调色器可以调不透明度。使用照片时可先关掉线条。如果只想让首选更突出，调「高亮底色」即可。横排时分隔线纵向显示，竖排时横向显示。Linux 的系统托管候选窗由桌面环境控制外观。

这两个控件在 `v1.2.25-alpha.9` 之后加入。使用 `alpha.9` 时，导入配方中的 `separatorVisible` 和 `separatorColor` 同样能生效。

![主题编辑器的 PC 候选设置与预览](../images/themes/editor/desktop.webp)

**手机键盘。** 在「移动端」设置键盘、键帽和候选栏。「背景整体不透明度」控制各背景层；想让图片透过候选词，单独降低候选栏和候选项的底色不透明度，保留候选文字和高亮的对比。

![主题编辑器的移动键盘设置与预览](../images/themes/editor/mobile.webp)

**用自己的照片。** 选择「PC」或「移动端」，点「背景图 → 导入图片」。支持 PNG、JPEG、WebP，单张上限 24 MiB。两个位置和两种外观可选不同图片。自选图保存在本机，换设备时可带上配图，也可在新设备上重新选图。内置背景随 App 提供。[图片格式、明暗覆盖与透明度规则](../theme-spec.md#b8-颜色尺寸字体)
