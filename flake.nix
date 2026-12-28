{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      ...
    }:
    (flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs {
          inherit system;
          config = {
            allowUnfree = true;
            android_sdk.accept_license = true;
          };
        };

        # Drop packages the host can't build (e.g. wayland/ibus on darwin) so the
        # devShell evaluates on macOS too; on Linux the lists are unchanged.
        availableOnly = builtins.filter (pkgs.lib.meta.availableOn pkgs.stdenv.hostPlatform);

        runtimeLibs = availableOnly (with pkgs; [
          librime
          libxcb
          libxkbcommon
          wayland
          dbus
          gtk3
          glib
          gdk-pixbuf
          pango
          atk
          cairo
          harfbuzz
          freetype
          bzip2
          xz
          openssl
          xdotool
          ibus
        ]);

        ndkVersion = "27.0.12077973"; # NDK r27
        cmdLineToolsVer = "13.0";

        androidComposition = pkgs.androidenv.composeAndroidPackages {
          cmdLineToolsVersion = cmdLineToolsVer;
          platformToolsVersion = "37.0.1";
          buildToolsVersions = [ "36.0.0" ];
          platformVersions = [ "36" ];
          includeNDK = true;
          ndkVersions = [ ndkVersion ];
          abiVersions = [
            "arm64-v8a"
            "x86_64"
          ];
          includeEmulator = false;
          includeSources = false;
          includeSystemImages = false;
          systemImageTypes = [ ];
          useGoogleAPIs = false;
          useGoogleTVAddOns = false;
        };

        androidSdk = androidComposition.androidsdk;
      in
      let
        version = (builtins.fromTOML (builtins.readFile ./Cargo.toml)).workspace.package.version;
        # Update after each release with scripts/update-nix-release.sh.
        releaseVersion = "4.0.0-alpha.2";
        releaseHashes = {
          x86_64-linux = "sha256-1mq9fSjGP3LodSpFmQxGEz5zGEfMaiKQXshMyYqphug=";
          aarch64-linux = "sha256-YKtu1S79zPDkmEzDkOymYiNaA9HwAsU/CP826kYUPMM=";
        };
      in
      let
        # Keep these pins in sync with scripts/bundle-libjd-engine.py.
        libjdVersion = "v0.14.0";
        libjdRepo = "https://github.com/hronro/ime-jd";
        libjdLinux = {
          x86_64-linux = {
            arch = "x86_64";
            hash = "sha256-r/t+vd+4n7Fsv7sEJHN5oMkrZf2Bxvp8p3/r4CHNRqg=";
          };
          aarch64-linux = {
            arch = "arm64";
            hash = "sha256-zrolbWwChL/14oVkPc8/GmgpOHjLF6x49Tp8jrtXtlE=";
          };
        }.${system};
        libjdArchive = pkgs.fetchurl {
          url = "${libjdRepo}/releases/download/${libjdVersion}/libjd-engine-${libjdVersion}-linux-${libjdLinux.arch}.so.tar.xz";
          inherit (libjdLinux) hash;
        };
        libjdLicense = pkgs.fetchurl {
          url = "https://raw.githubusercontent.com/hronro/ime-jd/${libjdVersion}/LICENSE";
          hash = "sha256-OXLcl0T2SZ8Pmy2/dmlvKuetivmyPd5m1q+Gyd+zaYY=";
        };

        keytaoVoiceHelper = pkgs.rustPlatform.buildRustPackage {
          pname = "keytao-voice";
          inherit version;
          src = pkgs.lib.cleanSource ./.;
          cargoLock.lockFile = ./Cargo.lock;
          cargoBuildFlags = [
            "--package"
            "keytao-voice-helper"
            "--bin"
            "keytao-voice"
          ];
          nativeBuildInputs = with pkgs; [
            makeWrapper
          ];
          doCheck = false;
          postInstall = ''
            wrapProgram "$out/bin/keytao-voice" \
              --set KEYTAO_PULSE_SIMPLE "${pkgs.libpulseaudio}/lib/libpulse-simple.so.0"
          '';
        };

        keytaoLinuxIme = pkgs.rustPlatform.buildRustPackage {
          pname = "keytao-linux-ime";
          inherit version;
          src = pkgs.lib.cleanSource ./.;
          cargoLock.lockFile = ./Cargo.lock;
          cargoBuildFlags = [
            "--package"
            "keytao-linux-ime"
            "--bin"
            "keytao-ime"
          ];
          nativeBuildInputs = with pkgs; [
            pkg-config
            llvmPackages.libclang
            xz
          ];
          buildInputs = with pkgs; [
            librime
            libxkbcommon
            wayland
            libxcb
            libx11
            dbus
            zlib
          ];
          doCheck = false;
          RIME_INCLUDE_DIR = "${pkgs.librime}/include";
          RIME_LIB_DIR = "${pkgs.librime}/lib";
          LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
          # Install the KDE Virtual Keyboard desktop entry so keytao-ime appears in
          # KDE Settings → Virtual Keyboard.  X-KDE-Wayland-VirtualKeyboard=true tells
          # KWin to spawn the process with a private WAYLAND_SOCKET fd.
          postInstall = ''
            ln -s "${keytaoVoiceHelper}/bin/keytao-voice" "$out/bin/keytao-voice"
            mkdir -p "$out/bin/runtime/lib"
            tar -xJOf "${libjdArchive}" libjd.so > "$out/bin/runtime/lib/libjd-engine.so"
            install -m644 "${libjdLicense}" "$out/bin/runtime/libjd-engine-LICENSE.txt"
            cat > "$out/bin/runtime/libjd-engine-SOURCE.txt" <<'EOF'
            libjd-engine ${libjdVersion} (GPL-3.0)
            Upstream source: ${libjdRepo}/tree/${libjdVersion}
            Upstream release: ${libjdRepo}/releases/tag/${libjdVersion}
            EOF

            install -Dm644 \
              crates/keytao-linux-ime/keytao-wayland-launcher.desktop \
              $out/share/applications/keytao-wayland-launcher.desktop
            substituteInPlace $out/share/applications/keytao-wayland-launcher.desktop \
              --replace-fail 'Exec=keytao-ime' "Exec=$out/bin/keytao-ime"

            # ibus-daemon scans $XDG_DATA_DIRS/ibus/component on startup; without
            # this file KeyTao only exists for as long as the running daemon
            # remembers the RegisterComponent call.
            install -Dm644 \
              crates/keytao-linux-ime/keytao.xml \
              $out/share/ibus/component/keytao.xml
            substituteInPlace $out/share/ibus/component/keytao.xml \
              --replace-fail '<exec>keytao-ime' "<exec>$out/bin/keytao-ime"
          '';
        };

        keytaoAppRelease = pkgs.stdenv.mkDerivation {
          pname = "keytao-app-bin";
          version = releaseVersion;
          src = pkgs.fetchurl {
            url = "https://github.com/xkinput/keytao-app/releases/download/v${releaseVersion}/keytao-app-${releaseVersion}-linux-${
              {
                x86_64-linux = "x64";
                aarch64-linux = "arm64";
              }
              .${system}
            }.deb";
            hash = releaseHashes.${system};
          };
          nativeBuildInputs = with pkgs; [
            dpkg
            autoPatchelfHook
            wrapGAppsHook3
            makeWrapper
          ];
          buildInputs = with pkgs; [
            stdenv.cc.cc.lib
            libxkbcommon
            libxcb
            dbus
            glib
            gtk3
            gdk-pixbuf
            pango
            atk
            cairo
            harfbuzz
            libepoxy
            fontconfig
            gflags
            snappy
            libunwind
            zlib
          ];
          # Flutter loads GL/EGL dynamically, so DT_NEEDED alone is insufficient.
          runtimeDependencies = [ pkgs.libglvnd ];
          unpackPhase = ''
            runHook preUnpack
            dpkg-deb -x "$src" .
            runHook postUnpack
          '';
          dontConfigure = true;
          dontBuild = true;
          dontStrip = true;
          installPhase = ''
            runHook preInstall
            mkdir -p "$out"
            cp -a usr/bin usr/lib usr/share etc "$out/"
            install -Dm644 ${./packaging/linux/KeyTao.desktop} \
              "$out/share/applications/KeyTao.desktop"
            substituteInPlace "$out/share/applications/KeyTao.desktop" \
              --replace-fail 'Exec=keytao-app' "Exec=$out/bin/keytao-app"
            substituteInPlace "$out/share/applications/keytao-wayland-launcher.desktop" \
              "$out/etc/xdg/autostart/keytao-ime.desktop" \
              --replace-fail 'Exec=keytao-ime' "Exec=$out/bin/keytao-ime"
            substituteInPlace "$out/share/ibus/component/keytao.xml" \
              --replace-fail '<exec>keytao-ime' "<exec>$out/bin/keytao-ime"
            runHook postInstall
          '';
          preFixup = ''
            addAutoPatchelfSearchPath "$out/lib/KeyTao/lib" "$out/lib/KeyTao/runtime/lib"
            # Wrap the bin symlinks; keep the real executables beside their data.
            gappsWrapperArgs+=(
              --prefix PATH : "${pkgs.lib.makeBinPath [ pkgs.procps ]}"
              --prefix LD_LIBRARY_PATH : "$out/lib/KeyTao/lib:$out/lib/KeyTao/runtime/lib"
              --set KEYTAO_PULSE_SIMPLE "${pkgs.libpulseaudio}/lib/libpulse-simple.so.0"
            )
          '';
          postFixup = ''
            if [ -x "$out/lib/KeyTao/keytao-voice" ]; then
              wrapProgram "$out/lib/KeyTao/keytao-voice" \
                --set KEYTAO_PULSE_SIMPLE "${pkgs.libpulseaudio}/lib/libpulse-simple.so.0"
            fi
          '';
          meta = {
            description = "KeyTao official Linux release, repackaged from deb";
            homepage = "https://github.com/xkinput/keytao-app";
            platforms = [
              "x86_64-linux"
              "aarch64-linux"
            ];
            mainProgram = "keytao-app";
          };
        };
      in
      {
        packages = pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          default = keytaoAppRelease;
          keytao-app-bin = keytaoAppRelease;
          keytao-linux-ime = keytaoLinuxIme;
          keytao-voice = keytaoVoiceHelper;
        };

        apps = pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          default = {
            type = "app";
            program = "${keytaoAppRelease}/bin/keytao-app";
          };
        };

        devShells.default = pkgs.mkShell {
          # Tools (go into PATH / nativeBuildInputs, no effect on RPATH)
          packages = availableOnly [
            androidSdk
            pkgs.jdk17
            pkgs.curl
            pkgs.file
            pkgs.unzip
            pkgs.patchelf
            pkgs.pkg-config
            pkgs.sccache
          ];

          # Runtime libraries: placed in buildInputs so the Nix cc-wrapper
          # automatically injects -L/-rpath into NIX_LDFLAGS, which cargo uses
          # when linking. This gives every compiled binary the correct RPATH
          # without needing patchelf.
          buildInputs = runtimeLibs ++ availableOnly (with pkgs; [
            gdk-pixbuf.dev
            harfbuzz.dev
            freetype.dev
            bzip2.dev
            xz.dev
          ]);

          ANDROID_HOME = "${androidSdk}/libexec/android-sdk";
          NDK_HOME = "${androidSdk}/libexec/android-sdk/ndk/${ndkVersion}";
          RIME_INCLUDE_DIR = "${pkgs.librime}/include";
          RIME_LIB_DIR = "${pkgs.librime}/lib";
          LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
          BINDGEN_EXTRA_CLANG_ARGS = "-I${pkgs.librime}/include";
          BZIP2_LIB_DIR = "${pkgs.bzip2}/lib";
          BZIP2_INCLUDE_DIR = "${pkgs.bzip2.dev}/include";
          LZMA_API_STATIC = "0";

          # Ensure runtime libs are findable even when cargo doesn't embed RPATH.
          # As a flake attribute (not shellHook), direnv's `use flake` exports this.
          LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath runtimeLibs;

          shellHook = ''
            export JAVA_HOME="${pkgs.jdk17}"
            export RUSTC_WRAPPER="${pkgs.sccache}/bin/sccache"
            export CARGO_INCREMENTAL=0

          ''
          + pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
            # Generate GTK IM Modules cache safely so direnv doesn't destroy it
            export GTK_PATH="${pkgs.gtk3}/lib/gtk-3.0/3.0.0:${pkgs.ibus}/lib/gtk-3.0/3.0.0"
            _immodules_cache="$HOME/.cache/keytao-immodules.cache"
            if ${pkgs.gtk3}/bin/gtk-query-immodules-3.0 > "/tmp/keytao_im.tmp" 2>/dev/null; then
                ${pkgs.gtk3}/bin/gtk-query-immodules-3.0 ${pkgs.ibus}/lib/gtk-3.0/3.0.0/immodules/im-ibus.so >> "/tmp/keytao_im.tmp" 2>/dev/null
                mv "/tmp/keytao_im.tmp" "$_immodules_cache"
            fi
            export GTK_IM_MODULE_FILE="$_immodules_cache"
          ''
          + ''

            # Add Android platform-tools (adb) and cmdline-tools to PATH
            export PATH="${androidSdk}/libexec/android-sdk/platform-tools:$PATH"
            export PATH="${androidSdk}/libexec/android-sdk/cmdline-tools/${cmdLineToolsVer}/bin:$PATH"

                        # Embed RPATH for all runtime libs so binaries work without LD_LIBRARY_PATH.
                        # The -L flags are injected via NIX_LDFLAGS by mkShell; here we add -rpath
                        # so the dynamic linker finds the libs at runtime even outside the shell.
                        # Note: Rust on Linux defaults to lld (-fuse-ld=lld via gcc-ld wrapper),
                        # so no explicit linker selection is needed here.
                        export RUSTFLAGS="-C link-arg=-Wl,-rpath,${pkgs.lib.makeLibraryPath runtimeLibs}"

                        # Nix's mkShell sets DEVELOPER_DIR / SDKROOT to the Nix apple-sdk, which
                        # lacks libiconv.tbd stubs, so point SDKROOT at the Xcode CLT SDK.
                        unset DEVELOPER_DIR
                        # Try CLT SDK paths in order of preference; fall back to leaving SDKROOT as-is.
                        for _sdk_candidate in \
                          "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk" \
                          "/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk" \
                          "/Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk"; do
                          if [ -d "$_sdk_candidate" ]; then
                            export SDKROOT="$_sdk_candidate"
                            break
                          fi
                        done
          '';
        };
      }
    ))
    // {
      nixosModules.default = import ./nix/nixos.nix { inherit self; };
    };
}
