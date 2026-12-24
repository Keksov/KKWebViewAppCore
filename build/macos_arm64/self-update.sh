#!/bin/sh
# self-update.sh <new AppMain.app> <installed .app>
# Exit code 0: the program inside the installed .app was replaced; 1: nothing to do or failed,
# the installed .app is untouched. Its name, icon and bundle id stay.
set -eu
new=$1
app=$2
if [ "$new" -ef "$app" ]; then exit 1; fi
[ -n "$(find "$new/Contents/MacOS/AppMain" -newer "$app/Contents/MacOS/AppMain")" ] || exit 1

staged="$app.new"
old="$app.old"
rm -rf "$staged" "$old"
trap 'rm -rf "$staged"' EXIT
ditto "$app" "$staged"
# A new file each time: macOS remembers the signature of the old one by its inode.
rm -f "$staged/Contents/MacOS/AppMain" "$staged/Contents/Resources/self-update.sh"
cp "$new/Contents/MacOS/AppMain" "$staged/Contents/MacOS/"
cp "$new/Contents/Resources/self-update.sh" "$staged/Contents/Resources/"
codesign --force --sign - "$staged" 2>/dev/null || exit 1
codesign --verify "$staged" || exit 1
# Its time says which build it is. With the time of the copy, a source whose clock is ahead would
# be "newer" again at the next start, and the app would restart itself in a loop.
touch -r "$new/Contents/MacOS/AppMain" "$staged/Contents/MacOS/AppMain"
mv "$app" "$old" || exit 1
mv "$staged" "$app" || { mv "$old" "$app"; exit 1; }
rm -rf "$old" || true
