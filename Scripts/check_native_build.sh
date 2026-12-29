#!/bin/bash
# [INPUT]: Xcode 工程、已安装的 Workflow Extension SDK 和独立构建目录。
# [OUTPUT]: 检查嵌入、架构、最低系统和临时签名。不打包或发布。
# [POS]: 开发机和具备 Apple SDK 的 CI 共用的 Release 检查。
# [PROTOCOL]: Update this header on change, then check AGENTS.md
set -euo pipefail
cd "$(dirname "$0")/.."

sdk="${WORKFLOW_EXTENSION_SDK_PATH:-}"
if [[ -z "$sdk" ]]; then
    for base in /Library/Developer "$HOME/Library/Developer"; do
        if [[ -f "$base/SDKs/WorkflowExtensionSDK.sdk/usr/lib/libProExtension.a" ]]; then
            sdk="$base/SDKs/WorkflowExtensionSDK.sdk"
            break
        fi
    done
fi
if [[ -z "$sdk" || ! -f "$sdk/usr/lib/libProExtension.a" ]]; then
    echo "未安装 Workflow Extension SDK，无法验收原生构建" >&2
    exit 1
fi
derived="${1:-}"
[[ "$derived" == /* && "$derived" != / ]] || { echo "请指定独立 DerivedData 绝对路径" >&2; exit 1; }
xcodebuild -project FCPLibraryCleaner.xcodeproj -scheme FCP-Cleaner -configuration Release \
    -derivedDataPath "$derived" -destination 'generic/platform=macOS' ARCHS='arm64 x86_64' \
    ONLY_ACTIVE_ARCH=NO WORKFLOW_EXTENSION_SDK_PATH="$sdk" CODE_SIGNING_ALLOWED=NO build
products="$derived/Build/Products/Release"
review="$(mktemp -d "$derived/Review.XXXXXXXX")"
app="$review/FCP Cleaner.app"
ditto "$products/FCP Cleaner.app" "$app"
ext="$app/Contents/PlugIns/FCP-Cleaner-Workflow.appex"
cli="$app/Contents/Helpers/fcp-cleaner"
mkdir -p "$app/Contents/Helpers"
cp "$products/fcp-library-scanner" "$cli"
[[ -f "$app/Contents/Resources/FCP-Cleaner.icns" && -d "$app/Contents/Resources/Metadata.appintents" ]]
for executable in "$app/Contents/MacOS/FCP-Cleaner" "$ext/Contents/MacOS/FCP-Cleaner-Workflow" "$cli"; do
    [[ -x "$executable" ]]
    architectures="$(lipo -archs "$executable")"
    echo "$executable  $architectures"
    [[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]]
done
nm -gU "$ext/Contents/MacOS/FCP-Cleaner-Workflow" | grep '_ProExtensionMain'
codesign --force --deep --sign - "$app/Contents/Frameworks/Sparkle.framework"
codesign --force --sign - "$cli"
codesign --force --sign - --entitlements WorkflowExtension/WorkflowExtension.entitlements "$ext"
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=1 "$app"
python3 - "$app" "$ext" <<'PY'
import pathlib, plistlib, subprocess, sys
groups = []
for bundle, expected in zip(sys.argv[1:], ("15.0", "15.6")):
    info = plistlib.loads((pathlib.Path(bundle) / "Contents/Info.plist").read_bytes())
    version = info["LSMinimumSystemVersion"]
    print(pathlib.Path(bundle).name, info["CFBundleShortVersionString"], info["CFBundleVersion"], "macOS", version)
    if version != expected:
        raise SystemExit("最低系统发生变化")
    raw = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", bundle], stderr=subprocess.DEVNULL)
    entitlements = plistlib.loads(raw) if raw else {}
    if bundle == sys.argv[2] and not entitlements.get("com.apple.security.app-sandbox"):
        raise SystemExit("扩展缺少沙盒权限")
    groups.append(set(entitlements.get("com.apple.security.application-groups", [])))
if "group.com.fcpcleaner.shared" not in groups[0] & groups[1]:
    print("::notice::本地签名没有共享 App Group，请用授权签名在 FCP 宿主验证跨进程摘要。")
PY
"$cli" clean --help >/dev/null
echo "已检查 ad-hoc 签名的本地构建 $app"
