#!/bin/sh
# Builds libwebview.a from the webview library. Once, unless its sources change.
# The folder webview/ is not tracked here; when it is missing, the pinned upstream commit
# is fetched. The AppCore patches to that library concern Windows only.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
. "$here/env.sh"

if [ ! -f "$root/webview/core/src/webview.cc" ]; then
    echo "Fetching webview $WEBVIEW_COMMIT ..."
    git init -q "$root/webview"
    git -C "$root/webview" fetch -q --depth 1 https://github.com/webview/webview.git "$WEBVIEW_COMMIT"
    git -C "$root/webview" checkout -q FETCH_HEAD
fi

mkdir -p "$here/obj"
echo "Compiling libwebview.a ..."
g++ -std=c++14 -O2 -Wall -Wno-deprecated-declarations -DWEBVIEW_STATIC -DWEBVIEW_GTK \
    -I"$root/webview/core/include" $(pkg-config --cflags $PACKAGES) \
    -c "$root/webview/core/src/webview.cc" -o "$here/obj/webview.o"
rm -f "$here/obj/libwebview.a"
ar rcs "$here/obj/libwebview.a" "$here/obj/webview.o"
echo "Build successful: $here/obj/libwebview.a"
