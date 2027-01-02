# Flutter Windows package

Build on x64 Windows with Flutter, Rust, LLVM, Visual Studio C++ (including
ARM64/ARM64EC tools), and NSIS 3 with its standard plugins installed:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/build-windows-flutter.ps1 -Arch x64
```

The workspace version in `Cargo.toml` is authoritative. Output is
`target/release/bundle/nsis/keytao-app-<version>-windows-x64-setup.exe`. The
app is x64; its TSF payload serves x86, x64, and native ARM64/ARM64EC hosts,
and includes `keytao-windows-ime-server.exe` and `keytao-voice.exe` for x64 and
ARM64. `-DryRun` prints the build plan without building or installing anything.

## Package contract

- `scripts/build-windows-flutter.ps1`: KeyTao (`ink.rea.keytao-app`), workspace
  version, build order (`x86 -> x64 -> arm64 -> arm64x`), voice/setup helpers,
  and verified installer output.
- `packaging/windows/keytao.nsi`: publisher `rea`, per-machine x64
  installation, `Software\Microsoft\Windows\CurrentVersion\Uninstall\KeyTao`
  and `Software\rea\KeyTao` registry keys.
- `flutter_app/windows/CMakeLists.txt`: `current`/`arm64x`/`x86` staging, app
  DLLs at the executable root, and packaged resources.
- `.github/workflows/release.yml`: canonical output directory and
  `keytao-app-<version>-windows-x64-setup.exe` release asset name.
- `crates/keytao-app-core/src/ime_status/windows.rs`: runtime lookup under
  `resource_dir/keytao-windows-ime-runtime`, then `rime-data`.

### Upgrades, payload replacement, and post-install launch

- `upgrade-existing.nsh` updates existing Flutter installations in place (and
  runs `/S /UPDATE _?=$INSTDIR` for legacy Tauri installs). Complete old
  `%ProgramFiles%\KeyTao\keytao-windows-ime-runtime` directories stay intact
  for already-running hosts; each install registers a fresh versioned runtime
  directory. User data at `%LOCALAPPDATA%\ink.rea.keytao-app` and
  `%APPDATA%\keytao` is never removed.
- `nsis-hooks.nsh` owns versioned runtime staging, AppContainer RX ACLs,
  `keytao://` protocol registration, HKLM `WindowsImeRuntimeDir`, and TSF
  registration/unregistration. Ordinary uninstall deletes only manifest files
  and the Program Files runtime tree, keeping unrelated files in a custom
  install directory.
- `replace-payload.nsh` replaces manifest files by renaming an existing file to
  a unique backup in the same directory first and restoring it if copying
  fails. Mapped backups stay valid for running processes and are scheduled for
  removal on reboot (`/REBOOTOK`) without forcing an immediate reboot.
- `unelevated-launch.nsh` launches `keytao-app.exe` on finish (or silent
  `/KEYTAO_RESTART`) using the interactive non-elevated shell token via
  `CreateProcessWithTokenW` and fails closed if a non-elevated shell token is
  unavailable.

### Process stopping

- `running-processes.nsh` previews this installation's running KeyTao processes
  before install or uninstall; clicking Continue stops them and repeats the
  check immediately before payload changes (including silent runs). Weasel,
  browsers, Explorer, and other IME hosts stay open; loading a KeyTao/Rime DLL
  is never treated as ownership.
- `keytao-setup-helper.exe` (bundled for both x64 and ARM64, extracted to
  `$PLUGINSDIR` according to `IsNativeARM64`) matches only `keytao-app.exe` and
  legacy `keytao.exe` at exact paths in `$INSTDIR`. `--stop-owned-processes`
  rechecks path and creation time on the held handle and never kills a process
  tree. Installer exit code `32` means a KeyTao process stayed running; `1`
  means detection or stopping failed.
- KeyTao runs librime in `keytao-windows-ime-server.exe` by default; see
  [Windows IME engine server](../../docs/windows-ime-server.md). Pre-uninstall
  removes HKCU `Run\KeyTaoImeServer` and stops `keytao-windows-ime-server.exe`
  and `keytao-voice.exe` with `taskkill /IM ... /F`; install/upgrade/replace
  paths also stop `keytao-voice.exe` before modifying payload files.

### Runner arguments

The native runner sends forwarded launches on `keytao/windows` as
`appArgs(List<String>)`; first-launch arguments use `dart_entrypoint_arguments`.
Forwarded launches wait for the native channel and queue until the first frame.

## Offline checks

```sh
python3 packaging/windows/check-static.py
python3 packaging/windows/tests/unelevated_launch_test.py
python3 packaging/windows/tests/voice_packaging_test.py
clang++ -std=c++17 -Wall -Wextra -Werror -Ipackaging/windows/tests -Iflutter_app/windows/runner packaging/windows/tests/single_instance_test.cpp flutter_app/windows/runner/single_instance.cpp -o /private/tmp/keytao-b4w-single-instance-test
/private/tmp/keytao-b4w-single-instance-test
```

On Windows with NSIS 3 (also executed in `.github/workflows/release.yml`):

```powershell
cargo build --release --target x86_64-pc-windows-msvc -p keytao-setup-helper
powershell -NoProfile -ExecutionPolicy Bypass -File packaging/windows/tests/check_running_processes_test.ps1 -SetupHelper target/x86_64-pc-windows-msvc/release/keytao-setup-helper.exe
powershell -NoProfile -ExecutionPolicy Bypass -File packaging/windows/tests/running_processes_gate_test.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File packaging/windows/tests/replace_payload_test.ps1
```

The PowerShell fixtures test selective stopping, read-only previews,
upgrade recovery, loaded-DLL replacement, Unicode reports, and silent exit
codes in isolated processes without touching user applications or the machine
reboot-deletion queue.

## Required Windows CI and device acceptance

- Build MSVC runner/resources, all IME targets, and NSIS, then pass
  `scripts/verify-windows-bundle.ps1` without `-LayoutOnly` or
  `-SkipInstaller` (checks PE architecture, resource hashes, dependency
  closure, TSF exports/icons/load behavior, version resources, and installer).
- Verify in-place upgrade and legacy upgrade in default and custom paths
  (preserving user data and a single uninstall entry), silent upgrade, locked
  files, and clean uninstall.
- Verify first launch, concurrent launch, minimized-window restore,
  Unicode/empty/quoted arguments, `keytao://ime/redeploy` reaching Dart once,
  UAC registration, and x86/x64/ARM64/ARM64EC hosts.
