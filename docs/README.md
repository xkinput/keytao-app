# 文档与规范

先看这一页：每份文档管什么，改代码前必须遵守哪几条。细节以各份规范为准，文档和代码不一致时以代码为准，并顺手改掉文档。

## 找文档

| 你要做的事 | 看哪份 |
| --- | --- |
| 安装、使用 | [使用说明](usage.md)、[Linux 安装](linux-install.md)、[iOS 签名与安装](ios-install.md) |
| 搭环境、测试、打包、发版 | [开发与构建](development.md)、[Linux 打包](../packaging/linux/README.md)、[Windows 打包](../packaging/windows/README.md)、[应用商店付费版本](../flutter_app/BILLING.md) |
| 改输入、候选、部署、数据目录 | [输入法通用层规范](ime-common-layer.md) |
| 改主题或主题编辑器 | [主题文件规范](theme-spec.md)、[主题图鉴](themes/README.md)、[keytao-theme](../crates/keytao-theme/README.md) |
| 改手机键盘或键盘编辑器 | [移动端键盘规范](mobile-keyboard-spec.md) |
| 改某个平台的输入法 | Windows：[概览](../crates/keytao-windows-ime/README.md)、[实现](../crates/keytao-windows-ime/IMPL.md)、[引擎服务](windows-ime-server.md)<br>macOS：[概览](../crates/keytao-macos-ime/README.md)、[实现](../crates/keytao-macos-ime/IMPL.md)<br>Linux：[概览](../crates/keytao-linux-ime/README.md)、[实现](../crates/keytao-linux-ime/IMPL.md)<br>Android：[实现](../flutter_app/android/app/IMPL.md)<br>iOS：[实现](../crates/keytao-ios-ime/IMPL.md) |
| 改语音输入 | [keytao-speech](../crates/keytao-speech/README.md) |
| 加第三方代码、模型、字体 | [第三方声明](../THIRD_PARTY_NOTICES.md) |

## 必须遵守的规则

### 分层

- 系统输入法用各平台的原生接口写，Flutter 只做 App 界面。
- 只有 `keytao-core` 可以调用 librime。平台代码拿到 `ImeState` 后负责上屏和画界面，不自己判断候选、翻页、中英状态。
- 五个平台都一样的规则只写一份，放在 `keytao-core` 或 `keytao-theme`。平台代码调用它，不复制。
- 不给 librime 加自己的行为。Android 构建沿用 fcitx5-android 的补丁（`scripts/patches/librime-android.patch`），用来保存方案开关和兼容旧配置。

详见[输入法通用层规范](ime-common-layer.md)。

### 用户数据

- 升级不改变用户改过的主题、键盘、设置和词库，只补上缺少的默认内容。改动配置格式时，`crates/keytao-theme/tests/upgrade_matrix.rs` 必须通过。
- 每个方案包有自己的目录和用户词库。部署失败时继续用上一次成功的结果。
- 搬动旧数据先备份，不直接删除。
- App 里显示的当前主题和键盘，就是输入法正在用的那份，两边读同一个文件。

### 隐私

- 日志在任何级别都不记录输入的文字、候选、剪贴板和按键值，只记长度、数量、布尔值和耗时。
- 密码框和标明隐私的输入框：不学习，不记忆，不发给 AI。
- AI 默认关闭，用户打开后才发送输入的文字。

### 键盘

- `theme.yaml` 管外观，`keyboard.yaml` 管键位，互不包含。
- 按键做什么，只由编辑器里看得到的字段决定，内置按键也没有隐藏的固定行为。
- 键上印的符号要和打出来的一致。`directInput` 直接打出字符，`input` 交给方案，方案可能把它转成中文标点、当成翻页键，或当成指令的开头（键道的 `=`）。
- 默认 26 键在几个地方各有一份，改键位要一起改：
  - `crates/keytao-theme/keyboards/qwerty26.yaml` 和 `keytao26.yaml`（中文行与英文行）
  - `crates/keytao-ios-ime/Sources/KeyTaoIOSIME/Resources/keytao_ios_ime.json`
  - `flutter_app/android/app/src/main/res/raw/keytao_android_ime.json`
  - `KeytaoAndroidImeConfig.kt` 的 `defaultRows`
  - `mobile_keyboard_preview.dart` 的 `_letterRows`
- 改完后更新由它们生成的对照数据：`UPDATE_KEYBOARD_GOLDEN=1 cargo test -p keytao-theme --lib built_in_layout_json`，再在 `flutter_app` 里运行 `UPDATE_EDITED_SHAPES=1 flutter test test/keyboard_edited_keys_test.dart`。截图用的 `flutter_app/test/fixtures/input_library.json` 也要换成新键位。

详见[移动端键盘规范](mobile-keyboard-spec.md)。

### 主题

- 颜色、字体和尺寸的默认值只在 `keytao-theme` 里定义，各平台读取解析后的结果。
- 内置主题分纯色和定制两类，新主题要有自己的样式，不做只换颜色的版本。内置纹理保持简单、可平铺；带图片的主题放在线市场。
- 键盘纹理按[主题文件规范](theme-spec.md)的整数算法绘制，Flutter、Kotlin 和 Swift 三份实现的结果必须相同。
- 改动 `default-theme.yaml`、默认内置预设或 `ResolvedImeTheme` 字段后，同步更新 Android/iOS 回退主题（`KEYTAO_UPDATE_PHONE_FALLBACKS=1 cargo test -p keytao-theme --test resolved_theme_golden`）以及 macOS `ImeTheme.swift` 的 `fallbackLightJSON`/`fallbackDarkJSON` 和 `Codable` 字段，确保 `resolved_theme_golden` 与 `native_json_contract` 通过。

### App 界面

- App 有固定的浅色和深色两套外观，不跟随输入法主题。主题和键盘的预览放在尺寸固定的区域里，内容变化不推动页面。
- 颜色取自 `flutter_app/lib/src/ui/theme/palette.dart`，间距、圆角和字号取自 `tokens.dart`，断点取自 `breakpoints.dart`，不在页面里写数值。触屏控件高度不小于 44。
- 图标用 Tabler。新图标加进 `scripts/icon-glyphs.txt`，再用 `scripts/build-icon-font.py` 生成字体。
- 界面文字用简短的中文，按钮写动作。能从界面看出来的事不再加说明。

### 下载与第三方内容

- 内置方案、附加方案、模型和 App 安装包只从 `https://dl.keytao.rea.ink` 下载，并校验 SHA-256。上游更新由 `.github/workflows/sync-cdn.yml` 同步到 CDN。用户自己填的仓库直接访问原地址。
- 加入第三方代码、模型、字体或词库前先确认许可证允许再分发，许可证全文放进 `flutter_app/assets/licenses/`，并写入[第三方声明](../THIRD_PARTY_NOTICES.md)。

### 代码与提交

- 标识符、注释和提交说明用英文，提交说明按 Conventional Commits。一个完整功能一个提交。
- 判断规则、数据完整性、并发、安全和对外格式要有测试。修错误时先让测试失败，再修好。
- 所有 C FFI 和 Android JNI 导出必须包在 `catch_unwind` 内，禁止 panic 跨越 FFI 边界。
- 修改 `crates/keytao-app-bridge/src/api/` 后重新生成 `flutter_rust_bridge` 绑定；增删 `default-keyboard.yaml` 的 emoji 后运行 `python3 scripts/generate-emoji-keywords.py`（`--check` 校验）。
- 运行依赖进程级 librime 的 Rust 测试（`keytao-core`、`keytao-app-core`、`keytao-windows-ime`）时加 `-- --test-threads=1`。
- 发版前核对[开发与构建](development.md#发版流程)里的步骤，版本号只在根目录 `Cargo.toml` 里定义。
