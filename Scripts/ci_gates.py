#!/usr/bin/env python3
"""Static architecture & quality gates for FCP Cleaner (local + GitHub Actions CI)."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
MAX_SOURCE_LINES = 800


def check_file_sizes() -> list[str]:
    problems: list[str] = []
    for swift_file in sorted((ROOT / "Sources").rglob("*.swift")):
        lines = len(swift_file.read_text(encoding="utf-8").splitlines())
        if lines > MAX_SOURCE_LINES:
            rel = swift_file.relative_to(ROOT)
            problems.append(f"[size] {rel}: {lines} lines (> {MAX_SOURCE_LINES})")
    return problems


def check_forbidden_patterns() -> list[str]:
    problems: list[str] = []
    checks = [
        ("force-try/cast", re.compile(r"\btry!|\bas!")),
        ("nslock-regression", re.compile(r"\bNSLock\s*\(")),
        ("sync-pipe-drain", re.compile(r"DispatchQueue\.global\([^)]*\)\.sync\s*\{[^}]*readDataToEndOfFile", re.S)),
    ]
    for swift_file in sorted((ROOT / "Sources").rglob("*.swift")):
        rel = swift_file.relative_to(ROOT)
        text = swift_file.read_text(encoding="utf-8")
        for name, rx in checks:
            if rx.search(text):
                problems.append(f"[anti-pattern:{name}] matched in {rel}")
    return problems


def check_agents_md_sync() -> list[str]:
    problems: list[str] = []
    targets = [
        (ROOT / "Sources/FCPLibraryCleanerCore", ROOT / "Sources/FCPLibraryCleanerCore/AGENTS.md"),
        (ROOT / "Sources/FCPLibraryCleanerApp", ROOT / "Sources/FCPLibraryCleanerApp/AGENTS.md"),
        (ROOT / "Tests/FCPLibraryCleanerAppTests", ROOT / "Tests/FCPLibraryCleanerAppTests/AGENTS.md"),
    ]
    for directory, agents_md in targets:
        if not agents_md.is_file():
            problems.append(f"[docs] missing {agents_md.relative_to(ROOT)}")
            continue
        doc = agents_md.read_text(encoding="utf-8")
        actual = {p.name for p in directory.glob("*.swift")}
        mentioned = set(re.findall(r"\b([A-Za-z0-9_+.-]+\.swift)\b", doc))

        missing = sorted(actual - mentioned)
        stale = sorted(mentioned - actual)
        rel_doc = agents_md.relative_to(ROOT)
        for name in missing:
            problems.append(f"[docs] {rel_doc} missing entry for {name}")
        for name in stale:
            problems.append(f"[docs] {rel_doc} has stale entry {name}")
    return problems


def check_version_consistency() -> list[str]:
    problems: list[str] = []
    project_yml = (ROOT / "project.yml").read_text(encoding="utf-8")
    agents_root = (ROOT / "AGENTS.md").read_text(encoding="utf-8")

    versions = set(re.findall(r'MARKETING_VERSION:\s*"([^"]+)"', project_yml))
    if len(versions) != 1:
        problems.append(f"[version] project.yml has inconsistent MARKETING_VERSION values: {sorted(versions)}")
        return problems
    version = next(iter(versions))
    if f"当前版本 {version}" not in agents_root:
        problems.append(f"[version] AGENTS.md does not match project.yml MARKETING_VERSION={version}")
    return problems


def check_l10n() -> list[str]:
    script = ROOT / "Scripts/l10n_tool.py"
    if not script.is_file():
        return []
    r = subprocess.run([sys.executable, str(script), "check"], cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        detail = (r.stdout + "\n" + r.stderr).strip()
        return [f"[l10n] check failed:\n{detail}"]
    return []


def check_scripts_syntax() -> list[str]:
    problems: list[str] = []
    for sh in [ROOT / "release.sh", ROOT / "publish.sh", *sorted((ROOT / "Scripts").glob("*.sh"))]:
        r = subprocess.run(["bash", "-n", str(sh)], cwd=ROOT, capture_output=True, text=True)
        if r.returncode != 0:
            problems.append(f"[bash] syntax error in {sh.relative_to(ROOT)}: {r.stderr.strip()}")
    for py in sorted((ROOT / "Scripts").glob("*.py")):
        r = subprocess.run([sys.executable, "-m", "py_compile", str(py)], cwd=ROOT, capture_output=True, text=True)
        if r.returncode != 0:
            problems.append(f"[python] syntax error in {py.relative_to(ROOT)}: {r.stderr.strip()}")
    return problems


def main() -> int:
    all_problems: list[str] = []
    for fn in (
        check_file_sizes,
        check_forbidden_patterns,
        check_agents_md_sync,
        check_version_consistency,
        check_l10n,
        check_scripts_syntax,
    ):
        all_problems.extend(fn())

    if all_problems:
        print("✗ CI quality gates failed:", file=sys.stderr)
        for p in all_problems:
            print(f"  - {p}", file=sys.stderr)
        return 1

    print("✓ All CI quality gates passed (size <=800, anti-patterns, AGENTS.md sync, version, l10n, script syntax).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
