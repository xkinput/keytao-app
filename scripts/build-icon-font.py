#!/usr/bin/env python3
# Requires @tabler/icons-webfont 3.55.0 and fonttools.

import argparse
from copy import deepcopy
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

from fontTools.subset import Subsetter
from fontTools.ttLib import TTFont


def mirrored(font, glyph: str) -> str:
    """Adds the glyph flipped left to right and returns its name."""
    name = f"{glyph}.mirrored"
    outline = deepcopy(font["glyf"][glyph])
    advance, _ = font["hmtx"][glyph]
    outline.coordinates.scale((-1, 1))
    outline.coordinates.translate((advance, 0))
    outline.recalcBounds(font["glyf"])
    font["glyf"][name] = outline
    font["hmtx"][name] = (advance, outline.xMin)
    return name


def parse_manifest(path: Path, parser: argparse.ArgumentParser):
    """`name`, `name=U+XXXX` (moved there) or `~name=U+XXXX` (moved and flipped)."""
    plain = []
    remaps = {}
    for token in path.read_text().split():
        if "=" in token:
            name, target = token.split("=", 1)
            codepoint = int(target.removeprefix("U+").removeprefix("u+"), 16)
            if codepoint in remaps:
                parser.error(f"U+{codepoint:X} collision: {remaps[codepoint]} and {name}")
            remaps[codepoint] = name
        else:
            plain.append(token)
    return plain, remaps


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("package", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()

    plain, remaps = parse_manifest(Path(__file__).with_name("icon-glyphs.txt"), parser)
    all_names = list(dict.fromkeys([*plain, *(name.lstrip("~") for name in remaps.values())]))
    dist = args.package / "dist"
    used = {}
    name_to_source = {}
    bearing_offsets = {}
    with TemporaryDirectory() as temp:
        subsets = []
        for suffix in ("", "-filled"):
            stem = f"tabler-icons{suffix}"
            css = (dist / f"{stem}.css").read_text()
            codepoints = {
                name + suffix: int(value, 16)
                for name, value in re.findall(
                    r'\.ti-([\w-]+):before\s*\{\s*content:\s*"\\([0-9a-fA-F]+)"', css
                )
            }
            selected = []
            for name in all_names:
                if name.endswith("-filled") != bool(suffix):
                    continue
                if name not in codepoints:
                    parser.error(f"missing Tabler icon: {name}")
                codepoint = codepoints[name]
                if codepoint in used:
                    parser.error(f"U+{codepoint:X} collision: {used[codepoint]} and {name}")
                used[codepoint] = name
                name_to_source[name] = codepoint
                selected.append(f"{codepoint:X}")
            if not selected:
                continue
            upstream = dist / "fonts" / f"{stem}.ttf"
            with TTFont(upstream) as source:
                cmap = source.getBestCmap()
                for value in selected:
                    codepoint = int(value, 16)
                    glyph = cmap[codepoint]
                    bearing_offsets[codepoint] = source["hmtx"][glyph][1] - source["glyf"][glyph].xMin
            subset = Path(temp) / f"{stem}.ttf"
            subprocess.run([
                Path(sys.executable).with_name("pyftsubset"),
                upstream,
                f"--output-file={subset}",
                "--drop-tables+=GSUB",
                "--no-recalc-timestamp",
                "--unicodes=" + ",".join(selected),
            ], check=True)
            subsets.append(subset)

        merged = Path(temp) / "merged.ttf"
        subprocess.run([
            Path(sys.executable).with_name("pyftmerge"),
            f"--output-file={merged}", *subsets,
        ], check=True)
        with TTFont(merged, recalcTimestamp=False) as font, TTFont(subsets[0]) as source:
            if set(font.getBestCmap()) != used.keys():
                parser.error("font cmap does not match the manifest")
            # Remove the second input's unencoded .notdef glyph.
            subsetter = Subsetter()
            subsetter.populate(unicodes=used)
            subsetter.subset(font)
            # Subsetting recalculates glyph bounds while retaining the old bearings.
            best_cmap = dict(font.getBestCmap())
            for codepoint, glyph in best_cmap.items():
                advance, _ = font["hmtx"][glyph]
                font["hmtx"][glyph] = (advance, font["glyf"][glyph].xMin + bearing_offsets[codepoint])
            # Remap aliased glyphs onto their exact Unicode characters while
            # keeping only explicitly requested PUA codepoints.
            if remaps:
                sources = {
                    target: name_to_source[name.lstrip("~")]
                    for target, name in remaps.items()
                }
                taken = {name_to_source[name] for name in plain} & set(remaps)
                if taken:
                    parser.error(f"remap hides icons: {sorted(map(hex, taken))}")
                glyphs = {
                    target: mirrored(font, best_cmap[sources[target]])
                    if name.startswith("~")
                    else best_cmap[sources[target]]
                    for target, name in remaps.items()
                }
                remap_only = set(sources.values()) - {name_to_source[name] for name in plain}
                for table in font["cmap"].tables:
                    if not table.isUnicode():
                        continue
                    for src_cp in remap_only:
                        table.cmap.pop(src_cp, None)
                    table.cmap.update(glyphs)
                expected = {name_to_source[name] for name in plain} | set(remaps)
                if set(font.getBestCmap()) != expected:
                    parser.error("remapped font cmap does not match the manifest")
            font["head"].created = source["head"].created
            font["head"].modified = source["head"].modified
            for record in font["name"].names:
                if record.nameID in {1, 3, 4, 6, 16}:
                    record.string = "KeyTaoIcons"
            font.save(args.output)


if __name__ == "__main__":
    main()
