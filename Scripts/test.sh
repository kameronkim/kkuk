#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mode="${1:---help}"
if [ "$#" -gt 0 ]; then shift; fi
if [ "$mode" = --help ] || [ "$mode" = -h ]; then
    cat <<'HELP'
Usage:
  bash Scripts/test.sh session [swift test options]
  bash Scripts/test.sh core-unit [swift test options]
  KKUK_7ZZ_PATH=/path/to/7zz bash Scripts/test.sh core-integration [swift test options]
  KKUK_7ZZ_PATH=/path/to/7zz bash Scripts/test.sh app-model [swift test options]

session: Foundation-only state tests. Requires Swift 5.9+ and XCTest;
         does not build Kkuk, import AppKit, or launch the compression engine.
core-unit: macOS scanner/parser tests without launching 7-Zip.
core-integration: macOS full archive path/list/payload tests with 7-Zip 26.03.
app-model: macOS 26+ tests of actual AppModel/Core with 7-Zip 26.03.
           KKUK_7ZZ_PATH or a 7zz executable on PATH is required.

Examples:
  bash Scripts/test.sh session --filter FinderTaskSessionTests
  KKUK_7ZZ_PATH="$PWD/dist/Kkuk.app/Contents/Helpers/7zz" bash Scripts/test.sh app-model
HELP
    exit 0
fi
mkdir -p "$root/.build/module-cache" "$root/.build/swiftpm-cache"
export CLANG_MODULE_CACHE_PATH="$root/.build/module-cache"
case "$mode" in
session)
    # Compile the exact production Foundation file in an isolated SwiftPM package.
    # There is no maintained copy of session logic or application dependency here.
    temporary="$(mktemp -d "$root/.build/session-tests.XXXXXX")"
    trap 'rm -rf "$temporary"' EXIT
    mkdir -p "$temporary/Sources/FinderSessionUnderTest" "$temporary/Tests/FinderSessionTests"
    cp "$root/Kkuk/FinderTaskSession.swift" "$temporary/Sources/FinderSessionUnderTest/"
    cmp "$root/Kkuk/FinderTaskSession.swift" "$temporary/Sources/FinderSessionUnderTest/FinderTaskSession.swift"
    cp "$root"/Tests/FinderSessionTests/*.swift "$temporary/Tests/FinderSessionTests/"
    cat > "$temporary/Package.swift" <<'PACKAGE'
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "FinderSessionTests", targets: [
    .target(name: "FinderSessionUnderTest"),
    .testTarget(name: "FinderSessionTests", dependencies: ["FinderSessionUnderTest"])
])
PACKAGE
    swift test --package-path "$temporary" --disable-sandbox --cache-path "$root/.build/swiftpm-cache" "$@"
    ;;
core-unit)
    swift test --package-path "$root" --disable-sandbox --cache-path "$root/.build/swiftpm-cache" --filter KkukCoreUnitTests "$@"
    ;;
app-model|core-integration)
    if [ "$(uname -s)" != Darwin ] || [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]; then
        echo 'AppModel tests require macOS 26 or later.' >&2
        exit 2
    fi
    engine="${KKUK_7ZZ_PATH:-$(command -v 7zz || true)}"
    if [ ! -x "$engine" ]; then
        echo 'Set KKUK_7ZZ_PATH to the 7zz 26.03 executable.' >&2
        exit 2
    fi
    version="$("$engine" i)"
    if [[ "$version" != *'7-Zip (z) 26.03'* ]]; then
        echo 'AppModel tests require 7-Zip 26.03.' >&2
        exit 2
    fi
    export KKUK_7ZZ_PATH="$engine"
    if [ "$mode" = core-integration ]; then target=KkukArchiveIntegrationTests; else target=KkukAppModelTests; fi
    swift test --package-path "$root" --disable-sandbox --cache-path "$root/.build/swiftpm-cache" --filter "$target" "$@"
    ;;
*)
    echo 'Unknown test mode. Run bash Scripts/test.sh --help.' >&2
    exit 2
    ;;
esac
