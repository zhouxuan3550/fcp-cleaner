#!/bin/bash
set -euo pipefail

# ─── FCP Cleaner Release Build Script ───
# Usage: ./release.sh <VERSION> <BUILD>
# Example: ./release.sh 4.7.0 470
#
# Optional signing & notarization environment variables (P5-7.1):
#   DEVELOPER_ID_APP="Developer ID Application: Name (TEAMID)"
#   NOTARY_PROFILE="fcp-cleaner-notary"   # created via `xcrun notarytool store-credentials`
# When omitted, falls back to local ad-hoc signing for review builds.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

APP_NAME="FCP Cleaner"
BUNDLE_ID="com.fcpcleaner.app"
EXECUTABLE="FCP-Cleaner"
REPO_NAME="fcp-cleaner"
FEED_URL="https://zhouxuan3550.github.io/${REPO_NAME}/appcast.xml"
VERSION="${1:?用法: ./release.sh <版本号> <构建号>  例如 4.7.0 470}"
BUILD="${2:?用法: ./release.sh <版本号> <构建号>  例如 4.7.0 470}"
DMG_NAME="FCP-Cleaner-${VERSION}-universal.dmg"
STAGING_DIR="Distribution/dmg-staging-$(date +%Y%m%d)-v${BUILD}"
DERIVED_DATA="build/XcodeRelease"
PRODUCT_APP="${DERIVED_DATA}/Build/Products/Release/${APP_NAME}.app"
PRODUCT_CLI="${DERIVED_DATA}/Build/Products/Release/fcp-library-scanner"
RELEASE_APP="build/release-product/${APP_NAME}.app"
DEVELOPER_ID_APP="${DEVELOPER_ID_APP:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

if [ -d "/Library/Developer/SDKs/WorkflowExtensionSDK.sdk" ]; then
    WORKFLOW_EXTENSION_SDK_PATH="/Library/Developer/SDKs/WorkflowExtensionSDK.sdk"
elif [ -d "${HOME}/Library/Developer/SDKs/WorkflowExtensionSDK.sdk" ]; then
    WORKFLOW_EXTENSION_SDK_PATH="${HOME}/Library/Developer/SDKs/WorkflowExtensionSDK.sdk"
else
    echo "✗ 未安装 Apple Workflow Extension SDK"
    echo "  下载地址: https://developer.apple.com/download/all/?q=WorkflowExtensions"
    exit 1
fi

echo "═══════════════════════════════════════════════"
echo "  FCP Cleaner Release Build"
echo "  Version: ${VERSION}  Build: ${BUILD}"
if [ -n "${DEVELOPER_ID_APP}" ]; then
    echo "  Signing: Developer ID + Hardened Runtime"
else
    echo "  Signing: Ad-hoc (set DEVELOPER_ID_APP for distribution)"
fi
echo "═══════════════════════════════════════════════"

# ─── 1. 运行测试 ───
echo ""
echo "▶ [1/8] 运行测试与本地化门禁..."
swift test
if [ -f "Scripts/l10n_tool.py" ]; then
    python3 Scripts/l10n_tool.py check
fi
echo "  ✓ 测试与门禁通过"

# ─── 2. 生成 Xcode 工程 ───
echo ""
echo "▶ [2/8] 生成 Xcode 工程..."
command -v xcodegen >/dev/null || {
    echo "  ✗ 需要先安装 XcodeGen: brew install xcodegen"
    exit 1
}
xcodegen generate --spec project.yml
echo "  ✓ 工程已生成"

# ─── 3. 构建完整 universal2 App ───
echo ""
echo "▶ [3/8] 构建 universal2 Release..."
rm -rf "${DERIVED_DATA}" "build/release-product"
xcodebuild \
    -project FCPLibraryCleaner.xcodeproj \
    -scheme FCP-Cleaner \
    -configuration Release \
    -derivedDataPath "${DERIVED_DATA}" \
    -destination 'generic/platform=macOS' \
    ARCHS='arm64 x86_64' \
    ONLY_ACTIVE_ARCH=NO \
    MARKETING_VERSION="${VERSION}" \
    CURRENT_PROJECT_VERSION="${BUILD}" \
    WORKFLOW_EXTENSION_SDK_PATH="${WORKFLOW_EXTENSION_SDK_PATH}" \
    CODE_SIGNING_ALLOWED=NO \
    build

if [ ! -x "${PRODUCT_APP}/Contents/MacOS/${EXECUTABLE}" ]; then
    echo "  ✗ 构建失败: 找不到完整 App 产物"
    exit 1
fi

# ─── 4. 验证嵌入组件和架构 ───
echo ""
echo "▶ [4/8] 验证构建产物..."
WORKFLOW_APPEX="${PRODUCT_APP}/Contents/PlugIns/FCP-Cleaner-Workflow.appex"
WORKFLOW_EXECUTABLE="${WORKFLOW_APPEX}/Contents/MacOS/FCP-Cleaner-Workflow"
if [ ! -x "${WORKFLOW_EXECUTABLE}" ]; then
    echo "  ✗ Workflow Extension 未嵌入"
    exit 1
fi
if ! nm -gU "${WORKFLOW_EXECUTABLE}" | grep -q '_ProExtensionMain'; then
    echo "  ✗ Workflow Extension 未链接 Apple ProExtension 启动代码"
    exit 1
fi
if [ ! -d "${PRODUCT_APP}/Contents/Resources/Metadata.appintents" ]; then
    echo "  ✗ App Intents 元数据未生成"
    exit 1
fi
if [ ! -f "${PRODUCT_APP}/Contents/Resources/FCP-Cleaner.icns" ]; then
    echo "  ✗ App 图标未嵌入"
    exit 1
fi
ICON_NAME=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "${PRODUCT_APP}/Contents/Info.plist")
if [ "${ICON_NAME%.icns}" != "FCP-Cleaner" ]; then
    echo "  ✗ CFBundleIconFile 与图标资源不一致: ${ICON_NAME}"
    exit 1
fi
for BINARY in "${PRODUCT_APP}/Contents/MacOS/${EXECUTABLE}" "${WORKFLOW_EXECUTABLE}"; do
    ARCHS_FOUND=$(lipo -archs "${BINARY}")
    if [[ " ${ARCHS_FOUND} " != *" arm64 "* || " ${ARCHS_FOUND} " != *" x86_64 "* ]]; then
        echo "  ✗ 非 universal2 二进制: ${BINARY} (${ARCHS_FOUND})"
        exit 1
    fi
done
echo "  ✓ 主程序、App 图标、Workflow Extension、App Intents 完整"

# ─── 5. 复制、嵌入 CLI 并签名完整 App（由内而外） ───
echo ""
echo "▶ [5/8] 嵌入 CLI 与代码签名..."
mkdir -p "$(dirname "${RELEASE_APP}")"
ditto "${PRODUCT_APP}" "${RELEASE_APP}"
if [ -x "${PRODUCT_CLI}" ]; then
    CLI_ARCHS=$(lipo -archs "${PRODUCT_CLI}")
    if [[ " ${CLI_ARCHS} " != *" arm64 "* || " ${CLI_ARCHS} " != *" x86_64 "* ]]; then
        echo "  ✗ CLI 非 universal2 二进制: ${PRODUCT_CLI} (${CLI_ARCHS})"
        exit 1
    fi
    mkdir -p "${RELEASE_APP}/Contents/Helpers"
    cp "${PRODUCT_CLI}" "${RELEASE_APP}/Contents/Helpers/fcp-cleaner"
    chmod +x "${RELEASE_APP}/Contents/Helpers/fcp-cleaner"
fi
xattr -cr "${RELEASE_APP}"

sign_target() {
    local target="$1"
    shift
    if [ -n "${DEVELOPER_ID_APP}" ]; then
        codesign --force --options runtime --timestamp --sign "${DEVELOPER_ID_APP}" "$@" "${target}"
    else
        codesign --force --sign - "$@" "${target}"
    fi
}

SPARKLE_FW="${RELEASE_APP}/Contents/Frameworks/Sparkle.framework"
if [ -d "${SPARKLE_FW}" ]; then
    if [ -n "${DEVELOPER_ID_APP}" ]; then
        # Developer ID + Hardened Runtime 下必须按 Sparkle 官方顺序逐个嵌套组件签名。
        for xpc in "${SPARKLE_FW}"/Versions/*/XPCServices/*.xpc; do
            [ -d "${xpc}" ] && sign_target "${xpc}"
        done
        for helper in \
            "${SPARKLE_FW}"/Versions/*/Autoupdate \
            "${SPARKLE_FW}"/Versions/*/Updater.app; do
            [ -e "${helper}" ] && sign_target "${helper}"
        done
        sign_target "${SPARKLE_FW}"
    else
        codesign --force --deep --sign - "${SPARKLE_FW}"
    fi
fi

if [ -x "${RELEASE_APP}/Contents/Helpers/fcp-cleaner" ]; then
    sign_target "${RELEASE_APP}/Contents/Helpers/fcp-cleaner"
fi

sign_target "${RELEASE_APP}/Contents/PlugIns/FCP-Cleaner-Workflow.appex" \
    --entitlements WorkflowExtension/WorkflowExtension.entitlements

if [ -n "${DEVELOPER_ID_APP}" ] && [ -f "Config/FCP-Cleaner.entitlements" ]; then
    sign_target "${RELEASE_APP}" --entitlements Config/FCP-Cleaner.entitlements
else
    sign_target "${RELEASE_APP}"
fi

codesign --verify --deep --strict --verbose=1 "${RELEASE_APP}"
echo "  ✓ 签名验证通过"

# ─── 6. 创建 DMG ───
echo ""
echo "▶ [6/8] 创建 DMG..."
find Distribution -maxdepth 1 -type d -name 'dmg-staging-*' -exec rm -rf {} +
rm -rf "${STAGING_DIR}"
mkdir -p "${STAGING_DIR}"
ditto "${RELEASE_APP}" "${STAGING_DIR}/${APP_NAME}.app"
ln -s /Applications "${STAGING_DIR}/Applications"
rm -f "Distribution/${DMG_NAME}"

hdiutil create \
    -volname "${APP_NAME}" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    "Distribution/${DMG_NAME}"

rm -rf "${STAGING_DIR}"

if [ -n "${DEVELOPER_ID_APP}" ]; then
    codesign --force --timestamp --sign "${DEVELOPER_ID_APP}" "Distribution/${DMG_NAME}"
fi

DMG_SIZE=$(du -h "Distribution/${DMG_NAME}" | cut -f1)
echo "  ✓ DMG 创建完成: Distribution/${DMG_NAME} (${DMG_SIZE})"

# ─── 7. 可选 Apple Notarization 公证 ───
echo ""
echo "▶ [7/8] Apple 公证..."
if [ -n "${DEVELOPER_ID_APP}" ] && [ -n "${NOTARY_PROFILE}" ]; then
    xcrun notarytool submit "Distribution/${DMG_NAME}" \
        --keychain-profile "${NOTARY_PROFILE}" \
        --wait
    xcrun stapler staple "Distribution/${DMG_NAME}"
    spctl -a -vvv -t open --context context:primary-signature "Distribution/${DMG_NAME}"
    echo "  ✓ DMG 已公证、装订票据并通过 Gatekeeper 验证"
else
    echo "  ↷ 未配置 DEVELOPER_ID_APP + NOTARY_PROFILE，跳过公证"
fi

# ─── 8. 生成并修正 Sparkle Appcast + 规范化 Delta 资产 ───
echo ""
echo "▶ [8/8] 生成 Sparkle Appcast..."
UPDATES_DIR="Distribution/updates"
PREV_APPCAST="Distribution/updates-previous-appcast.xml"
ASSETS_DIR="Distribution/release-assets"
MANIFEST_FILE="Distribution/release-assets.txt"
SPARKLE_TOOLS=$(find "${DERIVED_DATA}/SourcePackages/artifacts" .build/artifacts \
    -type d -path '*/Sparkle/bin' -print -quit 2>/dev/null || true)

if [ -x "${SPARKLE_TOOLS}/generate_appcast" ]; then
    rm -rf "${UPDATES_DIR}" "${PREV_APPCAST}"
    mkdir -p "${UPDATES_DIR}"
    cp "Distribution/${DMG_NAME}" "${UPDATES_DIR}/"

    # 复用线上 feed，并留存原稿供 fix_appcast.py 保活全部历史版本 URL。
    if curl --fail --silent --show-error --location "${FEED_URL}" -o "${UPDATES_DIR}/appcast.xml"; then
        cp "${UPDATES_DIR}/appcast.xml" "${PREV_APPCAST}"
    fi

    # 预置历史版本 DMG：generate_appcast 对同目录旧包自动生成 BinaryDelta。
    grep -o 'url="[^"]*\.dmg"' "${UPDATES_DIR}/appcast.xml" 2>/dev/null | sed 's/url="//; s/"$//' | while read -r url; do
        target="${UPDATES_DIR}/$(basename "$url")"
        if [ ! -f "$target" ]; then
            curl --fail --silent --location --max-time 300 -o "$target" "$url" || rm -f "$target"
        fi
    done

    DOWNLOAD_PREFIX="https://github.com/zhouxuan3550/${REPO_NAME:-fcp-cleaner}/releases/download/v${VERSION}/"
    "${SPARKLE_TOOLS}/generate_appcast" \
        --maximum-versions 0 \
        --download-url-prefix "${DOWNLOAD_PREFIX}" \
        "${UPDATES_DIR}/"

    if [ -f "${UPDATES_DIR}/appcast.xml" ]; then
        python3 Scripts/fix_appcast.py \
            --appcast "${UPDATES_DIR}/appcast.xml" \
            --previous "${PREV_APPCAST}" \
            --latest-build "${BUILD}" \
            --download-prefix "${DOWNLOAD_PREFIX}" \
            --updates-dir "${UPDATES_DIR}" \
            --assets-dir "${ASSETS_DIR}" \
            --dmg "Distribution/${DMG_NAME}" \
            --manifest "${MANIFEST_FILE}"
        cp "${UPDATES_DIR}/appcast.xml" "Distribution/appcast.xml"
        rm -f "${PREV_APPCAST}"
        echo "  ✓ appcast.xml 已生成并修复历史 URL 与 Delta 文件名"
    else
        echo "  ⚠ appcast.xml 未生成（可能需要配置 EdDSA 密钥）"
    fi
else
    echo "  ⚠ generate_appcast 工具不可用，跳过 appcast 生成"
    echo "    运行 swift build 后工具会出现在 ${SPARKLE_TOOLS}/"
fi

# ─── 完成 ───
echo ""
echo "═══════════════════════════════════════════════"
echo "  ✓ 构建完成!"
echo "  DMG: Distribution/${DMG_NAME}"
echo "  版本: ${VERSION} (${BUILD})"
echo "  架构: universal2 (arm64 + x86_64)"
if [ -f "${MANIFEST_FILE}" ]; then
    echo "  待上传资产清单: ${MANIFEST_FILE}"
fi
echo "═══════════════════════════════════════════════"
echo ""
echo "后续步骤:"
echo "  1. 测试 DMG: 双击挂载并安装到 Applications"
echo "  2. 一键发布: ./publish.sh ${VERSION} ${BUILD}"
