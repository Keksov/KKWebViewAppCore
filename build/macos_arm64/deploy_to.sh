#!/bin/sh
# deploy_to.sh <server folder>
# Puts the built app next to app.cfg / AppCore.ini / AppCore.ico, under the name from
# AppCore.ini and with that icon: "<AppTitle>.app". Quit the running app first.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
source="$here/bin/AppMain.app"
[ $# -eq 1 ] && [ -d "$1" ] || { echo "Usage: deploy_to.sh <server folder>" >&2; exit 2; }
[ -d "$source" ] || { echo "ERROR: run build_app.sh first." >&2; exit 1; }
target=$(cd "$1" && pwd)

title=
if [ -f "$target/AppCore.ini" ]; then
    title=$(tr -d '\r' < "$target/AppCore.ini" |
        sed -n 's/^[[:space:]]*AppTitle[[:space:]]*=[[:space:]]*//p' |
        head -1 | sed 's/[[:space:]]*$//')
fi
title=${title:-AppCore}
app="$target/$(printf %s "$title" | tr '/:' '--').app"
if pgrep -qf "$app/Contents/MacOS/AppMain"; then
    echo "ERROR: it is running, quit it first: $app" >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ditto "$source" "$work/a.app"
plist="$work/a.app/Contents/Info.plist"
# An id of its own per deployment keeps the storage of the pages and the permissions apart.
id="local.appcore.$(printf %s "$title" | shasum | cut -c1-12)"
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleName -string "$title" "$plist"
plutil -replace CFBundleDisplayName -string "$title" "$plist"
if [ -f "$target/AppCore.ico" ]; then
    set="$work/AppCore.iconset"
    mkdir "$set"
    for size in 16 32 128 256 512; do
        double=$((size * 2))
        sips -s format png -z $size $size "$target/AppCore.ico" \
            --out "$set/icon_${size}x$size.png" >/dev/null
        sips -s format png -z $double $double "$target/AppCore.ico" \
            --out "$set/icon_${size}x$size@2x.png" >/dev/null
    done
    iconutil -c icns "$set" -o "$work/a.app/Contents/Resources/AppCore.icns"
    plutil -replace CFBundleIconFile -string AppCore "$plist"
fi
codesign --force --sign - "$work/a.app"
rm -rf "$app"
ditto "$work/a.app" "$app"
echo "Deployed: $app"
