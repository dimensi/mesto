#!/bin/bash
# Default: CI with an ad hoc archive. --signed: real Developer ID, Apple ticket and Gatekeeper.
# Both modes install only inside a disposable HOME and never open the application.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

[[ ($# == 1 || ($# == 2 && "${2:-}" == --signed)) && "$1" == /* && -f "$1" ]] ||
    { echo 'Укажите абсолютный путь к Mesto-1.2.1.zip и при необходимости флаг --signed.' >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mesto-test.XXXXXXXX")
trap '/bin/rm -rf "$tmp"' EXIT
export HOME="$tmp/test home"
export TEST_DIR="$tmp"
mkdir -p "$HOME" "$tmp/release"
folder=Mesto-1.2.1
archive="$folder.zip"
app="$HOME/Applications/Место.app"
candidate="$tmp/$folder/Место.app"
cp "$1" "$tmp/release/$archive"
checksum() { (cd "$tmp/release" && /usr/bin/shasum -a 256 "$archive" > "$archive.sha256"); }
if [[ "${2:-}" == --signed ]]; then
    cp "$1.sha256" "$tmp/release/$archive.sha256"
else
    checksum
fi

# The first copy has the real signature policy. Replace just network, process, open
# and move calls. Real ad hoc and unsigned packages must fail before Gatekeeper.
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
    [[ "$url" == "https://github.com/dimensi/mesto/releases/download/v1.2.1/${dst##*/}" ]] || return 1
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
} > "$tmp/strict.sh"
/usr/bin/grep -q 'mock_fetch -q' "$tmp/strict.sh"
/usr/bin/grep -q 'mock_open "\$target"' "$tmp/strict.sh"

# For positive CI scenarios only, replace Developer ID and notarization checks
# in another disposable copy. Bundle identity and integrity checks stay real.
cat > "$tmp/trust" <<'FIXTURES'
mock_trust() {
    [[ "$1 $2 $3" == '--verify --strict --all-architectures' && -d "$5" ]] || return 1
    case "$4" in
        -R=notarized)
            echo notarized >> "$TEST_DIR/checks"
            [[ "${TEST_NO_TICKET:-0}" != 1 ]]
            ;;
        *)
            [[ "$4" == *'anchor apple generic'* && "$4" == *'identifier "local.mesto.diskreport"'* &&
               "$4" == *'certificate 1[field.1.2.840.113635.100.6.2.6] exists'* &&
               "$4" == *'certificate leaf[field.1.2.840.113635.100.6.1.13] exists'* &&
               "$4" == *'certificate leaf[subject.OU] = "YBBAN7R28K"'* ]] || return 1
            echo developer >> "$TEST_DIR/checks"
            [[ "${TEST_WRONG_TEAM:-0}" != 1 ]]
            ;;
    esac
}
mock_spctl() {
    [[ "$1 $2 $3" == '--assess --type execute' && -d "$4" && "$4" == */unpacked/Mesto-1.2.1/Место.app ]] || return 1
    echo gatekeeper >> "$TEST_DIR/checks"
    [[ "${TEST_BLOCKED:-0}" != 1 ]]
}
FIXTURES
{
    cat "$tmp/trust"
    /usr/bin/sed -e '/-R="\$requirement"/s|/usr/bin/codesign|mock_trust|' \
        -e '/-R=notarized/s|/usr/bin/codesign|mock_trust|' \
        -e 's|/usr/sbin/spctl|mock_spctl|g' "$tmp/strict.sh"
} > "$tmp/offline.sh"
[[ $(/usr/bin/grep -c 'mock_trust --verify' "$tmp/offline.sh") == 2 ]]
/usr/bin/grep -q 'mock_spctl --assess' "$tmp/offline.sh"

run_test() {
    local status=success script=${4:-offline}
    rm -f "$tmp/opened"
    : > "$tmp/checks"
    /bin/bash < "$tmp/$script.sh" > "$tmp/run.log" 2>&1 || status=failure
    if [[ "$status" != "$1" ]] || ! /usr/bin/grep -Fq -- "${3:-Готово.}" "$tmp/run.log"; then
        cat "$tmp/run.log" >&2; echo "Failed: $2" >&2; exit 1
    fi
    if [[ "$status" == success ]]; then
        [[ -f "$tmp/opened" && "$(<"$tmp/opened")" == "$app" ]]
        if [[ "$script" == offline ]]; then
            [[ "$(head -3 "$tmp/checks")" == $'developer\nnotarized\ngatekeeper' ]]
        fi
        /usr/bin/codesign --verify --strict --all-architectures "$app"
    else
        [[ ! -e "$tmp/opened" ]]
    fi
    [[ -z "$(find "$HOME/Applications" -name '.mesto-*' -print 2>/dev/null)" ]]
    printf 'OK  %s\n' "$2"
}
change_field() {
    /usr/libexec/PlistBuddy -c "Set :$2 $3" "$1/Contents/Info.plist"
    /usr/bin/codesign -f -s - --timestamp=none "$1" 2>/dev/null
}
pack_fixture() {
    (cd "$tmp" && /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$folder" "release/$archive")
    checksum
}

# Use the published checksum and the installer's unmodified signature checks.
if [[ "${2:-}" == --signed ]]; then
    run_test success 'signed install' 'Готово.' strict
    [[ -s "$app/Contents/CodeResources" && ! -s "$tmp/checks" ]]
    ditto -x -k "$1" "$tmp"
    /usr/bin/cmp "$candidate/Contents/CodeResources" "$app/Contents/CodeResources"
    run_test success 'signed reinstall' 'Готово.' strict
    /usr/bin/cmp "$candidate/Contents/CodeResources" "$app/Contents/CodeResources"
    exit 0
fi

# Validate the real release policy with no mocks of security checks.
ditto -x -k "$1" "$tmp"
/usr/bin/codesign --display --verbose=2 "$candidate" 2>&1 | /usr/bin/grep -Fx 'Signature=adhoc' >/dev/null
run_test failure 'real policy rejects ad hoc download' 'Подпись Developer ID Application' strict
/usr/bin/codesign --remove-signature "$candidate"
pack_fixture
run_test failure 'real policy rejects unsigned download' 'проверить подпись или идентификатор' strict
[[ ! -e "$app" ]]
/usr/bin/codesign -f -s - --timestamp=none "$candidate" 2>/dev/null
change_field "$candidate" CFBundleVersion 5
pack_fixture
run_test failure 'wrong build' 'Неверная версия'
change_field "$candidate" CFBundleVersion 4
change_field "$candidate" CFBundleShortVersionString 1.2
pack_fixture
run_test failure 'wrong version' 'Неверная версия'
change_field "$candidate" CFBundleShortVersionString 1.2.1
ln -s Info.plist "$candidate/Contents/unexpected"
pack_fixture
run_test failure 'archive symlink' 'Неожиданные ссылки'
rm "$candidate/Contents/unexpected"
# A harmless stand-in exercises ditto and AppleDouble handling, not actual notarization.
ticket=Contents/CodeResources
printf 'fixture' > "$candidate/$ticket"
/usr/bin/xattr -w com.example.mesto-test metadata "$candidate/$ticket"
pack_fixture
TEST_WRONG_TEAM=1 run_test failure 'wrong team' 'Подпись Developer ID Application'
TEST_NO_TICKET=1 run_test failure 'missing notarization' 'подтвердить заверение'
TEST_BLOCKED=1 run_test failure 'Gatekeeper rejection' 'Gatekeeper'
run_test success 'install'
[[ "$(<"$app/$ticket")" == fixture ]]
[[ "$(/usr/bin/xattr -p com.example.mesto-test "$app/$ticket")" == metadata ]]
run_test success 'reinstall'
printf 'bad\n' > "$tmp/release/$archive.sha256"
run_test failure 'checksum' 'Контрольная сумма'
checksum
TEST_PROCESS_STATUS=0 run_test failure 'running copy' 'запущено'
TEST_PROCESS_STATUS=2 run_test failure 'failed process check' 'Не удалось проверить, запущено'
mv "$app" "$tmp/clean.app"
ln -s "$tmp/clean.app" "$app"
run_test failure 'symlink' 'другой объект'
[[ -L "$app" ]]
rm "$app"
echo unrelated > "$app"
run_test failure 'unrelated file' 'другой объект'
[[ "$(<"$app")" == unrelated ]]
rm "$app"
ditto "$tmp/clean.app" "$app"
rm "$app/$ticket"
change_field "$app" CFBundleIdentifier invalid.example
run_test failure 'other bundle' 'другой объект'
change_field "$app" CFBundleIdentifier local.mesto.diskreport
change_field "$app" CFBundleShortVersionString 1.3
run_test failure 'newer version' 'версия новее'
change_field "$app" CFBundleShortVersionString 1.2.1
change_field "$app" CFBundleVersion 99999
run_test failure 'newer build' 'Сборка новее'
change_field "$app" CFBundleShortVersionString 1.2
change_field "$app" CFBundleVersion 3
TEST_FAIL_INSTALL=1 run_test failure 'rollback' 'Загружаю'
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == 1.2 ]]
run_test success 'upgrade ad hoc 1.2'
echo changed >> "$app/Contents/Resources/report.html"
run_test failure 'invalid installed signature' 'другой объект'
echo changed >> "$candidate/Contents/Resources/report.html"
pack_fixture
run_test failure 'invalid downloaded signature' 'проверить подпись или идентификатор'
