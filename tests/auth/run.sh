#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h}"
scratch=$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/mesto-auth.XXXXXXXX")
trap '/bin/rm -rf "$scratch"' EXIT
cc=(/usr/bin/clang -isysroot "$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
    -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=13.0)
"${cc[@]}" -arch arm64 -arch x86_64 -fsyntax-only ../../src/ChatGPT.m
"${cc[@]}" -Wno-unused-parameter -framework Cocoa -framework Security test.m -o "$scratch/test"
cd "$scratch"
./test
