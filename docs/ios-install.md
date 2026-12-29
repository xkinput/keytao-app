# iOS / iPadOS IPA 签名与安装

KeyTao 的 GitHub Release 会提供名称类似下面的 iOS 构建：

```text
keytao-app-<version>-ios-arm64-unsigned.ipa
```

该文件包含供侧载工具读取的 ad-hoc App Group 签名元数据。安装到 iPhone 或 iPad 前，需要用 Apple 开发者证书和描述文件重签。

KeyTao 当前要求 iOS / iPadOS 15.0 或更高版本。

## 先了解 KeyTao IPA 的结构

KeyTao 不是只有一个普通 App。IPA 内同时包含：

```text
Payload/KeyTao.app
Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex
```

签名时需要满足以下条件：

1. 主 App 和键盘扩展分别使用匹配各自 Bundle ID 的 provisioning profile。
2. 先签名内嵌 framework / dylib，再签名 `KeyTaoKeyboard.appex`，最后签名外层 `KeyTao.app`。
3. 两个 profile 必须包含相同的 App Group，完整功能默认使用 `group.ink.rea.keytao-app`。
4. 不要使用 `codesign --deep` 代替逐层签名；`--deep` 只用于最后验证。

当前官方构建使用以下标识：

| 项目 | 标识 |
| --- | --- |
| 主 App Bundle ID | `ink.rea.keytao-app` |
| 键盘扩展 Bundle ID | `ink.rea.keytao-app.keyboard` |
| App Group | `group.ink.rea.keytao-app` |

其他团队可以重签支持 App Group 自动识别的 Release IPA。签名工具需要保留键盘扩展，为主 App 和扩展分配各自的 Bundle ID，并为两者授权同一个新 App Group。

## 选择安装方式

| 目标 | 推荐方式 | Apple Developer Program |
| --- | --- | --- |
| 用自己的账号安装 Release IPA | 用 AltStore Classic 或 SideStore 导入 IPA，保留键盘扩展 | 取决于签名工具能否为两个目标生成含 App Groups 的描述文件 |
| 在自己的设备上开发测试 | 从源码构建，使用 Xcode 自动签名 | 可使用免费 Apple ID，但 Personal Team 描述文件通常只有 7 天有效期 |
| 在已登记的少量设备上测试 | Development 或 Ad Hoc 签名 IPA | 需要付费会员 |
| 提供公开测试 | TestFlight | 需要付费会员 |
| 面向普通用户长期分发 | App Store | 需要付费会员和审核 |

Apple 的免费 Personal Team 只适合在自己的设备上测试，不是公开分发方式。它有设备、App 数量和 7 天描述文件有效期等限制，可使用的 capability 也少于付费会员。免费 Personal Team 支持 App Groups。签名 KeyTao 时，主 App 和键盘扩展必须保留并使用同一个 App Group。开源或免费软件不会免除 Apple 的代码签名要求。

符合资格的非营利组织、教育机构和政府实体可以申请 [Apple Developer Program 会费减免](https://developer.apple.com/support/membership-fee-waiver/)，但项目开源或不盈利本身不等于自动符合减免条件。

## 使用 AltStore Classic 或 SideStore 自签

导入 Release IPA，保留 `KeyTaoKeyboard.appex`，使用签名工具默认的 Bundle ID 改写方式（SideStore 保留附加 Team ID 的设置）。这两种工具会为两个目标注册带 Team ID 的 App Group。KeyTao 会在运行时识别它，并继续使用该组下的 `keytao` 目录。安装后按[启用 KeyTao 键盘](#启用-keytao-键盘)完成设置。

## 方式一：从源码使用 Xcode 自动签名

Xcode 的 Signing & Capabilities 会显示主 App 和键盘扩展各自的签名错误。

### 1. 准备环境

需要 macOS、Xcode、Flutter SDK 和 Rust。先连接 iPhone 或 iPad，并在 Xcode 中登录 Apple ID。

```bash
git clone https://github.com/xkinput/keytao-app.git
cd keytao-app
(cd flutter_app && flutter pub get)
rustup target add aarch64-apple-ios
```

### 2. 使用自己的标识

如果不属于 KeyTao 官方开发者团队，请先为自己的团队准备三个唯一标识，例如：

```text
com.example.keytao
com.example.keytao.keyboard
group.com.example.keytao
```

需要一致修改以下位置：

- `flutter_app/ios/Flutter/KeyTao.xcconfig` 中的主 App Bundle ID 和 Team。
- `flutter_app/ios/KeyTaoKeyboard/KeyTaoKeyboard.xcconfig` 中的键盘 Bundle ID 和 Team。
- `flutter_app/ios/Runner/Runner.entitlements` 中的 App Group。
- `flutter_app/ios/KeyTaoKeyboard/KeyTaoKeyboard.entitlements` 中的 App Group。

KeyTao 会尝试使用 `group.<主 App Bundle ID>`。使用其他组名时，在两个目标的 `Info.plist` 中将 `KeyTaoAppGroupIdentifier` 设为同一个 App Group。

iOS 工程已保存在 `flutter_app/ios`。使用自定义 Bundle ID 时，还需同步 `scripts/build-flutter-ios.sh` 中的两个标识校验；构建脚本不会自动改写标识或 App Group。

### 3. 构建运行库并打开 Xcode

先构建带 Lua、Octagram 和水杉候选重排组件的 iOS librime，并导入到 `vendor/librime/ios/iphoneos-arm64`。`build-flutter-ios.sh` 会构建键盘 FFI、离线语音静态库 `libkeytao_speech.a`（若未预建）、Flutter App 和未签名 IPA。直接用 Xcode 构建真机或模拟器前，可先单独构建对应目标的 `libkeytao_speech.a`（仅主 App 链接，键盘扩展不链接）。用户可以在 App 中按需下载语法模型和离线语音模型。

```bash
scripts/build-ios-librime.sh --target aarch64-apple-ios
scripts/build-ios-speech.sh --target aarch64-apple-ios
scripts/build-flutter-ios.sh
open flutter_app/ios/Runner.xcworkspace
```

在 Xcode 中完成以下设置：

1. 选择 `Runner` target，在 **Signing & Capabilities** 中开启 **Automatically manage signing**，选择自己的 Team。
2. 选择 `KeyTaoKeyboard` target，使用同一个 Team，并开启自动签名。
3. 确认两个 target 都包含 **App Groups** capability，并勾选同一个 App Group。
4. 选择已连接的 iPhone 或 iPad，运行 `Runner` scheme。

使用免费 Personal Team 时也要保留两个 target 的 App Groups capability 和对应 entitlement。若描述文件未授权所选 App Group，请重新配置签名，让两个 target 的描述文件授权同一个 App Group。

## 方式二：手动重签 Release IPA

使用同一团队为主 App 和键盘扩展分别准备描述文件。其他团队可以使用自己的 Bundle ID 和 App Group，在签名前按下文写入 IPA。

### 1. 准备证书与描述文件

需要准备：

- 一个可用的 `Apple Development` 或 `Apple Distribution` 签名证书及其私钥。
- 主 App 的 `.mobileprovision` 文件。
- 键盘扩展的 `.mobileprovision` 文件。
- 使用 Development 或 Ad Hoc 安装时，目标设备 UDID 必须包含在描述文件中。
- 两个 App ID 都要启用 App Groups，并分配同一个 App Group。键盘扩展的 Bundle ID 为主 App Bundle ID 加 `.keyboard`。

可用下面的命令查看本机签名身份：

```bash
security find-identity -v -p codesigning
```

#### 官方团队获取 Development profile（2026-11-16 实测）

团队 `2G395DH7KX` 成员先在 **Xcode > Settings > Accounts** 登录团队 Apple ID。iPhone 在 **设置 > 隐私与安全性 > 开发者模式** 开启后重启并确认；连接、信任 Mac，并在申请 profile 时保持解锁。运行 `xcrun devicectl list devices`，状态应为 `available (paired)`；出现 `connected (no DDI)` 或 `needs to be unlocked` 时，先检查解锁状态和开发者模式。

这次 `xcodebuild -exportArchive` 自动签名因要求云端托管的 `DEVELOPMENT_MANAGED` 证书失败，构建 Flutter Runner workspace 又提前失败于 Flutter SDK 脚本。实际可行的方法是用已安装的 `xcodegen` 生成一个临时原生工程，只为两个官方 Bundle ID 申请 profile，无需构建 Flutter。在临时目录准备以下最小文件：

```bash
PROV_DIR="$(mktemp -d)"
cd "$PROV_DIR"
mkdir App Kb
cat > App/main.swift <<'SWIFT'
import UIKit
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, nil)
SWIFT
cat > Kb/KeyboardViewController.swift <<'SWIFT'
import UIKit
class KeyboardViewController: UIInputViewController {}
SWIFT
cat > ent.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>com.apple.security.application-groups</key>
<array><string>group.ink.rea.keytao-app</string></array>
</dict></plist>
PLIST
cat > Kb/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
<key>CFBundleName</key><string>KeyTaoKeyboard</string>
<key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
<key>CFBundlePackageType</key><string>XPC!</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>NSExtension</key><dict>
<key>NSExtensionPointIdentifier</key><string>com.apple.keyboard-service</string>
<key>NSExtensionPrincipalClass</key><string>$(PRODUCT_MODULE_NAME).KeyboardViewController</string>
<key>NSExtensionAttributes</key><dict>
<key>IsASCIICapable</key><false/>
<key>PrimaryLanguage</key><string>zh-Hans</string>
<key>RequestsOpenAccess</key><true/>
</dict></dict>
</dict></plist>
PLIST
```

`project.yml`：

```yaml
name: KeyTaoProv
options:
  deploymentTarget: { iOS: "15.0" }
settings:
  base:
    DEVELOPMENT_TEAM: 2G395DH7KX
    CODE_SIGN_STYLE: Automatic
    CODE_SIGN_ENTITLEMENTS: ent.plist
    GENERATE_INFOPLIST_FILE: YES
    SWIFT_VERSION: "5.0"
targets:
  KeyTao:
    type: application
    platform: iOS
    sources:
      - App
    settings:
      base: { PRODUCT_BUNDLE_IDENTIFIER: ink.rea.keytao-app }
    dependencies:
      - target: KeyTaoKeyboard
  KeyTaoKeyboard:
    type: app-extension
    platform: iOS
    sources:
      - Kb
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: ink.rea.keytao-app.keyboard
        INFOPLIST_FILE: Kb/Info.plist
        GENERATE_INFOPLIST_FILE: NO
```

将设备 UDID 填入后构建；两个 target 均使用上面的 App Group entitlement：

```bash
xcodegen generate
xcodebuild -project KeyTaoProv.xcodeproj -scheme KeyTao -configuration Debug \
  -destination 'id=<UDID>' -allowProvisioningUpdates \
  -allowProvisioningDeviceRegistration build
open "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
```

从该目录取出两个 profile，按下一步检查 Bundle ID、设备和 App Group，再分别作为 `APP_PROFILE`、`KEYBOARD_PROFILE` 重签 Release IPA。

### 2. 检查描述文件

```bash
security cms -D -i KeyTaoApp.mobileprovision > /tmp/keytao-app-profile.plist
security cms -D -i KeyTaoKeyboard.mobileprovision > /tmp/keytao-keyboard-profile.plist
plutil -extract Entitlements.application-identifier raw -o - /tmp/keytao-app-profile.plist
plutil -extract Entitlements.application-identifier raw -o - /tmp/keytao-keyboard-profile.plist
/usr/libexec/PlistBuddy \
  -c "Print :Entitlements:com.apple.security.application-groups" \
  /tmp/keytao-app-profile.plist
/usr/libexec/PlistBuddy \
  -c "Print :Entitlements:com.apple.security.application-groups" \
  /tmp/keytao-keyboard-profile.plist
```

两个 `application-identifier` 应分别以主 App 和键盘扩展 Bundle ID 结尾。选定的 `APP_GROUP_ID` 必须出现在两个描述文件的 App Group 列表中。

### 3. 解包并按顺序签名

下面的脚本适用于当前 KeyTao Release IPA 结构。修改开头的变量，使 Bundle ID 和 App Group 与上述两个描述文件一致。

```bash
#!/usr/bin/env bash
set -euo pipefail

IPA="keytao-app-<version>-ios-arm64-unsigned.ipa"
OUTPUT="KeyTao-signed.ipa"
APP_PROFILE="KeyTaoApp.mobileprovision"
KEYBOARD_PROFILE="KeyTaoKeyboard.mobileprovision"
IDENTITY="Apple Development: Your Name (TEAMID)"
APP_BUNDLE_ID="ink.rea.keytao-app"
APP_GROUP_ID="group.ink.rea.keytao-app"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

ditto -x -k "$IPA" "$WORK_DIR"

APP="$WORK_DIR/Payload/KeyTao.app"
KEYBOARD="$APP/PlugIns/KeyTaoKeyboard.appex"

test -x "$APP/KeyTao"
test -x "$KEYBOARD/KeyTaoKeyboard"

plutil -replace CFBundleIdentifier -string "$APP_BUNDLE_ID" "$APP/Info.plist"
plutil -replace CFBundleIdentifier -string "$APP_BUNDLE_ID.keyboard" "$KEYBOARD/Info.plist"
for bundle in "$APP" "$KEYBOARD"; do
  plutil -replace KeyTaoAppGroupIdentifier -string "$APP_GROUP_ID" "$bundle/Info.plist"
done

security cms -D -i "$APP_PROFILE" > "$WORK_DIR/app-profile.plist"
security cms -D -i "$KEYBOARD_PROFILE" > "$WORK_DIR/keyboard-profile.plist"

plutil -extract Entitlements xml1 \
  -o "$WORK_DIR/app-entitlements.plist" \
  "$WORK_DIR/app-profile.plist"
plutil -extract Entitlements xml1 \
  -o "$WORK_DIR/keyboard-entitlements.plist" \
  "$WORK_DIR/keyboard-profile.plist"

rm -rf "$APP/_CodeSignature" "$KEYBOARD/_CodeSignature"
cp "$APP_PROFILE" "$APP/embedded.mobileprovision"
cp "$KEYBOARD_PROFILE" "$KEYBOARD/embedded.mobileprovision"

while IFS= read -r -d '' nested; do
  codesign --force --sign "$IDENTITY" --timestamp=none "$nested"
done < <(find "$APP" -depth \( -name '*.framework' -o -name '*.dylib' \) -print0)

codesign --force \
  --sign "$IDENTITY" \
  --entitlements "$WORK_DIR/keyboard-entitlements.plist" \
  --timestamp=none \
  --generate-entitlement-der \
  "$KEYBOARD"

codesign --force \
  --sign "$IDENTITY" \
  --entitlements "$WORK_DIR/app-entitlements.plist" \
  --timestamp=none \
  --generate-entitlement-der \
  "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
ditto -c -k --sequesterRsrc --keepParent "$WORK_DIR/Payload" "$OUTPUT"

echo "Created $OUTPUT"
```

脚本会先签最深层 framework / dylib，包括 `Flutter.framework`、`App.framework` 和 `keytao_app_bridge.framework`，再签 `.appex` 和 `.app`。

### 4. 验证签名结果

```bash
VERIFY_DIR="$(mktemp -d)"
ditto -x -k KeyTao-signed.ipa "$VERIFY_DIR"

codesign --verify --deep --strict --verbose=2 "$VERIFY_DIR/Payload/KeyTao.app"
codesign -d --entitlements - --xml "$VERIFY_DIR/Payload/KeyTao.app"
codesign -d --entitlements - --xml "$VERIFY_DIR/Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex"
```

重点确认两层签名均有效、Bundle ID 正确，并且两个 entitlement 中的 App Group 完全一致。

### 5. 直接安装与取回崩溃报告

已解包、签名且通过验证的 `Payload/KeyTao.app` 可直接安装，无需重新压缩 IPA（若使用上面的脚本，需在退出并清理 `WORK_DIR` 前安装，路径为 `$APP`）：

```bash
xcrun devicectl device install app --device '<UDID>' Payload/KeyTao.app
xcrun devicectl device info files --device '<UDID>' --domain-type systemCrashLogs
xcrun devicectl device copy from --device '<UDID>' --domain-type systemCrashLogs \
  --source '<file>' --destination '<path>'
```

`<file>` 使用列表中的报告相对路径，`<path>` 为本机保存路径。

## 安装已签名 IPA

### 1. 打开 Developer Mode

真机安装开发签名或 Ad Hoc 签名构建前，在设备中进入：

```text
设置 > 隐私与安全性 > 开发者模式
```

开启后按系统提示重启设备并再次确认。

### 2. 使用 Xcode 安装

1. 使用数据线或已配对的无线连接接入设备。
2. 打开 Xcode 的 **Window > Devices and Simulators**。
3. 选择设备，将 `KeyTao-signed.ipa` 拖入 Installed Apps 区域。

如果当前 Xcode 版本不接受 IPA，可先解包，再安装 `.app`：

```bash
INSTALL_DIR="$(mktemp -d)"
ditto -x -k KeyTao-signed.ipa "$INSTALL_DIR"
xcrun devicectl list devices
xcrun devicectl device install app \
  --device "YOUR_DEVICE_ID" \
  "$INSTALL_DIR/Payload/KeyTao.app"
```

### 3. 使用 Apple Configurator 安装

1. 从 Mac App Store 安装 Apple Configurator。
2. 连接并信任 iPhone 或 iPad。
3. 在 Apple Configurator 中选择设备。
4. 选择 **Add > Apps > Choose from my Mac**，选择已签名 IPA。

Development 或 Ad Hoc 包只能安装到 provisioning profile 已登记的设备。描述文件过期、设备不在列表中或任一层签名不匹配，系统都会拒绝安装。

## 启用 KeyTao 键盘

安装完成后：

1. 先打开一次 KeyTao 主 App。
2. 进入 **设置 > 通用 > 键盘 > 键盘 > 添加新键盘**。
3. 在第三方键盘中选择 **KeyTao 输入法**。
4. 再次进入 KeyTao 输入法设置，按需开启 **允许完全访问**。
5. 回到 KeyTao 主 App，安装方案并执行部署。
6. 打开任意普通文本框，长按地球键并选择 KeyTao 输入法。

KeyTao 需要“允许完全访问”才能通过 App Group 与主 App 共享已安装方案、主题和部署状态。

iOS 在密码、安全输入框和部分特殊键盘类型中会强制切回系统键盘，这是系统限制，不代表 KeyTao 安装失败。

## 常见问题

### 提示“无法安装”或无法验证完整性

通常由以下原因导致：

- IPA 仍未签名。
- 主 App 或键盘扩展缺少签名。
- 描述文件已过期。
- 设备 UDID 不在 Development 或 Ad Hoc profile 中。
- profile 的 App ID 与包内 Bundle ID 不匹配。

### App 能打开，但系统设置中没有 KeyTao 输入法

检查 IPA 是否包含并正确签名：

```text
Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex
```

同时确认扩展使用对应其 Bundle ID 的描述文件。官方键盘的 Bundle ID 为 `ink.rea.keytao-app.keyboard`。

### 可以选择 KeyTao，但方案或主题没有同步

依次检查：

1. 主 App 和键盘扩展的 entitlement 是否包含同一个 App Group。
2. 两个 provisioning profile 是否都授权该 App Group。
3. 是否为 KeyTao 输入法开启了“允许完全访问”。
4. 是否在主 App 中完成了方案安装和部署。

### 免费签名几天后失效

这是 Personal Team 的正常限制。重新连接 Xcode 构建安装即可；若要通过 TestFlight、Ad Hoc 或 App Store 稳定分发，需要加入 Apple Developer Program。

### 第三方签名工具安装后键盘异常

某些工具会自动改写 Bundle ID、移除 entitlement，或只签外层 App。KeyTao 包含键盘扩展和 App Group，这类改写很容易导致扩展无法加载或无法共享方案。不要把 Apple ID 密码、证书私钥或未加密的 `.p12` 上传给不可信服务。

使用 `.p12` 和描述文件重签时，主 App 与键盘扩展须分别使用显式 App ID 的描述文件，并授权同一个 App Group。App Group 可以使用任意已获授权的标识符，通配描述文件无法用于此方式。

## Apple 官方资料

- [免费账户与 Apple Developer Program 对比](https://developer.apple.com/support/compare-memberships/)
- [在模拟器或真机上运行 App](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices)
- [在设备上开启 Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
- [向已登记设备分发 App](https://developer.apple.com/documentation/xcode/distributing-your-app-to-registered-devices)
- [创建 Development provisioning profile](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/)
- [创建 Ad Hoc provisioning profile](https://developer.apple.com/help/account/provisioning-profiles/create-an-ad-hoc-provisioning-profile/)
- [为 App ID 开启 App capabilities](https://developer.apple.com/help/account/identifiers/enable-app-capabilities/)
- [创建自定义键盘](https://developer.apple.com/documentation/uikit/creating-a-custom-keyboard)
- [配置自定义键盘的 Open Access](https://developer.apple.com/documentation/uikit/configuring-open-access-for-a-custom-keyboard)
- [TestFlight 概览](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/)
- [Apple Code Signing Guide](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html)
