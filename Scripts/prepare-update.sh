#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
source_plist=Kkuk/Resources/Info.plist
version="$(plutil -extract CFBundleShortVersionString raw "$source_plist")"
build="$(plutil -extract CFBundleVersion raw "$source_plist")"
if [[ ! "$build" =~ ^[0-9]+$ || "$build" -le 6 || "$version" = "0.4.2" ]]; then
  echo "Choose a new release version and build number after v0.4.2 (6)." >&2
  exit 1
fi
destination="dist/update-v$version"
if [[ -e "$destination" ]]; then
  echo "An update is already prepared at $destination." >&2
  exit 1
fi
swift package resolve --force-resolved-versions
tools=".build/artifacts/sparkle/Sparkle/bin"
account=Kkuk
key="$("$tools/generate_keys" --account "$account" -p)"
app="$(KKUK_UPDATE_PUBLIC_KEY="$key" bash Scripts/build-app.sh)"
plist="$app/Contents/Info.plist"
if [[ "$(plutil -extract SUPublicEDKey raw "$plist")" != "$key" ]]; then
  echo "The build's update key does not match the Kkuk signing key." >&2
  exit 1
fi

xcrun lipo "$app/Contents/MacOS/Kkuk" -verify_arch arm64
archive="Kkuk-v${version}-macOS-arm64.zip"
release="https://github.com/kameronkim/kkuk/releases"
staging="$(mktemp -d dist/.update.XXXXXX)"
trap 'rm -rf "$staging"' EXIT
ditto -c -k --sequesterRsrc --keepParent "$app" "$staging/$archive"
"$tools/generate_appcast" --account "$account" \
  --download-url-prefix "$release/download/v$version/" --link "$release/tag/v$version" "$staging"
feed="$staging/appcast.xml"
signature="$(xmllint --xpath 'string(/rss/channel/item/enclosure/@*[local-name()="edSignature"])' "$feed")"
"$tools/sign_update" --account "$account" --verify "$feed"
"$tools/sign_update" --account "$account" --verify "$staging/$archive" "$signature"
# Reserve the versioned output directory only after both files have passed verification.
mkdir "$destination"
mv "$staging/$archive" "$feed" "$destination/"
printf 'Prepared %s\n' "$destination"
