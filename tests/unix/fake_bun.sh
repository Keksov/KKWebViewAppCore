#!/bin/sh
# Stands in for bun: "run build" leaves a mark, "run start" and "run dev" serve the test page.
here=$(cd "$(dirname "$0")" && pwd)
case "$2" in
    build)
        echo "building in $(pwd)"
        [ -f fail-build ] && exit 3
        echo built > built.txt ;;
    start|dev)
        [ -f fail-start ] && { echo "no database"; exit 5; }
        shift 2
        [ "${1:-}" = -- ] && PORT=$3
        export PORT
        exec python3 -I "$here/server.py" ;;
esac
