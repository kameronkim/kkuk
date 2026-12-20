#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <path-to-Kkuk.app> | --localizations" >&2
    exit 2
fi
source_dir="$(cd "$(dirname "$0")/.." && pwd)/Kkuk/Resources"
python3 - "$source_dir" "$1" <<'PY'
import base64
import binascii
import json
import plistlib
from pathlib import Path
import subprocess
import sys


def tables(language):
    folder = Path(sys.argv[1]) / f"{language}.lproj"
    files = sorted(folder.glob("*.strings"))
    if not files:
        sys.exit(f"No strings files in {folder}")
    result = {}
    for path in files:
        raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(path)])
        result[path.name] = set(json.loads(raw))
    return result


english, korean = tables("en"), tables("ko")
errors = []
for name in sorted(english.keys() | korean.keys()):
    for language, current, other in [("en", english, korean), ("ko", korean, english)]:
        if name not in current:
            errors.append(f"Missing {language}.lproj/{name}")
        elif name in other:
            for key in sorted(other[name] - current[name]):
                errors.append(f"{language}.lproj/{name} missing key {key!r}")
if errors:
    sys.exit("\n".join(errors))
print(f"English and Korean match across {len(english)} tables and {sum(map(len, english.values()))} keys.")

if sys.argv[2] == "--localizations":
    sys.exit(0)

with (Path(sys.argv[2]) / "Contents/Info.plist").open("rb") as plist:
    info = plistlib.load(plist)

flags = {
    "SURequireSignedFeed": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
}
key = info.get("SUPublicEDKey")
try:
    decoded = base64.b64decode(key, validate=True) if isinstance(key, str) else b""
except (ValueError, binascii.Error):
    decoded = b""
if len(decoded) != 32:
    sys.exit("Missing or invalid SUPublicEDKey")
if info.get("SUFeedURL") != "https://raw.githubusercontent.com/kameronkim/kkuk/main/appcast.xml":
    sys.exit("Missing or invalid SUFeedURL")
for name, value in flags.items():
    if info.get(name) is not value:
        sys.exit(f"Expected {name} to be {value}")
PY
if [[ "$1" == --localizations ]]; then exit 0; fi

app="$1/Contents"
sparkle=Frameworks/Sparkle.framework
binaries=(
    MacOS/Kkuk
    Helpers/7zz
    "$sparkle/Sparkle"
    "$sparkle/Autoupdate"
    "$sparkle/Updater.app/Contents/MacOS/Updater"
    "$sparkle/XPCServices/Installer.xpc/Contents/MacOS/Installer"
    "$sparkle/XPCServices/Downloader.xpc/Contents/MacOS/Downloader"
)
for binary in "${binaries[@]}"; do
    [[ -x "$app/$binary" ]] || { echo "Missing executable: $binary" >&2; exit 1; }
    archs="$(xcrun lipo -archs "$app/$binary")"
    if [[ "$archs" != arm64 ]]; then
        echo "Expected arm64 only for $binary, found $archs" >&2
        exit 1
    fi
done

for locale in en ko; do
    for file in "$source_dir/$locale.lproj/"*.strings; do
        cmp "$file" "$app/Resources/$locale.lproj/$(basename "$file")"
    done
done
test -s "$app/Resources/Assets.car"
test -s "$app/Resources/Licenses/Sparkle.txt"
otool -l "$app/MacOS/Kkuk" | grep -F '@executable_path/../Frameworks' >/dev/null
codesign --verify --deep --strict "$1"
echo "Verified $1"
