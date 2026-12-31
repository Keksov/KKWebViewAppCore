#!/bin/sh
# run_tests.sh [scenario ...]
# Everything that can be checked on Linux without a person, side by side, in about a minute; no
# display is needed. Run build/linux_x86_64/build_app.sh first. Needs:
#   sudo apt install xvfb xfwm4 dbus xdotool wmctrl x11-utils x11-xserver-utils imagemagick xfce4-terminal
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
shell="$root/src/unix/shell"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

gcc -O2 -Wall -Wno-format-truncation -I"$shell" "$here/../unix/process_test.c" "$shell/AppProcess.c" -o "$work/process_test"
"$work/process_test" > "$work/process.txt" 2>&1 &
process=$!
bad=0
TMPDIR="$work" "$root/build/linux_x86_64/bin/AppMain" --test-remap || bad=1
python3 "$here/app_test.py" "$@" || bad=1
wait $process || bad=1
cat "$work/process.txt"
# --test-remap ends with 0 whatever it finds: "TOTAL: 6/6 passed" is the answer.
total=$(tail -1 "$work/appcore-remap-test.log")
echo "remap $total"
echo "$total" | grep -Eq '^TOTAL: ([1-9][0-9]*)/\1 passed$' || bad=1
[ $bad = 0 ] && echo "ALL PASSED" || echo "FAILED"
exit $bad
