#!/bin/sh
# deploy_to.sh <server folder>
# Puts the built AppMain next to app.cfg / AppCore.ini / AppCore.ico and an entry with that name
# and icon into the applications menu. Quit the running app first.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
source="$here/bin/AppMain"
[ $# -eq 1 ] && [ -d "$1" ] || { echo "Usage: deploy_to.sh <server folder>" >&2; exit 2; }
[ -x "$source" ] || { echo "ERROR: run build_app.sh first." >&2; exit 1; }
target=$(cd "$1" && pwd -P)

title=
if [ -f "$target/AppCore.ini" ]; then
    title=$(tr -d '\r' < "$target/AppCore.ini" |
        sed -n 's/^[[:space:]]*AppTitle[[:space:]]*=[[:space:]]*//p' |
        head -1 | sed 's/[[:space:]]*$//')
fi
title=${title:-AppCore}
# A new file moved over the old one: a running program keeps its own.
cp "$source" "$target/AppMain.new"
mv -f "$target/AppMain.new" "$target/AppMain"

# The same id as in AppShell.c (ac_init): it ties the window to this entry.
id="appcore-$(printf %s "$title" | sha1sum | cut -c1-12)"
data=${XDG_DATA_HOME:-$HOME/.local/share}
mkdir -p "$data/applications"
icon=
if [ -f "$target/AppCore.ico" ]; then
    mkdir -p "$data/icons/hicolor/128x128/apps"
    icon="$data/icons/hicolor/128x128/apps/$id.png"
    "$target/AppMain" --icon-png "$target/AppCore.ico" "$icon" || icon=
fi
# In Exec a quoted path has \ " ` $ escaped, the backslash itself twice more, and % doubled.
path=$(printf %s "$target/AppMain" | sed 's/[\\"`$]/\\&/g; s/\\/\\\\/g; s/%/%%/g')
{
    echo "[Desktop Entry]"
    echo "Type=Application"
    echo "Name=$title"
    echo "Exec=\"$path\""
    [ -z "$icon" ] || echo "Icon=$id"
    echo "StartupWMClass=$id"
    echo "Categories=Utility;"
} > "$data/applications/$id.desktop"
command -v update-desktop-database >/dev/null && update-desktop-database -q "$data/applications" || true
echo "Deployed: $target/AppMain, menu entry: $data/applications/$id.desktop"
