# 开发与构建

## 架构与目录

系统输入法由操作系统加载并运行在独立进程中，必须用各平台原生接口实现；Flutter 只承担 App 界面。两者共用 `keytao-core` 和同一用户目录，部署后通过用户目录下的 reload stamp 刷新输入法 session。通用契约见 [ime-common-layer.md](ime-common-layer.md)。

```text
flutter_app/                     Flutter App（flutter_rust_bridge 配置：flutter_rust_bridge.yaml）
flutter_app/android/app/         Android InputMethodService
crates/keytao-app-core/          App 业务逻辑：方案下载、安装合并、部署、输入法状态
crates/keytao-app-bridge/        flutter_rust_bridge 桥接层
crates/keytao-core/              librime setup、deploy、session、ImeState
crates/keytao-core-ffi/          给 Swift 前端的 per-session C ABI
crates/keytao-handwriting/       离线手写识别引擎（PP-OCRv6 + RTen）与会话状态机
crates/keytao-speech/            离线语音识别引擎（SenseVoice / ggml 与 TinyASR）
crates/keytao-voice/             桌面端语音听写协议与非阻塞 helper 客户端
crates/keytao-voice-helper/      桌面端离线语音识别子进程（keytao-voice）
crates/keytao-ime-ipc/           共享 IME 引擎 IPC 协议
crates/keytao-theme/             theme.yaml 解析与共享 UI model
crates/keytao-schema-logo/       共享方案 Logo 渲染
crates/librime-sys/              librime 绑定，经 [patch.crates-io] 引入，不是 workspace 成员
crates/keytao-linux-ime/         Linux daemon
crates/keytao-macos-ime/         macOS IMKit bundle（Swift）
crates/keytao-windows-ime/       Windows TSF DLL
crates/keytao-windows-ime-server/ Windows IME 独立引擎服务
crates/keytao-setup-helper/      Windows 安装前进程检查工具
crates/keytao-ios-ime/           iOS 键盘扩展（Swift）
packaging/                       Linux / Windows 打包
scripts/                         构建、打包、校验与性能脚本
```

## 开发环境

`nix develop`，或用 direnv 自动加载（`.envrc` 为 `use flake`）。macOS 上 devShell 不含 Wayland/IBus 等 Linux 专用库：

```bash
direnv allow
```

macOS 不用 nix 时，使用 vendored librime：

```bash
scripts/fetch-librime.sh --platform macos
export RIME_INCLUDE_DIR=$PWD/vendor/librime/macos-universal/include
export RIME_LIB_DIR=$PWD/vendor/librime/macos-universal/lib
```

运行 App：

```bash
cd flutter_app
flutter pub get
flutter run
```

Android 使用 NDK `27.0.12077973`、API 24 和 `ANDROID_STL=c++_shared` 从源码构建 librime runtime。版本读取 `scripts/librime-versions.env` 的 `LIBRIME_VERSION`，可用同名环境变量覆盖；发布 ABI 为 `arm64-v8a`、`armeabi-v7a` 和 `x86_64`：

```bash
scripts/build-android-librime.sh --abi arm64-v8a
# Or build all three release ABIs:
scripts/build-android-librime.sh --all
# Rust environment for one ABI:
source <(scripts/android-librime-runtime.sh env --abi arm64-v8a)
cargo check -p keytao-core --target aarch64-linux-android
```

Android 的 `librime.so` 合并 Lua、Octagram（grammar）、`chinese-ime-lm`（`ime_lm`）、predict 和 levers 模块，不依赖 `libFcitx5*`；随包保留 NDK 的 `libc++_shared.so`。`scripts/patches/librime-android.patch` 固定收录 fcitx5-android/prebuilder 补丁，保留 KeyTao 依赖的 `save_options` 开关持久化和旧配置兼容处理。CI 按 ABI 缓存 runtime，但每次发布重新获取 OpenCC 和基础 `rime-data`。Android 离线语音库由 `scripts/build-android-speech.sh` 单独编译并校验 16 KB 页对齐。

回滚时可运行 `scripts/android-librime-runtime.sh import-fcitx5-rime --abi arm64-v8a`，再运行 `scripts/android-librime-runtime.sh sync --abi arm64-v8a --assets-dir flutter_app/build/app/generated/keytao/assets`，将 APK runtime 的完整依赖闭包放入 Gradle `jniLibs`，并将 assets 写入 Gradle 使用的生成目录，避免重复打包。此入口默认固定到 env 文件的 `FCITX5_ANDROID_VERSION`，`ANDROID_LIBRIME_EXPECTED` 仅校验该回滚版本，不约束源码构建。

iOS 需要先构建并导入 librime：

```bash
scripts/build-ios-librime.sh --target aarch64-apple-ios
```

## 测试

```bash
cargo test
# On macOS:
DYLD_FALLBACK_LIBRARY_PATH=$RIME_LIB_DIR cargo test
```

`RIME_INCLUDE_DIR` / `RIME_LIB_DIR` 按上一节设置。`keytao-core`、`keytao-app-core` 和 `keytao-windows-ime` 依赖进程级 librime 状态，运行测试时加 `-- --test-threads=1`。`keytao-linux-ime` 和 `keytao-windows-ime` 按 `cfg(target_os)` 隔离，只在对应系统上编译实际代码。

- `scripts/check-core-cross.sh`：在 macOS 上用 zig 对 `keytao-app-core`、`keytao_app_bridge` 和 Windows 的 `keytao-setup-helper` 做交叉类型检查，需要 Nix 和 `vendor/librime/{macos-universal,windows-x64}/include`。
- `crates/keytao-ios-ime/test-*.sh`：在宿主工具链上跑 iOS 键盘的 Swift 单元测试；`scripts/verify-ios-ime.sh` 对 iOS 键盘源码做 SDK 类型检查并校验工程与 runtime 布局。
- `ruby scripts/check-release-workflow.rb`：离线检查 Release 工作流契约。
- `node --test scripts/*.test.mjs`：检查版本同步等构建脚本。
- `python3 scripts/test-macos-postinstall.py`：检查 macOS 安装后脚本。
- `python3 packaging/linux/check.py`、`python3 packaging/windows/check-static.py`：检查两个平台的打包文件。
- `python3 packaging/windows/tests/voice_packaging_test.py`、`unelevated_launch_test.py`：检查 Windows 安装脚本，后一个需要 `makensis`。
- `lua crates/keytao-app-core/tests/remove_filter.lua`：检查删词过滤脚本。
- `scripts/make-android-test-fixture.sh`：重新生成 Android 仪器化测试用的方案 fixture（`flutter_app/android/app/src/androidTest/assets/keytao-schema-fixture.zip`）。
- `scripts/perf_profile_macos.sh`：在隔离目录运行 macOS Profile 版 Flutter App 性能基准，不触碰真实用户数据。
- `scripts/perf-windows-ime.ps1`：测量 Windows IME 引擎服务与 TSF 宿主进程的启动、内存和候选延迟。
- `scripts/perf-linux-ime.sh`：测量 Linux `keytao-ime` daemon 的启动、内存、空闲唤醒与 X11/Wayland 候选框延迟。
- `flutter_app/android/perf-keyboard.py`：在已启动的 Android 模拟器上测量键盘弹出、按键帧耗时、滚动、内存和空闲开销。
- `scripts/build-readme-images.sh`：运行 Flutter 截图与动图测试，生成并压缩 `docs/images/` 下的展示图与演示 GIF（需要 `flutter`、`cwebp`、`magick`、`ffmpeg`）。
- `scripts/build-icon-font.py`：按 `scripts/icon-glyphs.txt` 从 `@tabler/icons-webfont`（3.55.0）裁剪并生成 App 图标字体（需要 `fonttools`）。

## 打包构建

| 平台 | 命令 | 产物 |
| --- | --- | --- |
| Linux | `scripts/build-linux.sh`（需要 Docker，按 builder 原生架构构建） | `dist/keytao-app-<version>-linux-{x64,arm64}.{deb,rpm}` |
| macOS | `scripts/build-macos.sh --all-archs` | `target/keytao-macos-pkg/` 下的 universal、arm64、x86_64 DMG（均内含对应 pkg） |
| Windows | `powershell -ExecutionPolicy Bypass -File scripts\build-windows-flutter.ps1 -Arch x64` | `target\release\bundle\nsis\keytao-app-<version>-windows-x64-setup.exe` |
| Android | `scripts/build-android-librime.sh --all && scripts/build-android-speech.sh && (cd flutter_app && flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64,android-x64)` | `flutter_app/build/app/outputs/flutter-apk/app-<abi>-release.apk` |
| iOS | `scripts/build-ios-librime.sh --target aarch64-apple-ios && scripts/build-flutter-ios.sh` | `flutter_app/build/ios/ipa/keytao-app-<version>-ios-arm64-unsigned.ipa` |

各平台发行包都自带 librime、OpenCC 数据和基础 `rime-data`，App 与系统输入法使用同一套 runtime。Linux 在 `ubuntu:24.04` 中通过 `scripts/build-linux-librime.sh` 从源码构建 [版本文件](../scripts/librime-versions.env) 固定的 librime，将 Lua、Octagram 与 `ime_lm` 合并进单个 stripped `librime.so.1`，不使用 Ubuntu apt 的 librime。升级后 daemon 会在独立子进程中重新部署已有方案，成功后自动重载。平台细节：macOS 见 [crates/keytao-macos-ime/README.md](../crates/keytao-macos-ime/README.md#构建与排查)，Linux 见 [packaging/linux/README.md](../packaging/linux/README.md)，Windows 见 [packaging/windows/README.md](../packaging/windows/README.md)。

Android 构建需要 Zig 0.17.0 和 Android NDK `27.0.12077973`。三种 ABI 的 libjd-engine 均从固定上游源码构建，并按 App 的最低 Android API 链接系统 libc。iOS 设备包将上游 libjd-engine 静态链接到 App 和键盘扩展。

## 发版流程

版本唯一来源是根目录 `Cargo.toml` 的 `[workspace.package].version`。

1. `node scripts/sync-version.mjs --set <version> && cargo update --workspace`，同步更新 `Cargo.toml`、`flutter_app/pubspec.yaml` 和 `Cargo.lock`，然后提交。
2. 可选预跑：在分支上手动触发 Release 工作流（`workflow_dispatch`，可选指定 `version` 和 `librime_version`），构建全部平台并运行 `build-nix`，不创建 Release。
3. 撰写本版更新说明，按平台列出用户可见的新功能、修复和兼容性变化。推送 tag `v<version>` 后，在构建完成前用 `gh release create v<version> --draft --verify-tag --notes-file <file>` 保存说明。`release.yml` 会为产物生成构建出处证明（`actions/attest`），复用该草稿上传产物并复制到 CDN 后公开发布，带预发布后缀的版本标记为 prerelease；复制到 CDN 失败时版本保持草稿，修复后重跑失败的任务即可。CI 上传产物后会自动在说明末尾添加按系统下载表。
4. Release 附件全部上传后，`release.yml` 自动执行 `scripts/update-nix-release.sh <version>`，更新 `flake.nix` 中的版本与哈希、检查 flake，并将变更提交到 `main`。

`.github/workflows/sync-cdn.yml` 每 4 小时把上游的方案、附加方案和模型同步到 CDN，每周三、六（UTC 04:00）另外补齐 App 安装包并刷新索引。某个上游失败时保留它原来的条目，其他条目照常更新。急需时可以手动触发。

`update-nix-release.sh` 用 `nix store prefetch-file` 获取 x64 / arm64 两份 deb 的 SHA-256，全部成功后才更新 `flake.nix` 的版本与哈希；它不更新 `flake.lock`。如需手动恢复同步，可在已安装 Nix 和 Python 3 的环境执行该脚本，再检查并提交 `flake.nix`。`build-nix` 只在 `workflow_dispatch` 时运行，构建 `flake.nix` 固定的已发布 deb 并执行 `nix flake check --no-build`。
