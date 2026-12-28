#!/usr/bin/env python3
"""Static contract checks for Windows voice helper packaging, build, and uninstall."""

import pathlib

REPO = pathlib.Path(__file__).resolve().parents[3]
WIN = REPO / "packaging/windows"
SCRIPTS = REPO / "scripts"


def read(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


def main() -> None:
    nsi = read(WIN / "keytao.nsi")
    hooks = read(WIN / "nsis-hooks.nsh")
    running = read(WIN / "running-processes.nsh")
    upgrade = read(WIN / "upgrade-existing.nsh")
    replace = read(WIN / "replace-payload.nsh")
    build_ime = read(SCRIPTS / "build-windows-ime.ps1")
    build_arm64x = read(SCRIPTS / "build-windows-arm64x.ps1")
    verify = read(SCRIPTS / "verify-windows-bundle.ps1")
    helper_main = read(REPO / "crates/keytao-voice-helper/src/main.rs")
    workflow = read(REPO / ".github/workflows/ime-regressions.yml")

    # 1. No console window on Windows.
    assert '#![cfg_attr(windows, windows_subsystem = "windows")]' in helper_main

    # 2. Built for x64 and ARM64 through cargo with static CRT, without cmake.
    #    ARM64 voice helper uses clang-cl.exe directly (beside LIBCLANG_PATH, no .cmd wrapper),
    #    and ggml version strings come from a force-included header in OUT_DIR.
    speech_build = read(REPO / "crates/keytao-speech/build.rs")
    assert '"keytao-voice-helper"' in build_ime
    assert 'clang-cl.exe' in build_ime
    assert 'keytao-voice.exe' in build_ime
    assert '+crt-static' in build_ime
    assert 'keytao-voice.exe' in build_arm64x
    assert 'ggml_version_defines.h' in speech_build
    assert '/clang:-march=armv8.2-a+dotprod' in speech_build
    assert 'is_like_clang_cl' in speech_build
    assert '.define("GGML_VERSION"' not in speech_build

    # 3. Ended before files are replaced or removed in all four NSIS scripts.
    assert '!define KEYTAO_VOICE_EXE "keytao-voice.exe"' in nsi
    assert 'taskkill.exe" /IM "${KEYTAO_VOICE_EXE}" /F' in running
    assert 'taskkill.exe" /IM ${KEYTAO_VOICE_EXE} /F' in hooks
    assert 'taskkill.exe" /IM ${KEYTAO_VOICE_EXE} /F' in upgrade
    assert 'taskkill.exe" /IM keytao-voice.exe /F' in replace

    # 4. Windows 7 payload explicitly excludes keytao-voice.exe.
    assert '/XF "${KEYTAO_VOICE_EXE}"' in hooks
    assert 'Delete "$R8\\${KEYTAO_VOICE_EXE}"' in hooks

    # 5. Present in verify-windows-bundle.ps1 (machine, GUI subsystem, static CRT, Win7 absence).
    assert 'Require-PeGuiSubsystem' in verify
    assert 'current\\keytao-voice.exe' in verify
    assert 'arm64x\\keytao-voice.exe' in verify
    assert 'Windows 7 $runtime payload must not include keytao-voice.exe' in verify
    assert 'x86 TSF payload must not include keytao-voice.exe' in verify

    # 6. Windows CI test package list includes voice crates.
    assert '-p keytao-voice -p keytao-voice-helper' in workflow

    print("PASS: Windows voice helper packaging, build, uninstall, and Win7 exclusion checks")


if __name__ == "__main__":
    main()
