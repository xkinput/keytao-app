#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/flutter_app"
FIXTURES_DIR="$APP_DIR/test/fixtures"
LOGO_PATH="$APP_DIR/assets/logo.png"

cd "$APP_DIR"

OUT_FILE="${PERF_OUT_PATH:-/private/tmp/keytao-perf-profile-out.txt}"
rm -f "$OUT_FILE"

NO_BUILD=0
EXTRA_ARGS=()
for arg in "$@"; do
  if [ "$arg" = "--no-build" ]; then
    NO_BUILD=1
  else
    EXTRA_ARGS+=("$arg")
  fi
done

if [ "$NO_BUILD" -eq 0 ]; then
  # Build the macOS profile app with the isolated mock-core benchmark entry point.
  # Never touches ~/Library, owner data, or any running KeyTao instance.
  timeout --foreground -k 10 900 flutter build macos --profile \
    -t integration_test/perf_profile_app.dart \
    --dart-define="PERF_FIXTURES_DIR=$FIXTURES_DIR" \
    --dart-define="PERF_LOGO_PATH=$LOGO_PATH" \
    --dart-define="PERF_OUT_PATH=$OUT_FILE" < /dev/null
fi

APP_BIN="$APP_DIR/build/macos/Build/Products/Profile/KeyTao.app/Contents/MacOS/KeyTao"
if [ ! -x "$APP_BIN" ]; then
  APP_BIN="$(find "$APP_DIR/build/macos/Build/Products/Profile" -maxdepth 4 -type f -perm +111 -path '*.app/Contents/MacOS/*' | head -n 1)"
fi

if [ -z "$APP_BIN" ] || [ ! -x "$APP_BIN" ]; then
  echo "Failed to locate built profile macOS binary." >&2
  exit 1
fi

TEMP_ROOT="$(mktemp -d /private/tmp/keytao-perf-root.XXXXXX)"
trap 'rm -rf "$TEMP_ROOT"' EXIT
if [ -d "$ROOT/crates/keytao-theme/backgrounds" ]; then
  ln -s "$ROOT/crates/keytao-theme/backgrounds" "$TEMP_ROOT/theme-backgrounds"
fi

timeout --foreground -k 10 240 "$APP_BIN" \
  -ApplePersistenceIgnoreState YES \
  "--out=$OUT_FILE" \
  "--user-root=$TEMP_ROOT" \
  "${EXTRA_ARGS[@]}" < /dev/null || true
if [ -f "$OUT_FILE" ]; then
  cat "$OUT_FILE"
fi
