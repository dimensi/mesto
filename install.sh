#!/bin/bash
# macOS 13+, Bash 3.2. Nothing is installed until the entire script is read.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
umask 077

version=1.2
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

check_stopped() {
    if /usr/bin/pgrep -x Mesto >/dev/null; then
        fail '«Место» запущено. Закройте приложение и дождитесь окончания фонового замера.'
    elif [[ $? != 1 ]]; then
        fail 'Не удалось проверить, запущено ли приложение.'
    fi
}

install_mesto() {
    local os build old_build old_version candidate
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

    # The release contains regular files only. Reject unsafe entries before extraction.
    /usr/bin/tar -tf "$stage/$archive" | /usr/bin/awk -v prefix="Mesto-$version/" '
        index($0,prefix)!=1 || /(^|\/)\.\.(\/|$)/ {exit 1}
    ' || fail 'Неожиданные пути в архиве.'
    /usr/bin/tar -tvf "$stage/$archive" | /usr/bin/awk '/^[^d-]/ {exit 1}' || fail 'Неожиданные ссылки в архиве.'
    /usr/bin/ditto -x -k "$stage/$archive" "$stage/unpacked"
    candidate="$stage/unpacked/Mesto-$version/Место.app"
    verify_app "$candidate" || fail 'Не удалось проверить подпись или идентификатор приложения.'
    build=$(field "$candidate" CFBundleVersion)
    [[ "$(field "$candidate" CFBundleShortVersionString)" == "$version" && "$build" =~ ^[0-9]{1,9}$ ]] || fail 'Неверная версия приложения в архиве.'

    /bin/mkdir "$lock" || fail 'Установка уже идёт или папка недоступна.'
    locked=true
    if [[ -e "$target" || -L "$target" ]]; then
        verify_app "$target" || fail 'В ~/Applications уже есть другой объект с именем «Место.app». Он сохранён.'
        old_version=$(field "$target" CFBundleShortVersionString)
        old_build=$(field "$target" CFBundleVersion)
        # Only upgrade known releases of this app, never an unknown or newer version.
        [[ "$old_version" =~ ^1\.[012]$ && "$old_build" =~ ^[0-9]{1,9}$ ]] || fail 'Установленная версия новее или неизвестна. Она сохранена.'
        (( 10#$old_build <= 10#$build )) || fail 'Уже установлена более новая сборка. Она сохранена.'
        check_stopped
        /bin/mv "$target" "$stage/previous.app"
    fi
    /bin/mv "$candidate" "$target"
    printf 'Готово. «Место» %s установлено в ~/Applications.\n' "$version"
    /usr/bin/open "$target" || fail 'Приложение установлено. Проверьте сообщение macOS при открытии через Finder.'
}

install_mesto
