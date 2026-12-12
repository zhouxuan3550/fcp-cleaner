#!/usr/bin/env python3
"""Post-process Sparkle appcast.xml after generate_appcast.

Fixes two recurring Sparkle + GitHub Releases footguns:
1. Preserves historical <enclosure url="..."> links from the previous live feed
   so generate_appcast --download-url-prefix does not rewrite older builds to
   the new release tag (which would 404).
2. Normalizes spaces in generated .delta filenames to dots (matching GitHub
   Releases asset name normalization), rewrites matching delta URLs in
   appcast.xml, and copies all new release assets (DMG + deltas) into an
   explicit upload manifest.
"""

from __future__ import annotations

import argparse
import pathlib
import re
import shutil
import sys
import urllib.parse
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ITEM_RE = re.compile(r"(<item\b[^>]*>.*?</item>)", re.S)
VERSION_RE = re.compile(r"<sparkle:version>(\d+)</sparkle:version>")
MAIN_ENCLOSURE_RE = re.compile(r'(<enclosure\b[^>]*\burl=")([^"]+)("[^>]*>)', re.S)
DELTAS_BLOCK_RE = re.compile(r"(<sparkle:deltas\b[^>]*>.*?</sparkle:deltas>)", re.S)


def extract_historical_urls(previous_xml: str) -> dict[str, tuple[str, dict[str, str]]]:
    """Return {build: (main_url, {delta_from: delta_url})} from previous appcast."""
    mapping: dict[str, tuple[str, dict[str, str]]] = {}
    for item in ITEM_RE.findall(previous_xml):
        ver_match = VERSION_RE.search(item)
        if not ver_match:
            continue
        build = ver_match.group(1)

        # Strip deltas block before finding the main enclosure.
        item_without_deltas = DELTAS_BLOCK_RE.sub("", item)
        enc_match = MAIN_ENCLOSURE_RE.search(item_without_deltas)
        main_url = enc_match.group(2) if enc_match else ""

        deltas: dict[str, str] = {}
        for block in DELTAS_BLOCK_RE.findall(item):
            for tag in re.findall(r"<enclosure\b[^>]*/?>", block):
                df = re.search(r'sparkle:deltaFrom="([^"]+)"', tag)
                u = re.search(r'url="([^"]+)"', tag)
                if df and u:
                    deltas[df.group(1)] = u.group(1)
        if main_url:
            mapping[build] = (main_url, deltas)
    return mapping


def normalize_delta_filename(name: str) -> str:
    decoded = urllib.parse.unquote(name)
    return re.sub(r"\s+", ".", decoded)


def rewrite_delta_urls_in_block(block: str, download_prefix: str | None) -> str:
    def repl(match: re.Match[str]) -> str:
        prefix, url, suffix = match.group(1), match.group(2), match.group(3)
        filename = url.rsplit("/", 1)[-1]
        normalized = normalize_delta_filename(filename)
        if download_prefix is not None:
            new_url = download_prefix.rstrip("/") + "/" + normalized
        else:
            base = url.rsplit("/", 1)[0]
            new_url = f"{base}/{normalized}"
        return f"{prefix}{new_url}{suffix}"

    return MAIN_ENCLOSURE_RE.sub(repl, block)


def fix_appcast(
    generated_path: pathlib.Path,
    previous_path: pathlib.Path | None,
    latest_build: str,
    download_prefix: str,
    updates_dir: pathlib.Path | None,
    assets_dir: pathlib.Path | None,
    dmg_path: pathlib.Path | None,
) -> list[pathlib.Path]:
    generated_xml = generated_path.read_text(encoding="utf-8")
    historical = (
        extract_historical_urls(previous_path.read_text(encoding="utf-8"))
        if previous_path and previous_path.is_file()
        else {}
    )

    def fix_item(match: re.Match[str]) -> str:
        item = match.group(1)
        ver_match = VERSION_RE.search(item)
        if not ver_match:
            return item
        build = ver_match.group(1)

        if build != latest_build and build in historical:
            old_main_url, old_deltas = historical[build]
            # Preserve historical main enclosure URL (leave deltas block intact for its own pass).
            deltas_blocks: list[str] = []

            def stash_delta(m: re.Match[str]) -> str:
                deltas_blocks.append(m.group(1))
                return f"__DELTAS_BLOCK_{len(deltas_blocks) - 1}__"

            stashed = DELTAS_BLOCK_RE.sub(stash_delta, item)
            stashed = MAIN_ENCLOSURE_RE.sub(
                lambda m: f"{m.group(1)}{old_main_url}{m.group(3)}",
                stashed,
                count=1,
            )
            for idx, block in enumerate(deltas_blocks):
                def restore_old_delta(tag_match: re.Match[str]) -> str:
                    tag = tag_match.group(0)
                    df = re.search(r'sparkle:deltaFrom="([^"]+)"', tag)
                    if df and df.group(1) in old_deltas:
                        return re.sub(r'url="[^"]+"', f'url="{old_deltas[df.group(1)]}"', tag, count=1)
                    return rewrite_delta_urls_in_block(tag, None)

                fixed_block = re.sub(r"<enclosure\b[^>]*/?>", restore_old_delta, block)
                stashed = stashed.replace(f"__DELTAS_BLOCK_{idx}__", fixed_block, 1)
            return stashed

        # Latest build: normalize spaces in delta URLs to dots matching GitHub Releases.
        return DELTAS_BLOCK_RE.sub(
            lambda m: rewrite_delta_urls_in_block(m.group(1), download_prefix),
            item,
        )

    fixed_xml = ITEM_RE.sub(fix_item, generated_xml)

    # Sanity-check XML well-formedness before writing back.
    ET.fromstring(fixed_xml)
    generated_path.write_text(fixed_xml, encoding="utf-8")

    # Collect & normalize release assets if requested.
    exported: list[pathlib.Path] = []
    if assets_dir is not None:
        if assets_dir.exists():
            shutil.rmtree(assets_dir)
        assets_dir.mkdir(parents=True, exist_ok=True)
        if dmg_path and dmg_path.is_file():
            dst = assets_dir / dmg_path.name
            shutil.copy2(dmg_path, dst)
            exported.append(dst)
        if updates_dir and updates_dir.is_dir():
            for delta in sorted(updates_dir.glob("*.delta")):
                # Only export deltas produced for the latest build.
                if latest_build not in delta.name:
                    continue
                norm_name = normalize_delta_filename(delta.name)
                dst = assets_dir / norm_name
                shutil.copy2(delta, dst)
                exported.append(dst)
    return exported


def main() -> int:
    parser = argparse.ArgumentParser(description="Fix Sparkle appcast URLs and normalize delta assets.")
    parser.add_argument("--appcast", required=True, type=pathlib.Path)
    parser.add_argument("--previous", type=pathlib.Path)
    parser.add_argument("--latest-build", required=True)
    parser.add_argument("--download-prefix", required=True)
    parser.add_argument("--updates-dir", type=pathlib.Path)
    parser.add_argument("--assets-dir", type=pathlib.Path)
    parser.add_argument("--dmg", type=pathlib.Path)
    parser.add_argument("--manifest", type=pathlib.Path)
    args = parser.parse_args()

    exported = fix_appcast(
        generated_path=args.appcast,
        previous_path=args.previous,
        latest_build=args.latest_build.lstrip("v"),
        download_prefix=args.download_prefix,
        updates_dir=args.updates_dir,
        assets_dir=args.assets_dir,
        dmg_path=args.dmg,
    )
    if args.manifest is not None:
        args.manifest.write_text(
            "\n".join(str(p) for p in exported) + ("\n" if exported else ""),
            encoding="utf-8",
        )
    print(f"appcast fixed (latest build {args.latest_build}); {len(exported)} release asset(s) staged")
    return 0


if __name__ == "__main__":
    sys.exit(main())
