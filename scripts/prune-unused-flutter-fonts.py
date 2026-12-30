#!/usr/bin/env python3
"""Remove unused bundled forui Inter font files from a built flutter_assets directory.

KeyTao uses system UI fonts on macOS (.AppleSystemUIFont), iOS (CupertinoSystemText),
and Windows (Microsoft YaHei UI), and never uses italic styles (FontStyle.italic)
anywhere in the app. Pass --keep-regular on Linux and Android where regular Inter is
used as FTypeface.defaultFontFamily.
"""

import json
import pathlib
import sys

INTER_REGULAR = "packages/forui/assets/fonts/inter/Inter.ttf"
INTER_ITALIC = "packages/forui/assets/fonts/inter/Inter-Italic.ttf"


def prune(assets_dir: pathlib.Path, keep_regular: bool) -> int:
    if not assets_dir.is_dir():
        return 0
    targets = {INTER_ITALIC}
    if not keep_regular:
        targets.add(INTER_REGULAR)

    removed_bytes = 0
    for rel in sorted(targets):
        path = assets_dir / rel
        if path.is_file() and not path.is_symlink():
            removed_bytes += path.stat().st_size
            path.unlink()

    manifest_path = assets_dir / "FontManifest.json"
    if manifest_path.is_file() and not manifest_path.is_symlink():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        updated = []
        for family in manifest:
            fonts = [
                entry
                for entry in family.get("fonts", [])
                if entry.get("asset") not in targets
            ]
            if fonts:
                updated.append({**family, "fonts": fonts})
        manifest_path.write_text(
            json.dumps(updated, separators=(",", ":")),
            encoding="utf-8",
        )
    return removed_bytes


def main(argv: list[str]) -> int:
    keep_regular = False
    args = []
    for arg in argv[1:]:
        if arg == "--keep-regular":
            keep_regular = True
        elif arg.startswith("-"):
            print(f"Usage: {argv[0]} [--keep-regular] <flutter_assets_dir>", file=sys.stderr)
            return 2
        else:
            args.append(arg)
    if len(args) != 1:
        print(f"Usage: {argv[0]} [--keep-regular] <flutter_assets_dir>", file=sys.stderr)
        return 2
    removed = prune(pathlib.Path(args[0]), keep_regular)
    if removed:
        print(f"Pruned unused forui Inter fonts ({removed} bytes) in {args[0]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
