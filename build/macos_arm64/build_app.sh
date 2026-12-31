#!/bin/sh
# Builds bin/AppMain.app. Deploys nowhere: see deploy_to.sh.
# FPC_EXE overrides the compiler (default: fpc from PATH, e.g. `brew install fpc`).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
. "$here/env.sh"
fpc=${FPC_EXE:-fpc}

if ! command -v "$fpc" >/dev/null; then
    echo "ERROR: Free Pascal not found. Install it: brew install fpc (or set FPC_EXE)." >&2
    exit 1
fi
[ -f "$here/obj/libwebview.a" ] || "$here/build_webview.sh"
mkdir -p "$here/obj" "$here/dcu" "$here/bin"

echo "Compiling the native shell ..."
for file in darwin/shell/AppShell.m unix/shell/AppProcess.c; do
    name=$(basename "$file")
    clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter $ARCH_FLAGS -I"$root/src/unix/shell" \
        -c "$root/src/$file" -o "$here/obj/${name%.*}.o"
done
rm -f "$here/obj/libappshell.a"
ar rcs "$here/obj/libappshell.a" "$here/obj/AppShell.o" "$here/obj/AppProcess.o"

echo "Compiling AppCore ..."
# src/unix first: its PatientDeadline replaces the Windows one. Messages 4104 and 4105 are
# off: Unicode strings meet the ANSI (here UTF-8) RTL on every line that touches a file name.
# libclang_rt.osx.a is what @available compiles to; clang adds it itself, FPC does not.
# -no_fixup_chains: FPC packs its table of thread variables, and the new Apple linker accepts
# unaligned pointers only in the older format.
"$fpc" -Tdarwin -Paarch64 -O2 -Xs -vew -vm4104,4105 -WM$MIN_MACOS -XR"$(xcrun --show-sdk-path)" \
    -k-no_fixup_chains -k"$(clang -print-resource-dir)/lib/darwin/libclang_rt.osx.a" \
    -Fu"$root/src/unix" -Fu"$root/src" -Fl"$here/obj" \
    -FU"$here/dcu" -FE"$here/bin" -oAppMain "$root/src/unix/AppMainUnix.pas"

app="$here/bin/AppMain.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
mv "$here/bin/AppMain" "$app/Contents/MacOS/AppMain"
sed "s/@MIN_MACOS@/$MIN_MACOS/" "$here/Info.plist.in" > "$app/Contents/Info.plist"
cp "$here/self-update.sh" "$app/Contents/Resources/"
codesign --force --sign - "$app"
echo "Build successful: $app"
