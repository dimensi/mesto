#!/bin/bash
# macOS 13+, Bash 3.2. Nothing is installed until the entire script is read.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

version=1.2.1
expected_build=4
team=YBBAN7R28K
archive="Mesto-$version.zip"
base="https://github.com/dimensi/mesto/releases/download/v$version"
bundle=local.mesto.diskreport
apps="${HOME:?}/Applications"
target="$apps/Место.app"
stage=
lock="$apps/.mesto-install.lock"
locked=false

fail() { printf '%s\n' "$*" >&2; exit 1; }

cleanup() {
    local code=$?
    trap - EXIT HUP INT TERM
    if [[ -n "$stage" && -d "$stage" ]]; then
        # Keep the previous copy if replacement was interrupted.
        if [[ -d "$stage/previous.app" && ! -e "$target" && ! -L "$target" ]]; then
            if ! /bin/mv "$stage/previous.app" "$target"; then
                printf 'Старая копия сохранена в %s\n' "$stage/previous.app" >&2
                stage=
            fi
        fi
        if [[ -n "$stage" ]]; then /bin/rm -rf "$stage"; fi
    fi
    if "$locked"; then /bin/rmdir "$lock"; fi
    exit "$code"
}

fetch() {
    /usr/bin/curl -q --fail --silent --show-error --location --proto '=https' \
        --proto-redir '=https' --connect-timeout 15 --max-time 180 --retry 2 \
        --output "$stage/$1" "$base/$1" || fail "Не удалось загрузить $1 из GitHub Releases."
}

field() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }

verify_app() {
    local app=$1
    [[ -d "$app" && ! -L "$app" && -x "$app/Contents/MacOS/Mesto" ]] || return 1
    [[ -z "$(/usr/bin/find "$app" -type l -print -quit)" ]] || return 1
    [[ "$(field "$app" CFBundleIdentifier)" == "$bundle" ]] || return 1
    [[ "$(field "$app" CFBundleExecutable)" == Mesto ]] || return 1
    /usr/bin/codesign --verify --strict --deep --all-architectures -R='identifier "local.mesto.diskreport"' "$app"
}

verify_developer() {
    # Developer ID intermediate and Developer ID Application leaf, both under Apple.
    # https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements
    local requirement="anchor apple generic and identifier \"$bundle\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
    /usr/bin/codesign --verify --strict --all-architectures -R="$requirement" "$1"
}

verify_distribution() {
    verify_developer "$1" || fail 'Подпись Developer ID Application не соответствует разработчику «Места».'
    /usr/bin/codesign --verify --strict --all-architectures -R=notarized "$1" || fail 'Не удалось подтвердить заверение приложения в Apple.'
    /usr/sbin/spctl --assess --type execute "$1" || fail 'Gatekeeper не разрешил запуск приложения. Установка отменена.'
}

verify_installed() {
    local old_version old_build
    verify_app "$target" || fail 'В ~/Applications уже есть другой объект с именем «Место.app». Он сохранён.'
    old_version=$(field "$target" CFBundleShortVersionString)
    old_build=$(field "$target" CFBundleVersion)
    case "$old_version" in
        1.0|1.1|1.2)
            # Only pre-Developer-ID releases may already have a local ad hoc signature.
            [[ "$old_build" =~ ^[1-3]$ ]] || fail 'Неизвестная сборка приложения. Она сохранена.'
            /usr/bin/codesign --display --verbose=2 "$target" 2>&1 | /usr/bin/grep -Fx 'Signature=adhoc' >/dev/null ||
                fail 'Установленная копия имеет неизвестную подпись. Она сохранена.'
            ;;
        "$version")
            [[ "$old_build" == "$expected_build" ]] || fail 'Сборка новее или неизвестна. Она сохранена.'
            verify_developer "$target" || fail 'Установленная копия подписана другим разработчиком. Она сохранена.'
            ;;
        *) fail 'Установленная версия новее или неизвестна. Она сохранена.' ;;
    esac
}

check_stopped() {
    if /usr/bin/pgrep -x Mesto >/dev/null; then
        fail '«Место» запущено. Закройте приложение и дождитесь окончания фонового замера.'
    elif [[ $? != 1 ]]; then
        fail 'Не удалось проверить, запущено ли приложение.'
    fi
}

install_mesto() {
    local os candidate
    [[ "$(/usr/bin/uname -s)" == Darwin ]] || fail 'Установщик работает только на macOS.'
    os=$(/usr/bin/sw_vers -productVersion)
    [[ "${os%%.*}" -ge 13 ]] || fail 'Для «Места» нужна macOS 13 или новее.'
    [[ "$EUID" != 0 ]] || fail 'Запустите установку без sudo из своей учётной записи.'
    [[ "$HOME" == /* && "$HOME" != / && -d "$HOME" && ! -L "$apps" ]] || fail 'Проверьте домашнюю папку и ~/Applications.'
    check_stopped
    /bin/mkdir -p "$apps"
    trap cleanup EXIT
    trap 'exit 1' HUP INT TERM
    stage=$(/usr/bin/mktemp -d "$apps/.mesto-install.XXXXXXXX")
    printf 'Загружаю «Место» %s…\n' "$version"
    fetch "$archive"
    fetch "$archive.sha256"
    (cd "$stage" && /usr/bin/shasum -a 256 "$archive" > actual)
    [[ "$(<"$stage/actual")" == "$(<"$stage/$archive.sha256")" ]] || fail 'Контрольная сумма SHA-256 не совпала. Установка отменена.'

    # Inspect the AppleDouble entries too. ditto can store extended attributes under __MACOSX.
    /usr/bin/tar --options='zip:!mac-ext' -tf "$stage/$archive" | /usr/bin/awk -v prefix="Mesto-$version/" '
        /(^|\/)\.\.?(\/|$)/ || /\/\// {exit 1}
        index($0,prefix)==1 || $0=="__MACOSX/" || index($0,"__MACOSX/" prefix)==1 {next}
        {exit 1}
    ' || fail 'Неожиданные пути в архиве.'
    /usr/bin/tar --options='zip:!mac-ext' -tvf "$stage/$archive" | /usr/bin/awk '/^[^d-]/ {exit 1}' || fail 'Неожиданные ссылки в архиве.'
    # Keep the stapled ticket in the extracted bundle. Do not rebuild, re-sign or strip it.
    /usr/bin/ditto -x -k "$stage/$archive" "$stage/unpacked"
    candidate="$stage/unpacked/Mesto-$version/Место.app"
    verify_app "$candidate" || fail 'Не удалось проверить подпись или идентификатор приложения.'
    [[ "$(field "$candidate" CFBundleShortVersionString)" == "$version" && "$(field "$candidate" CFBundleVersion)" == "$expected_build" ]] ||
        fail 'Неверная версия или номер сборки в архиве.'
    verify_distribution "$candidate"

    /bin/mkdir "$lock" || fail 'Установка уже идёт или папка недоступна.'
    locked=true
    if [[ -e "$target" || -L "$target" ]]; then
        verify_installed
        check_stopped
        /bin/mv "$target" "$stage/previous.app"
    fi
    /bin/mv "$candidate" "$target"
    printf 'Готово. «Место» %s установлено в ~/Applications.\n' "$version"
    /usr/bin/open "$target" || fail 'Приложение установлено. Проверьте сообщение macOS при открытии через Finder.'
}

install_mesto
