# Linux packages

`scripts/build-linux.sh` builds the `key-tao` deb and rpm for the native
architecture of the Docker builder. `packaging/linux/build-packages.sh` stages
the tree and `packaging/linux/key-tao.spec` packages it as rpm.

## Installed files

- `/usr/lib/KeyTao/`: Flutter bundle, `keytao-ime`, `runtime/` (one stripped
  `librime.so.1` with merged Lua/Octagram, OpenCC data and `rime-data`) and `rime-data -> runtime/rime-data`.
- `/usr/bin/keytao-app`, `/usr/bin/keytao-ime`: relative symlinks into
  `/usr/lib/KeyTao`, so `current_exe()` and Dart `resolvedExecutable` find the
  bundle root.
- `/usr/share/applications/KeyTao.desktop`: app entry (`StartupWMClass=keytao-app`, registers `x-scheme-handler/keytao`).
- `/usr/share/applications/keytao-wayland-launcher.desktop`: KDE virtual
  keyboard entry.
- `/usr/share/ibus/component/keytao.xml`: IBus component.
- `/etc/xdg/autostart/keytao-ime.desktop`: login autostart (`NotShowIn=GNOME;`).
- `/usr/share/icons/hicolor/<size>/apps/keytao-app.png`.

RPATHs: the app uses `$ORIGIN/lib`, bridge libraries `$ORIGIN:$ORIGIN/../runtime/lib`,
and the daemon `$ORIGIN/runtime/lib`. KeyTao bundles librime.

The `ubuntu:24.04` builder runs `scripts/build-linux-librime.sh` with the pins in
`scripts/librime-versions.env`; it does not install apt librime. Snappy remains a
system dependency for existing compressed user dictionaries. On a runtime version
change, the daemon redeploys existing schemes in a separate child process and
reloads after success.

## Dependencies

- deb: `libegl1, libgl1, procps` plus the direct shared-library dependencies
  computed by `dpkg-shlibdeps`.
- rpm: `gtk3, libEGL.so.1()(64bit), libGL.so.1()(64bit), (procps-ng or procps)` (see
  `key-tao.spec`), plus directly linked libraries.

## Versions

File names keep the hyphen. Inside both packages a prerelease is written with
`~` (`1:4.0.0~alpha.5`), which sorts before the final `1:4.0.0`. Never drop the
epoch: up to 4.0.0-alpha.4 the packages had no epoch and wrote `4.0.0-alpha.4`
(deb) and `4.0.0_alpha.4` (rpm), which both sort after `4.0.0`.
`scripts/verify-linux-bundles.sh` checks the updates from those versions.

## Checks

- `python3 packaging/linux/check.py`: offline staging and contract fixtures.
- `scripts/build-linux.sh`: build both packages into `dist/`.
- `scripts/verify-linux-bundles.sh [target/release/bundle] [<version>]`: recheck
  the built packages inside the existing builder image.
