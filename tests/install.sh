#!/bin/bash
# Offline integration test. Every installation goes into a fresh, private HOME.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

[[ $# == 1 && "$1" == /* && -f "$1" ]] || { echo 'Укажите абсолютный путь к Mesto-1.2.zip.' >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mesto-test.XXXXXXXX")
trap '/bin/rm -rf "$tmp"' EXIT
export HOME="$tmp/test home"
export TEST_DIR="$tmp"
mkdir -p "$HOME"
archive=Mesto-1.2.zip
app="$HOME/Applications/Место.app"
mkdir "$tmp/release"
cp "$1" "$tmp/release/$archive"
checksum() { (cd "$tmp/release" && /usr/bin/shasum -a 256 "$archive" > "$archive.sha256"); }
checksum

# Patch only our disposable copy. No runtime test switches in the public installer.
cat > "$tmp/fixtures" <<'FIXTURES'
mock_fetch() {
    local url dst
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output) dst=$2;shift;;
            https://*) url=$1;;
        esac
        shift
    done
    [[ "$url" == "https://github.com/dimensi/mesto/releases/download/v1.2/${dst##*/}" ]] || return 1
    /bin/cp "$TEST_DIR/release/${dst##*/}" "$dst"
}
mock_open() {
    [[ "$1" == "$HOME/Applications/Место.app" && -x "$1/Contents/MacOS/Mesto" ]] || return 1
    printf '%s\n' "$1" > "$TEST_DIR/opened"
}
mock_running() { return "${TEST_PROCESS_STATUS:-1}"; }
mock_move() {
    if [[ "${TEST_FAIL_INSTALL:-0}" == 1 && "$1" == */unpacked/* ]]; then return 1; fi
    /bin/mv "$@"
}
FIXTURES
{
    cat "$tmp/fixtures"
    /usr/bin/sed -e 's|/usr/bin/curl|mock_fetch|g' -e 's|/usr/bin/open|mock_open|g' \
      -e 's|/usr/bin/pgrep|mock_running|g' -e 's|/bin/mv|mock_move|g' "$root/install.sh"
} > "$tmp/offline.sh"
/usr/bin/grep -q 'mock_fetch -q' "$tmp/offline.sh"
/usr/bin/grep -q 'mock_open "\$target"' "$tmp/offline.sh"

run_test() {
    local status=success
    rm -f "$tmp/opened"
    /bin/bash < "$tmp/offline.sh" > "$tmp/run.log" 2>&1 || status=failure
    if [[ "$status" != "$1" ]]; then cat "$tmp/run.log" >&2; echo "Failed: $2" >&2; exit 1; fi
    if [[ "$status" == success ]]; then
        [[ -f "$tmp/opened" && "$(<"$tmp/opened")" == "$app" ]]
        /usr/bin/codesign --verify --strict --all-architectures "$app"
    else
        [[ ! -e "$tmp/opened" ]]
    fi
    [[ -z "$(find "$HOME/Applications" -name '.mesto-*' -print 2>/dev/null)" ]]
    printf 'OK  %s\n' "$2"
}
change_field() {
    /usr/libexec/PlistBuddy -c "Set :$1 $2" "$app/Contents/Info.plist"
    /usr/bin/codesign -f -s - --timestamp=none "$app" 2>/dev/null
}
run_test success 'install'
run_test success 'reinstall'
printf 'bad\n' > "$tmp/release/$archive.sha256"
run_test failure 'checksum'
checksum
TEST_PROCESS_STATUS=0 run_test failure 'running copy'
TEST_PROCESS_STATUS=2 run_test failure 'failed process check'
mv "$app" "$tmp/clean.app"
ln -s "$tmp/clean.app" "$app"
run_test failure 'symlink'
[[ -L "$app" ]]
rm "$app"
echo unrelated > "$app"
run_test failure 'unrelated file'
[[ "$(<"$app")" == unrelated ]]
rm "$app"
ditto "$tmp/clean.app" "$app"
change_field CFBundleIdentifier invalid.example
run_test failure 'other bundle'
change_field CFBundleIdentifier local.mesto.diskreport
change_field CFBundleShortVersionString 1.3
run_test failure 'newer version'
change_field CFBundleShortVersionString 1.2
change_field CFBundleVersion 99999
run_test failure 'newer build'
change_field CFBundleShortVersionString 1.1
change_field CFBundleVersion 1
TEST_FAIL_INSTALL=1 run_test failure 'rollback'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == 1.1 ]]
run_test success 'upgrade'
echo changed >> "$app/Contents/Resources/report.html"
run_test failure 'invalid installed signature'
rm -rf "$app"
mkdir "$tmp/Mesto-1.2"
mv "$tmp/clean.app" "$tmp/Mesto-1.2/Место.app"
echo changed >> "$tmp/Mesto-1.2/Место.app/Contents/Resources/report.html"
rm "$tmp/release/$archive"
(cd "$tmp" && /usr/bin/ditto -c -k --keepParent Mesto-1.2 "release/$archive")
checksum
run_test failure 'invalid downloaded signature'
[[ ! -e "$app" ]]
