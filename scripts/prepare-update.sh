#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
source_plist=Kkuk/Resources/Info.plist
version="$(plutil -extract CFBundleShortVersionString raw "$source_plist")"
build="$(plutil -extract CFBundleVersion raw "$source_plist")"
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[1-9][0-9]*$ ]]; then
  echo "Expected a three-part version and a positive build number." >&2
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
if [[ "$(plutil -extract SUPublicEDKey raw "$source_plist")" != "$key" ]]; then
  echo "The pinned update key does not match the Kkuk signing key." >&2
  exit 1
fi
app="$(scripts/build-app.sh)"
plist="$app/Contents/Info.plist"
if [[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" != "$version" ||
      "$(plutil -extract CFBundleVersion raw "$plist")" != "$build" ]]; then
  echo "The built app's version or build number changed during preparation." >&2
  exit 1
fi
if [[ "$(plutil -extract SUPublicEDKey raw "$plist")" != "$key" ]]; then
  echo "The build's update key does not match the Kkuk signing key." >&2
  exit 1
fi

scripts/verify-app.sh "$app"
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
