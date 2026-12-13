#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export CLANG_MODULE_CACHE_PATH="$root/.build/module-cache"
mkdir -p "$root/.build/module-cache" "$root/.build/swiftpm-cache"
engine="${KKUK_7ZZ_PATH:-$root/Kkuk/Resources/Helpers/7zz}"
if [ ! -x "$engine" ]; then
    engine="$(command -v 7zz || true)"
fi
if [ -z "$engine" ] || [ ! -x "$engine" ]; then
    echo '7zz 26.03을 설치하거나 KKUK_7ZZ_PATH를 지정해 주세요.' >&2
    exit 1
fi
version="$("$engine" i)"
if [[ "$version" != *'7-Zip (z) 26.03'* ]]; then
    echo '이 버전은 7zz 26.03으로 검증합니다. 엔진 버전을 확인해 주세요.' >&2
    exit 1
fi
swift build --package-path "$root" --cache-path "$root/.build/swiftpm-cache" --force-resolved-versions -c release >&2
binary_dir="$(swift build --package-path "$root" --cache-path "$root/.build/swiftpm-cache" -c release --show-bin-path)"
# Keep earlier builds and the existing dist/Kkuk.app intact.
mkdir -p "$root/dist"
output="$(mktemp -d "$root/dist/build.XXXXXXXX")"
app="$output/Kkuk.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources/Licenses"
mkdir -p "$app/Contents/Frameworks"
ditto "$binary_dir/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp "$root/.build/artifacts/sparkle/Sparkle/LICENSE" "$app/Contents/Resources/Licenses/Sparkle.txt"
cp "$binary_dir/Kkuk" "$app/Contents/MacOS/Kkuk"
cp "$engine" "$app/Contents/Helpers/7zz"
chmod 755 "$app/Contents/MacOS/Kkuk" "$app/Contents/Helpers/7zz"
cp "$root/Kkuk/Resources/Licenses/7zip-LICENSE.txt" "$root/Kkuk/Resources/Licenses/7zip-COPYING.txt" "$root/Kkuk/Resources/Licenses/NOTICE.md" "$app/Contents/Resources/Licenses/"
cp -R "$root/Kkuk/Resources/en.lproj" "$root/Kkuk/Resources/ko.lproj" "$app/Contents/Resources/"
cp "$root/Kkuk/Resources/Info.plist" "$app/Contents/Info.plist"
if [[ -n "${KKUK_UPDATE_PUBLIC_KEY:-}" ]]; then
    plist="$app/Contents/Info.plist"
    if ! [[ "$KKUK_UPDATE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
        echo "Expected a base64-encoded Kkuk Ed25519 public key." >&2
        exit 1
    fi
    plutil -insert SUPublicEDKey -string "$KKUK_UPDATE_PUBLIC_KEY" "$plist"
    plutil -insert SUFeedURL -string "https://raw.githubusercontent.com/kameronkim/kkuk/main/appcast.xml" "$plist"
    plutil -insert SURequireSignedFeed -bool true "$plist"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool true "$plist"
    plutil -insert SUEnableAutomaticChecks -bool false "$plist"
    plutil -insert SUAutomaticallyUpdate -bool false "$plist"
fi
xcrun actool "$root/Kkuk/Resources/Assets.xcassets" --compile "$app/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$root/.build/icon-info.plist" >&2
/usr/libexec/PlistBuddy -c "Merge $root/.build/icon-info.plist" "$app/Contents/Info.plist"
codesign --force --sign - "$app/Contents/Helpers/7zz"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
echo "$app"
