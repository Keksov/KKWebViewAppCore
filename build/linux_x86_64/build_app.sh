#!/bin/sh
# Builds bin/AppMain. Deploys nowhere: see deploy_to.sh.
# FPC_EXE overrides the compiler (default: the one of the KKMindWave workspace, else fpc from PATH).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
. "$here/env.sh"
fpc=${FPC_EXE:-$root/../../KKMindWave/VendorsCore/fpc/fpc-main/bin/x86_64-linux/fpc}
[ -n "${FPC_EXE:-}" ] || [ -x "$fpc" ] || fpc=fpc

if ! command -v "$fpc" >/dev/null; then
    echo "ERROR: Free Pascal not found. Set FPC_EXE to the path of fpc." >&2
    exit 1
fi
[ -f "$here/obj/libwebview.a" ] || "$here/build_webview.sh"
mkdir -p "$here/obj" "$here/dcu" "$here/bin"

echo "Compiling the native shell ..."
for file in linux/shell/AppShell.c unix/shell/AppProcess.c; do
    name=$(basename "$file" .c)
    gcc -std=gnu11 -O2 -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -Wno-format-truncation \
        -I"$root/src/unix/shell" $(pkg-config --cflags $PACKAGES) \
        -c "$root/src/$file" -o "$here/obj/$name.o"
done
rm -f "$here/obj/libappshell.a"
ar rcs "$here/obj/libappshell.a" "$here/obj/AppShell.o" "$here/obj/AppProcess.o"

echo "Compiling AppCore ..."
# A compiler that lies in a tree of its own, without an fpc.cfg, has to be told where its units are.
units=$(cd "$(dirname "$(command -v "$fpc")")/../.." && pwd)/units/x86_64-linux
set --
if [ -d "$units/rtl" ]; then
    set -- -n
    for name in rtl rtl-objpas rtl-unicode rtl-generics pthreads fcl-base; do
        set -- "$@" "-Fu$units/$name"
    done
fi
for flag in $(pkg-config --libs-only-L --libs-only-l $PACKAGES); do
    set -- "$@" "-k$flag"
done
set -- "$@" -k-lgcc_s
# src/unix first: its PatientDeadline replaces the Windows one. Messages 4104 and 4105 are
# off: Unicode strings meet the ANSI (here UTF-8) RTL on every line that touches a file name.
# The last two folders hold libc and libstdc++: FPC calls the linker itself, without gcc.
"$fpc" "$@" -Tlinux -Px86_64 -O2 -Xs -vew -vm4104,4105 \
    -Fu"$root/src/unix" -Fu"$root/src" -Fl"$here/obj" \
    -Fl"$(dirname "$(gcc -print-file-name=libc.so)")" -Fl"$(dirname "$(gcc -print-file-name=libstdc++.so)")" \
    -FU"$here/dcu" -FE"$here/bin" -oAppMain "$root/src/unix/AppMainUnix.pas"
echo "Build successful: $here/bin/AppMain"
