#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h}"
out="${1:-$PWD/build}"
[[ "$out" == /* ]] || out="$PWD/$out"
mkdir -p "$out"
stage=$(/usr/bin/mktemp -d "$out/build-XXXXXXXX")
app="$stage/Место.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/Mesto.iconset"
sdk="${SDKROOT:-$(/usr/bin/xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)}"
if [[ ! -d "$sdk" ]]; then sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk; fi
cc=(/usr/bin/clang -isysroot "$sdk" -Os -mmacosx-version-min=13.0 -fobjc-arc -Wall -framework Cocoa)
"${cc[@]}" Icon.m -o "$stage/icon"
"$stage/icon" "$stage/Mesto.iconset"
/usr/bin/iconutil -c icns "$stage/Mesto.iconset" -o "$app/Contents/Resources/Mesto.icns"
"${cc[@]}" -arch arm64 -arch x86_64 -framework Security Main.m Scan.m Review.m ChatGPT.m -o "$app/Contents/MacOS/Mesto"
/usr/bin/strip -x "$app/Contents/MacOS/Mesto"
/bin/cp Info.plist "$app/Contents/"
/bin/cp report.html "$app/Contents/Resources/"
/usr/bin/codesign -f -s - --timestamp=none "$app"
/usr/bin/codesign --verify --strict --all-architectures "$app"
printf '%s\n' "$app"
