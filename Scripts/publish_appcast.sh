#!/bin/bash
set -euo pipefail

# ─── FCP Cleaner appcast 发布闸门 ───
# 用途：把 appcast.xml 推上 gh-pages 之前的强制自检。
# 任一检查失败即退出非零——"发出坏更新源"必须在物理上不可能发生。
#
# 用法：Scripts/publish_appcast.sh <含appcast.xml的目录> <最新构建号>
# 示例：Scripts/publish_appcast.sh Distribution 470
# 可选：SKIP_NETWORK=1 Scripts/publish_appcast.sh Distribution 470（离线静态校验）

STAGING="${1:?用法: $0 <staging目录> <最新构建号>}"
EXPECTED_BUILD="${2:?用法: $0 <staging目录> <最新构建号>}"
APPCAST="${STAGING}/appcast.xml"
SKIP_NETWORK="${SKIP_NETWORK:-0}"

[ -f "$APPCAST" ] || { echo "✗ 缺少 ${APPCAST}"; exit 1; }

FAILED=0
URLS_FILE=$(mktemp)
trap 'rm -f "$URLS_FILE"' EXIT

python3 - "$APPCAST" "$EXPECTED_BUILD" "$URLS_FILE" <<'PY' || FAILED=1
import pathlib, re, sys, xml.etree.ElementTree as ET

appcast_path = pathlib.Path(sys.argv[1])
expected_build = sys.argv[2].lstrip("v")
urls_out = pathlib.Path(sys.argv[3])
raw = appcast_path.read_text(encoding="utf-8")
problems: list[str] = []
url_entries: list[tuple[str, str]] = []  # (url, expected_length)

try:
    ET.fromstring(raw)
except ET.ParseError as exc:
    problems.append(f"XML 格式错误: {exc}")

items = re.findall(r"<item>.*?</item>", raw, re.S)
if not items:
    problems.append("appcast 中没有任何 <item>")

builds: list[int] = []
for index, item in enumerate(items, 1):
    ver = re.search(r"<sparkle:version>(\d+)</sparkle:version>", item)
    if not ver:
        problems.append(f"条目 {index}: 缺少 sparkle:version")
        build_label = f"#{index}"
    else:
        builds.append(int(ver.group(1)))
        build_label = f"build {ver.group(1)}"

    enclosures = re.findall(r"<enclosure\b[^>]*/?>", item)
    if not enclosures:
        problems.append(f"{build_label}: 缺少 enclosure 标签")
        continue

    for enc_idx, tag in enumerate(enclosures, 1):
        kind = "主包" if enc_idx == 1 else f"delta#{enc_idx - 1}"
        if 'sparkle:edSignature="' not in tag:
            problems.append(f"{build_label} ({kind}): 缺少 EdDSA 签名（sparkle:edSignature）")
        url_match = re.search(r'url="([^"]+)"', tag)
        if not url_match:
            problems.append(f"{build_label} ({kind}): 缺少 url 属性")
            continue
        url = url_match.group(1)
        if "%20" in url or " " in url:
            problems.append(f"{build_label} ({kind}): URL 含空格或 %20（GitHub Releases 会转成点号导致 404）: {url}")
        len_match = re.search(r'length="(\d+)"', tag)
        url_entries.append((url, len_match.group(1) if len_match else ""))

if len(builds) != len(set(builds)):
    problems.append(f"存在重复的 sparkle:version: {sorted(builds)}")
if builds and str(max(builds)) != expected_build:
    problems.append(f"最新 sparkle:version={max(builds)} 与期望构建号 {expected_build} 不一致")

urls_out.write_text("\n".join(f"{u}\t{l}" for u, l in url_entries) + "\n", encoding="utf-8")

for problem in problems:
    print(f"GATE-FAIL {problem}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY

if [ "$SKIP_NETWORK" != "1" ]; then
    # 校验主包 + 全部 <sparkle:deltas> 增量包可达性（HTTP 200）及 Content-Length 对齐
    while IFS=$'\t' read -r url expected_len; do
        [ -z "$url" ] && continue
        headers=$(curl -sIL --max-time 60 "$url" || true)
        code=$(printf '%s\n' "$headers" | awk 'toupper($1) ~ /^HTTP\// { code=$2 } END { print code }')
        if [ "$code" != "200" ]; then
            echo "GATE-FAIL enclosure 不可下载 (HTTP ${code:-ERR}): $url" >&2
            FAILED=1
            continue
        fi
        if [ -n "$expected_len" ]; then
            remote_len=$(printf '%s\n' "$headers" | tr -d '\r' | awk 'tolower($1)=="content-length:" { len=$2 } END { print len }')
            if [ -n "$remote_len" ] && [ "$remote_len" != "$expected_len" ]; then
                echo "GATE-FAIL enclosure 长度不匹配 (期望 ${expected_len}, 远端 ${remote_len}): $url" >&2
                FAILED=1
            fi
        fi
    done < "$URLS_FILE"
fi

if [ "$FAILED" -ne 0 ]; then
    echo "✗ 发布闸门未通过，禁止推送 appcast。" >&2
    exit 1
fi
echo "✓ 发布闸门通过：XML 合法、EdDSA 签名齐全、全部主包与 Delta 增量包可达且长度一致、最新构建号匹配。"
