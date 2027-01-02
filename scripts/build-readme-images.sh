#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RAW_DIR="${README_SHOTS_DIR:-$ROOT/target/readme-shots}"
SHOWCASE_DIR="$ROOT/docs/images/showcase"
DEMO_DIR="$ROOT/docs/images/demo"

for cmd in flutter cwebp magick ffmpeg; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required tool: $cmd" >&2
    exit 1
  fi
done

mkdir -p "$RAW_DIR" "$SHOWCASE_DIR" "$DEMO_DIR"

echo "==> Running Flutter screenshot & animation generator"
(
  cd "$ROOT/flutter_app"
  SCREENSHOTS=1 README_SHOTS_DIR="$RAW_DIR" \
    timeout 300 flutter test --concurrency=2 test/screenshots/readme_showcase_test.dart
)

encode_webp() {
  local src="$1"
  local dst="$2"
  local max_bytes=409600 # 400 KB cap per still
  # Prefer true-RGB near-lossless WebP so dark gradients stay band-free; fall
  # back to -q 95 -sharp_yuv only when a dense retina page exceeds 400 KB.
  cwebp -quiet -near_lossless 60 -q 100 -m 6 "$src" -o "$dst"
  if [ "$(wc -c < "$dst")" -le "$max_bytes" ]; then
    return
  fi
  cwebp -quiet -near_lossless 20 -q 100 -m 6 "$src" -o "$dst"
  if [ "$(wc -c < "$dst")" -le "$max_bytes" ]; then
    return
  fi
  cwebp -quiet -q 95 -sharp_yuv -alpha_q 100 -m 6 "$src" -o "$dst"
}

echo "==> Converting stills to WebP"
STILLS=(
  desktop
  phone
  keyboard
  candidate
  skin
  editor-desktop
  editor-candidate
  editor-phone
  layout-editor
  library
  learning
  ai
)
for name in "${STILLS[@]}"; do
  for mode in light dark; do
    src="$RAW_DIR/stills/${name}-${mode}.png"
    dst="$SHOWCASE_DIR/${name}-${mode}.webp"
    if [ -f "$src" ]; then
      encode_webp "$src" "$dst"
    fi
  done
done

echo "==> Converting Hero artwork to JPEG"
for hero in showcase showcase-dark; do
  src="$RAW_DIR/hero/${hero}.png"
  dst="$ROOT/docs/images/${hero}.jpg"
  if [ -f "$src" ]; then
    magick "$src" -quality 92 -sampling-factor 4:4:4 -strip "$dst"
  fi
done

echo "==> Encoding animations to GIF and poster WebP"
DEMOS=(press-effects theme-editing ai learning)
FPS=25
for name in "${DEMOS[@]}"; do
  frame_dir="$RAW_DIR/demo/${name}"
  if [ ! -d "$frame_dir" ]; then
    continue
  fi
  first_frame="$frame_dir/frame_0000.png"
  # Scale wide recordings (980px) down to <= 760px wide while keeping native 720px demos crisp.
  scale_filter=""
  if [ "$name" = "theme-editing" ] || [ "$name" = "learning" ]; then
    scale_filter="scale=760:-2:flags=lanczos,"
    if [ -f "$first_frame" ]; then
      scaled_poster="$RAW_DIR/demo/${name}-poster.png"
      magick "$first_frame" -resize 760x "$scaled_poster"
      encode_webp "$scaled_poster" "$DEMO_DIR/${name}.webp"
      rm -f "$scaled_poster"
    fi
  else
    poster="$first_frame"
    # The first frame shows no effect yet; take one in the middle of the third theme.
    [ "$name" = "press-effects" ] && poster="$frame_dir/frame_0118.png"
    if [ -f "$poster" ]; then
      encode_webp "$poster" "$DEMO_DIR/${name}.webp"
    fi
  fi
  palette="$RAW_DIR/demo/${name}-palette.png"
  out_gif="$DEMO_DIR/${name}.gif"
  max_colors=256
  dither="sierra2_4a"
  if [ "$name" = "theme-editing" ] || [ "$name" = "learning" ]; then
    max_colors=192
    dither="bayer:bayer_scale=3"
  elif [ "$name" = "press-effects" ]; then
    dither="bayer:bayer_scale=4"
  fi
  ffmpeg -v error -y -framerate "$FPS" -i "$frame_dir/frame_%04d.png" \
    -vf "${scale_filter}palettegen=max_colors=${max_colors}:stats_mode=diff" \
    "$palette"
  ffmpeg -v error -y -framerate "$FPS" -i "$frame_dir/frame_%04d.png" -i "$palette" \
    -lavfi "${scale_filter}paletteuse=dither=${dither}:diff_mode=rectangle" \
    -loop 0 "$out_gif"
  rm -f "$palette"
done

echo "==> Cleaning temporary raw frames"
rm -rf "$RAW_DIR"

echo "==> Output sizes"
ls -lh "$ROOT/docs/images/showcase.jpg" "$ROOT/docs/images/showcase-dark.jpg" \
  "$SHOWCASE_DIR"/*.webp "$DEMO_DIR"/*.gif "$DEMO_DIR"/*.webp 2>/dev/null || true
