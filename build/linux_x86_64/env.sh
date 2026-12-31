# Shared by the build scripts.
WEBVIEW_COMMIT=cbbdee44afff22867de9fd88a9fc8350d9bdd399
PACKAGES="gtk+-3.0 webkit2gtk-4.1 x11"
if ! pkg-config --exists $PACKAGES; then
    echo "ERROR: GTK 3 or WebKitGTK 4.1 development files not found. Install them:" >&2
    echo "  sudo apt install build-essential git pkg-config libgtk-3-dev libwebkit2gtk-4.1-dev" >&2
    exit 1
fi
