# Linux packages

`scripts/build-linux.sh` builds the `key-tao` deb and rpm for the native
architecture of the Docker builder (`x86_64` → `x64`, `aarch64` → `arm64`).
`scripts/container-build.sh` compiles the binaries and prepares the runtime
closure; `packaging/linux/build-packages.sh` stages the tree and invokes
`packaging/linux/key-tao.spec` for rpm and `dpkg-deb` for deb. Only deb and rpm
are produced (no AppImage or tarball).

## Installed files

- `/usr/lib/KeyTao/`:
  - Flutter app bundle (`keytao-app`, `lib/`, `data/`, with unused Flutter fonts pruned by `scripts/prune-unused-flutter-fonts.py --keep-regular`).
  - `keytao-ime`: Linux input method daemon.
  - `keytao-voice`: offline speech recognition helper (no `/usr/bin/keytao-voice` symlink).
  - `install-update`: root-authorized package upgrade helper (`packaging/linux/install-update.sh`).
  - `runtime/`: `default-theme.yaml`, `rime-data/` (base Rime configs + OpenCC data), `lib/librime.so.1` (single stripped library with merged Lua, Octagram, and `ime_lm` modules), `lib/libjd-engine.so`, `libjd-engine-LICENSE.txt`, and `libjd-engine-SOURCE.txt`.
  - `rime-data -> runtime/rime-data`.
- `/usr/bin/keytao-app`, `/usr/bin/keytao-ime`: relative symlinks into
  `/usr/lib/KeyTao`, so `current_exe()` and Dart `resolvedExecutable` resolve
  the bundle root.
- `/usr/share/applications/KeyTao.desktop`: app launcher (`StartupWMClass=keytao-app`, handles `x-scheme-handler/keytao`).
- `/usr/share/applications/keytao-wayland-launcher.desktop`: KDE Virtual Keyboard entry (`X-KDE-Wayland-VirtualKeyboard=true`).
- `/usr/share/ibus/component/keytao.xml`: IBus component (`keytao-ime --ibus-engine`).
- `/etc/xdg/autostart/keytao-ime.desktop`: login autostart (`NotShowIn=GNOME;`).
- `/usr/share/icons/hicolor/<size>/apps/keytao-app.png`.

## Runtime & RPATHs

- `keytao-app`: `$ORIGIN/lib`
- Flutter bridge/native libraries (`lib/*.so*`): `$ORIGIN:$ORIGIN/../runtime/lib`
- `keytao-ime`: `$ORIGIN/runtime/lib`
- `runtime/lib/*.so*`: `$ORIGIN`
- `keytao-voice`: RPATH stripped; links only standard system C/C++/runtime libraries (GLIBC version must not exceed `keytao-ime`) and loads PulseAudio dynamically.

The `ubuntu:24.04` builder runs `scripts/build-linux-librime.sh` with pins from
`scripts/librime-versions.env` (no apt librime). LevelDB, marisa, OpenCC, and
yaml-cpp are linked statically into `librime.so.1`; Snappy remains a system
runtime dependency for existing compressed user dictionaries. On a librime
version change, `keytao-ime` redeploys existing schemes in a child process and
reloads after success.

## Dependencies

- **deb** (`DEBIAN/control`):
  - `Depends`: `libegl1, libgl1, procps` plus direct shared-library dependencies from `dpkg-shlibdeps`.
  - `Recommends`: `libpulse0`.
- **rpm** (`packaging/linux/key-tao.spec`):
  - `Requires`: `gtk3, libEGL.so.1()(64bit), libGL.so.1()(64bit), (procps-ng or procps)` plus auto-detected shared libraries.
  - `Recommends`: `pulseaudio-libs`.

## Versions

Artifact file names keep the hyphen (e.g. `keytao-app-4.0.0-linux-x64.deb`).
Inside deb and rpm metadata, prerelease hyphens become `~` with epoch `1`
(e.g. `1:4.0.0~alpha.5`), sorting before `1:4.0.0`. Keep epoch `1`: packages up
to `4.0.0-alpha.4` had no epoch and used `4.0.0-alpha.4` / `4.0.0_alpha.4`,
which sort after `4.0.0`. `scripts/verify-linux-bundles.sh` checks upgrade
ordering from those versions.

## Checks

- `python3 packaging/linux/check.py`: offline staging fixtures and layout contract.
- `scripts/build-linux.sh`: build and verify deb and rpm into `dist/`.
- `scripts/verify-linux-bundles.sh [target/release/bundle] [<version>]`: re-verify built packages inside the existing builder image (metadata, dependencies/recommends, ELF RPATHs, merged Lua, Snappy, `libjd-engine.so`, `keytao-voice` linkage, and deb/rpm file parity).
