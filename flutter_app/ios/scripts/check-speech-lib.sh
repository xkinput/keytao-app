#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "${SRCROOT:?}/../.." && pwd)"
case "${PLATFORM_NAME:?}" in
    iphoneos)
        runtime="iphoneos-arm64"
        rust_target="aarch64-apple-ios"
        ;;
    iphonesimulator)
        case " ${ARCHS:?} " in
            *" arm64 "*)
                runtime="iphonesimulator-arm64"
                rust_target="aarch64-apple-ios-sim"
                ;;
            *" x86_64 "*)
                runtime="iphonesimulator-x86_64"
                rust_target="x86_64-apple-ios"
                ;;
            *)
                echo "error: Unsupported iOS simulator architectures: $ARCHS" >&2
                exit 1
                ;;
        esac
        ;;
    *)
        echo "error: Unsupported iOS platform: $PLATFORM_NAME" >&2
        exit 1
        ;;
esac

speech_lib="$REPO_DIR/target/keytao-ios-speech/$runtime/lib/libkeytao_speech.a"
speech_header="$REPO_DIR/crates/keytao-speech/include/keytao_speech.h"
if [ ! -f "$speech_lib" ]; then
    echo "error: Missing iOS speech library $speech_lib. Build it first with: scripts/build-ios-speech.sh --target $rust_target" >&2
    exit 1
fi
if [ ! -f "$speech_header" ]; then
    echo "error: Missing iOS speech header $speech_header." >&2
    exit 1
fi
