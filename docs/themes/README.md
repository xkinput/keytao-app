# KeyTao 主题图鉴

[内置主题](#内置主题) · [平台默认主题](#平台默认主题) · [在键盘里切换主题](#在键盘里切换主题) · [编辑主题](#编辑主题) · [主题文件规范](../theme-spec.md)

「皮肤与键盘」的主题库内置 **13 款主题**，按 **纯色** 和 **定制** 两组展示；用户自己复制、编辑或导入的主题排在「定制」分组的内置主题之后。「外观」设为「自动」时，内置主题随系统切换日间与夜间配色。

## 内置主题

### 纯色

| 名称 | ID | 说明 |
| --- | --- | --- |
| **留白** | `keytao.blank` | 纸感浅灰与深炭底色，磨砂面板、无边框键帽与点阵纹理 |
| **蜜桃** | `keytao.peach` | 柔和暖粉渐变、大圆角胶囊键帽、颗粒纹理与果冻按压反馈 |
| **荧屏** | `keytao.phosphor` | 等宽字体、硬朗直角边线，日间复古液晶、夜间荧光绿终端 |

### 定制

| 名称 | ID | 说明 |
| --- | --- | --- |
| **流光** | `keytao.flow` | 蓝紫粉斜向渐变、半透明键帽与光晕、火花按压特效（Android 无系统调色板时的默认主题） |
| **键帽** | `keytao.keycap` | 复古机械键帽分色、硬阴影下沉按压反馈 |
| **远山** | `keytao.ridge` | 水墨远山背景图（4 张内置日夜配图），竖排候选框，墨迹按压特效 |
| **晴空** | `keytao.sky` | 晴空云海与夜空星河背景图（4 张内置日夜配图），上浮与气泡按压反馈 |
| **叶影** | `keytao.leaves` | 日间叶影阳光与夜间萤火幽林背景图（4 张内置日夜配图），涟漪按压反馈 |
| **Material You** | `keytao.material-you` | 仅在 Android 12+ 系统调色板可用时提供，随壁纸更新配色 |
| **液态玻璃** | `keytao.liquid-glass` | 半透明液态玻璃候选框与键帽（iOS 默认主题） |
| **macOS** | `keytao.macos` | 贴合 macOS 原生外观（仅在 macOS 列表提供，其他平台仅在当前选中时显示） |
| **Windows 11** | `keytao.windows` | 贴合 Windows 11 原生外观（仅在 Windows 列表提供，其他平台仅在当前选中时显示） |
| **GNOME** | `keytao.gnome` | 贴合 GNOME 原生外观（仅在 Linux 列表提供，其他平台仅在当前选中时显示） |

## 平台默认主题

未手动选过主题时，各平台自动使用对应的默认主题，并在「定制」分组排在首位；未选状态不随云同步覆盖其他设备：

| 平台 | 默认主题 | 名称 |
| --- | --- | --- |
| macOS | `keytao.macos` | macOS |
| Windows | `keytao.windows` | Windows 11 |
| Linux（所有桌面，含 KDE） | `keytao.gnome` | GNOME |
| iOS | `keytao.liquid-glass` | 液态玻璃 |
| Android（有有效系统调色板） | `keytao.material-you` | Material You |
| Android（无有效系统调色板） | `keytao.flow` | 流光 |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="../images/showcase/candidate-dark.webp">
    <img src="../images/showcase/candidate-light.webp" alt="桌面默认候选框预览">
  </picture>
</p>

未选过主题或使用已退役默认主题的旧安装，会按规则自动切换到当前平台默认主题或保留同名用户副本。[迁移与默认规则](../theme-spec.md#默认主题)

## 在键盘里切换主题

点手机键盘工具栏的功能面板键（默认在左上角），打开功能面板。在「键盘切换」下方的「主题 · 纯色」「主题 · 定制」中点选即可换肤。iOS 需要开启「允许完全访问」，未开启时会显示提示行。

列表与 App 主题库一致，已移出的内置预设仅在当前选中时保留。内置图片主题（远山、晴空、叶影）随 App 提供 12 张配图，可直接切换。

## 编辑主题

在「皮肤与键盘」选择主题，点「编辑主题」。若只想改夜间效果，在「编辑目标」选「深色」。「外观」决定实际使用哪一版，「编辑目标」决定改动写到哪一版。

**桌面候选框。** 进入「PC → 候选」。相邻词之间的细线由「显示候选分隔线」控制，「分隔线颜色」调色器可调不透明度；使用照片时可先关闭线条。横排时分隔线纵向显示，竖排时横向显示。Linux 的系统托管候选窗由桌面环境控制外观。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="../images/showcase/editor-candidate-dark.webp">
    <img src="../images/showcase/editor-candidate-light.webp" alt="主题编辑器的 PC 候选设置与预览">
  </picture>
</p>

**手机键盘。** 在「移动端」设置键盘、键帽和候选栏。「背景整体不透明度」缩放各背景层；想让图片透过候选词，单独降低候选栏和候选项的底色不透明度，保留文字和高亮的对比。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="../images/showcase/editor-phone-dark.webp">
    <img src="../images/showcase/editor-phone-light.webp" alt="主题编辑器的移动键盘设置与预览">
  </picture>
</p>

**用自己的照片。** 选择「PC」或「移动端」，点「背景图 → 导入图片」。支持 PNG、JPEG、WebP，单张上限 24 MiB。两个位置和两种外观可选不同图片。内置背景随 App 提供；自选图保存在本机，通过市场分享或账号同步会自动带上配图，用分享串或单独导出的 JSON 换设备时需附带图片或重新选图。[图片格式、明暗覆盖与市场配图规则](../theme-spec.md#b8-颜色尺寸字体)
