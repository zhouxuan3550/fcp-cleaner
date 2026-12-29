#!/bin/bash
set -euo pipefail

# ─── FCP Cleaner GitHub 发布脚本 ───
# 将 DMG 与全部 Sparkle BinaryDelta 发布到 GitHub Releases，
# 经 publish_appcast.sh 闸门验证 HTTP 200 后，再将 appcast.xml 推送到 gh-pages。
#
# 前置条件:
#   1. 已运行 ./release.sh <VERSION> <BUILD> 完成构建
#   2. gh CLI 已登录
#
# 用法: ./publish.sh <VERSION> <BUILD>
# 例如: ./publish.sh 4.7.0 470

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="FCP Cleaner"
REPO_NAME="fcp-cleaner"
GITHUB_USER="zhouxuan3550"
REMOTE_URL="https://github.com/${GITHUB_USER}/${REPO_NAME}.git"
FEED_URL="https://${GITHUB_USER}.github.io/${REPO_NAME}/appcast.xml"

VERSION="${1:?用法: ./publish.sh <版本号> <构建号>  例如 4.7.0 470}"
BUILD="${2:?用法: ./publish.sh <版本号> <构建号>  例如 4.7.0 470}"
DMG_NAME="FCP-Cleaner-${VERSION}-universal.dmg"
DMG_PATH="Distribution/${DMG_NAME}"
ASSETS_DIR="Distribution/release-assets"

if [ ! -f "$DMG_PATH" ]; then
    echo "✗ 找不到 DMG: ${DMG_PATH}"
    echo "  请先运行: ./release.sh ${VERSION} ${BUILD}"
    exit 1
fi

UPLOAD_FILES=("$DMG_PATH")
if [ -d "$ASSETS_DIR" ]; then
    for delta in "$ASSETS_DIR"/*.delta; do
        [ -f "$delta" ] && UPLOAD_FILES+=("$delta")
    done
fi

echo "═══════════════════════════════════════════════"
echo "  FCP Cleaner 发布"
echo "  版本: ${VERSION} (${BUILD})"
echo "  资产: ${#UPLOAD_FILES[@]} 个文件（含 DMG 与 Delta）"
echo "═══════════════════════════════════════════════"

# ─── 1. 检查 gh CLI ───
echo ""
echo "▶ [1/6] 检查 GitHub CLI..."
if ! command -v gh &>/dev/null; then
    echo "  ✗ 需要安装 gh CLI: brew install gh"
    exit 1
fi
gh auth status >/dev/null 2>&1 || { echo "  ✗ gh 未登录"; exit 1; }
echo "  ✓ gh CLI 就绪"

# ─── 2. 确保远程仓库存在 ───
echo ""
echo "▶ [2/6] 检查远程仓库..."
if ! gh repo view "${GITHUB_USER}/${REPO_NAME}" &>/dev/null; then
    echo "  创建仓库 ${GITHUB_USER}/${REPO_NAME}..."
    gh repo create "${GITHUB_USER}/${REPO_NAME}" \
        --public \
        --description "FCP Cleaner - 安全清理 Final Cut Pro 渲染/代理/优化媒体" \
        --homepage "https://${GITHUB_USER}.github.io/${REPO_NAME}"
    echo "  ✓ 仓库已创建"
else
    echo "  ✓ 仓库已存在"
fi

if ! git remote get-url origin &>/dev/null; then
    git remote add origin "$REMOTE_URL"
    echo "  ✓ remote origin 已添加"
fi

# ─── 3. 推送源码 ───
echo ""
echo "▶ [3/6] 推送源码到 GitHub..."
git push -u origin main
echo "  ✓ 源码已同步"

# ─── 4. 发布 DMG 与全部 Delta 到 GitHub Releases ───
echo ""
echo "▶ [4/6] 发布 DMG 与 Delta 到 GitHub Releases..."
TAG="v${VERSION}"

if gh release view "$TAG" &>/dev/null; then
    echo "  Release ${TAG} 已存在，更新资产..."
    gh release upload "$TAG" "${UPLOAD_FILES[@]}" --clobber
else
    echo "  创建 Release ${TAG}..."
    gh release create "$TAG" \
        --title "FCP Cleaner ${VERSION}" \
        --notes "FCP Cleaner ${VERSION} (Build ${BUILD})

- universal2 构建 (arm64 + x86_64)
- 最低系统要求: macOS 15.0（Workflow Extension 最低 macOS 15.6）
- 打开 DMG 后将应用拖入 Applications 文件夹安装" \
        "${UPLOAD_FILES[@]}"
fi
echo "  ✓ 全部资产已发布"

DMG_URL=$(gh release view "$TAG" --json assets -q ".assets[] | select(.name==\"${DMG_NAME}\") | .url")
echo "  下载链接: ${DMG_URL}"

# ─── 5. 强制执行 Appcast 发布闸门（验证全部主包 + Delta 均返回 HTTP 200） ───
echo ""
echo "▶ [5/6] 执行 Appcast 发布闸门..."
APPCAST_PATH="Distribution/appcast.xml"
if [ ! -f "$APPCAST_PATH" ]; then
    echo "  ✗ 缺少 ${APPCAST_PATH}，拒绝跳过更新源发布"
    exit 1
fi

REMOTE_APPCAST=$(mktemp)
if curl --fail --silent --show-error --location "${FEED_URL}" -o "${REMOTE_APPCAST}"; then
    LOCAL_ITEMS=$(grep -c '<item>' "${APPCAST_PATH}" || true)
    REMOTE_ITEMS=$(grep -c '<item>' "${REMOTE_APPCAST}" || true)
    if [ "${LOCAL_ITEMS}" -lt "${REMOTE_ITEMS}" ]; then
        echo "  ✗ 本地 appcast 条目少于线上版本，拒绝覆盖 (${LOCAL_ITEMS} < ${REMOTE_ITEMS})"
        rm -f "${REMOTE_APPCAST}"
        exit 1
    fi
fi
rm -f "${REMOTE_APPCAST}"

Scripts/publish_appcast.sh Distribution "${BUILD}"

# ─── 6. 推送 appcast.xml 到最新远端 gh-pages ───
echo ""
echo "▶ [6/6] 更新 GitHub Pages (appcast.xml)..."
PAGES_DIR=$(mktemp -d)
trap 'git worktree remove "$PAGES_DIR" --force >/dev/null 2>&1 || true; rm -rf "$PAGES_DIR"' EXIT

if git ls-remote --heads origin gh-pages | grep -q gh-pages; then
    git fetch origin gh-pages
    git worktree add --detach "$PAGES_DIR" origin/gh-pages
else
    git worktree add --orphan -b gh-pages "$PAGES_DIR"
    rm -rf "${PAGES_DIR:?}"/*
    rm -rf "${PAGES_DIR}"/.[!.]*
fi

cp "$APPCAST_PATH" "${PAGES_DIR}/appcast.xml"

# 仅在首次发布时创建占位页，保留 gh-pages 上维护的项目主页。
if [ ! -f "${PAGES_DIR}/index.html" ]; then
cat > "${PAGES_DIR}/index.html" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="zh">
<head>
<meta charset="utf-8">
<title>FCP Cleaner Updates</title>
<style>
body { font-family: -apple-system, system-ui, sans-serif; max-width: 600px; margin: 80px auto; padding: 0 20px; color: #333; }
h1 { font-size: 1.5em; }
a { color: #0066cc; }
</style>
</head>
<body>
<h1>FCP Cleaner</h1>
<p>安全清理 Final Cut Pro 渲染文件、代理媒体和优化媒体。</p>
<p><a href="appcast.xml">Sparkle Appcast</a></p>
</body>
</html>
HTMLEOF
fi

(
    cd "$PAGES_DIR"
    git add -A
    git commit -m "Update appcast for v${VERSION} (${BUILD})" --allow-empty
    git push origin HEAD:gh-pages
)

echo "  ✓ appcast.xml 已推送到 gh-pages"

echo ""
echo "═══════════════════════════════════════════════"
echo "  ✓ 发布完成!"
echo ""
echo "  DMG:      ${DMG_URL}"
echo "  Appcast:  ${FEED_URL}"
echo "  Release:  https://github.com/${GITHUB_USER}/${REPO_NAME}/releases/tag/v${VERSION}"
echo "═══════════════════════════════════════════════"
