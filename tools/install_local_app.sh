#!/bin/sh
# Install the locally built dist/dcad-macos-<arch>.app.zip and launch it.
#
# This is the cheap half of `mise run app`: the package task already produced
# the zip and is skipped when nothing changed, but installing and relaunching
# still has to happen every time.
#
# Usage: tools/install_local_app.sh [--no-open]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

case "$(uname -s)" in
    Darwin) ;;
    *)
        echo "local app installation only supports macOS" >&2
        exit 1
        ;;
esac

case "$(uname -m)" in
    arm64) TARGET=dcad-macos-arm64 ;;
    x86_64) TARGET=dcad-macos-x86_64 ;;
    *)
        echo "unsupported macOS architecture: $(uname -m)" >&2
        exit 1
        ;;
esac

ZIP="$ROOT/dist/$TARGET.app.zip"
NO_OPEN=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-open) NO_OPEN=1 ;;
        -h|--help)
            sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

if [ ! -f "$ZIP" ]; then
    echo "missing $ZIP; run 'mise run package' first" >&2
    exit 1
fi

DCAD_NO_OPEN="$NO_OPEN" DCAD_ZIP="$ZIP" "$ROOT/tools/install_macos_app.sh"
