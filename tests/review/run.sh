#!/bin/zsh -f
set -euo pipefail
cd "${0:A:h}"
src="${1:-$PWD/../../src}"
stage=$(mktemp -d "$PWD/.review-XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
export TMPDIR="$stage/"
export MESTO_FIXTURE="$stage/fixture"
export MESTO_OUTPUT="$stage/output"
app="$stage/ReviewTest.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$MESTO_FIXTURE/fixture-home/Library/Caches/com.openai.chat"
cp "$src/report.html" "$app/Resources/"
/usr/bin/python3 - "$src" "$stage" <<'PY'
from pathlib import Path
import sys
source,stage=map(Path,sys.argv[1:])
# Use a synthetic capacity instead of diskutil or the mounted data volume.
scan=(source/'Scan.m').read_text()
start=scan.index('static NSDictionary *disk(')
end=scan.index('static NSString *compact(')
scan=scan[:start]+'''NSDictionary *capacity(void) {
    return @{@"total":@500000000000,@"free":@87000000000};
}
'''+scan[end:]
assert 'NSHomeDirectory()' in scan and 'dataVolume;' in scan
scan=scan.replace('NSHomeDirectory()', '@"/fixture-home"').replace('?: dataVolume;', '?: nil;')
scan=scan.replace('static NSString * const dataVolume=@"/System/Volumes/Data";', '')
assert '/System/Volumes/Data' not in scan and 'diskutil' not in scan
(stage/'TestScan.m').write_text(scan)
PY
/usr/bin/clang -isysroot "$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" -fobjc-arc -Wall -Werror -mmacosx-version-min=13.0 -I "$src" -DMESTO_FIXTURE=1 -framework Cocoa "$stage/TestScan.m" review-test.m -o "$app/MacOS/ReviewTest"
dd if=/dev/zero of="$MESTO_FIXTURE/fixture-home/Library/Caches/com.openai.chat/private-file" bs=1000000 count=50 2>/dev/null
"$app/MacOS/ReviewTest"
