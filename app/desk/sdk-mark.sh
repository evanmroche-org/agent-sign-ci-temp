#!/bin/sh
# Marks a Mac binary with the SDK that built it.
#   app/desk/sdk-mark.sh <binary>
# The build system of Swift 6.4 writes the oldest macOS that the app runs on as the SDK. macOS reads this mark
# to choose the look, so the app then has the look of macOS 14: no glass, and small buttons.
# The change breaks the signature, so the script signs the binary again, ad hoc. A file that has no
# mark, or a system with no Xcode tools, stays as it is.
set -eu
[ $# = 1 ] || { echo "usage: $0 <binary>" >&2; exit 2; }
bin=$1
command -v xcrun >/dev/null 2>&1 || exit 0
mark=$(xcrun vtool -show-build "$bin" 2>/dev/null | awk '$1 == "minos" { m = $2 } $1 == "sdk" { print m, $2; exit }')
[ -n "$mark" ] || exit 0
oldest=${mark% *}
sdk=$(xcrun --sdk macosx --show-sdk-version)
[ "${mark#* }" != "$sdk" ] || exit 0
trap 'rm -f "$bin.marked"' EXIT
xcrun vtool -set-build-version macos "$oldest" "$sdk" -replace -output "$bin.marked" "$bin" 2>/dev/null
chmod 0755 "$bin.marked"
codesign --force --sign - "$bin.marked" 2>/dev/null
mv "$bin.marked" "$bin"
echo "marked: $bin, macOS SDK $sdk"
