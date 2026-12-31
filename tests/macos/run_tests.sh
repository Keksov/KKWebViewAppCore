#!/bin/sh
# run_tests.sh [scenario ...]
# Everything that can be checked on a Mac without a person, side by side, in under a minute.
# Run build/macos_arm64/build_app.sh first. Works over ssh while the screen is locked; test
# windows flash up when it is not. "dev" is not run by default: it opens Terminal windows.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
shell="$root/src/unix/shell"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

clang -O2 -Wall -I"$shell" "$here/../unix/process_test.c" "$shell/AppProcess.c" -o "$work/process_test"
clang -O2 -Wall -fobjc-arc "$here/windows.m" -framework Cocoa -o "$work/windows"

"$work/process_test" > "$work/process.txt" 2>&1 &
process=$!
"$root/build/macos_arm64/bin/AppMain.app/Contents/MacOS/AppMain" --test-remap > "$work/remap.txt" 2>&1 &
remap=$!
bad=0
python3 "$here/app_test.py" "$work" "$@" || bad=1
wait $process || bad=1
wait $remap || bad=1
cat "$work/process.txt" "$work/remap.txt"
# --test-remap ends with 0 whatever it finds: "TOTAL: 6/6 passed" is the answer.
total=$(tail -1 "${TMPDIR:-/tmp}/appcore-remap-test.log")
echo "remap $total"
echo "$total" | grep -Eq '^TOTAL: ([1-9][0-9]*)/\1 passed$' || bad=1
[ $bad = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit $bad
