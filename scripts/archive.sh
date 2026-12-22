#!/bin/zsh -f
# Create an offline ad hoc archive. Distribution signing is a separate, explicit step.
set -euo pipefail
umask 077
if (( $# > 1 )); then
    print -u2 'Usage: scripts/archive.sh [output-directory]'
    exit 2
fi
root="${0:A:h:h}"
out="${1:-$root/build/direct}"
out="${out:a}"
archive="$out/Mesto.xcarchive"
if [[ -e "$archive" || -L "$archive" ]]; then
    print -u2 "Archive already exists. Choose a new output directory: $archive"
    exit 1
fi
generator="$(command -v xcodegen)" || { print -u2 "Install XcodeGen to generate the project."; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]] || { print -u2 "Set DEVELOPER_DIR to the full Xcode installation."; exit 1; }

/bin/mkdir -p "$out"
stage=$(/usr/bin/mktemp -d "$out/.archive-XXXXXXXX")
trap '/bin/rm -r -- "$stage"' EXIT
cd "$stage"
# Keep Xcode caches, the generated project and all intermediate files local.
export HOME="$stage/home" CFFIXED_USER_HOME="$stage/home" TMPDIR="$stage/tmp/"
unset XCODE_XCCONFIG_FILE
/bin/mkdir -p home tmp/cache tmp/Mesto.iconset src
/bin/cp "$root/scripts/archive.yml" project.yml
/bin/cp "$root/src/"{Info.plist,Main.m,Review.h,Review.m,Scan.h,Scan.m,ChatGPT.h,ChatGPT.m,Icon.m,report.html} src/
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' src/Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' src/Info.plist)
/usr/bin/clang -isysroot "$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" -Os -mmacosx-version-min=13.0 \
    -fobjc-arc -Wall -framework Cocoa src/Icon.m -o tmp/icon
tmp/icon tmp/Mesto.iconset
/usr/bin/iconutil -c icns tmp/Mesto.iconset -o src/Mesto.icns
"$generator" generate >&2
/usr/bin/xcrun xcodebuild -quiet -project Mesto.xcodeproj -scheme Mesto -configuration Release \
    -destination 'generic/platform=macOS' -disableAutomaticPackageResolution -hideShellScriptEnvironment \
    -derivedDataPath "$stage/DerivedData" -archivePath "$stage/Mesto.xcarchive" \
    DEVELOPMENT_TEAM="" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY=- REGISTER_WITH_LAUNCH_SERVICES=NO \
    CACHE_ROOT="$stage/tmp/cache" MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" archive >&2

app="$stage/Mesto.xcarchive/Products/Applications/Место.app"
/usr/bin/codesign --verify --strict --all-architectures "$app"
archs=$(/usr/bin/lipo -archs "$app/Contents/MacOS/Mesto")
[[ "$archs" == "arm64 x86_64" || "$archs" == "x86_64 arm64" ]] || {
    print -u2 "Unexpected architecture list: $archs"
    exit 1
}
for arch in arm64 x86_64; do
    signature=$(/usr/bin/codesign --display --verbose=4 --architecture "$arch" "$app" 2>&1)
    [[ "$signature" == *"Signature=adhoc"* && "$signature" == *"adhoc,runtime"* ]] || {
        print -u2 "Unexpected signature or missing Hardened Runtime for $arch"
        exit 1
    }
done
/usr/bin/cmp src/report.html "$app/Contents/Resources/report.html"
/usr/bin/cmp src/Mesto.icns "$app/Contents/Resources/Mesto.icns"
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion LSMinimumSystemVersion; do
    expected=$(/usr/libexec/PlistBuddy -c "Print :$key" src/Info.plist)
    [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$app/Contents/Info.plist")" == "$expected" ]] || {
        print -u2 "Unexpected archive value for $key"
        exit 1
    }
done
cd "$out"
/bin/mv "$stage/Mesto.xcarchive" "$archive"
print -r -- "$archive"
