#!/bin/sh
# Build and install the macOS dcad.app locally, without a CI round-trip.
#
# This mirrors the release packaging path: release GUI -> relocated rpaths ->
# embedded resource stage -> signed .app -> zip -> install. It is the fast way
# to try a change end to end; CI remains the source of the published assets.
#
# Usage: tools/build_local_app.sh [--no-install] [--no-open] [--skip-build]
#                                [--debug]
#
#   --no-install  build dist/dcad-macos-<arch>.app.zip but keep the old app
#   --no-open     install without launching dcad
#   --skip-build  package the existing build/resource-stage (used by
#                 `mise run release` after tests/run.sh already built it)
#   --debug       package a debug GUI instead of a release GUI
#
# DCAD_VERSION overrides the bundle version (default 0.1.0-local).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

INSTALL=1
OPEN=1
SKIP_BUILD=0
BUILD_TYPE=release

while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-install) INSTALL=0 ;;
        --no-open) OPEN=0 ;;
        --skip-build) SKIP_BUILD=1 ;;
        --debug) BUILD_TYPE=debug ;;
        -h|--help)
            sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

case "$(uname -s)" in
    Darwin) ;;
    *)
        echo "local app packaging only supports macOS" >&2
        echo "use 'mise run check' or 'mise run release' on this platform" >&2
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

VERSION=${DCAD_VERSION:-0.1.0-local}
ZIP="$ROOT/dist/$TARGET.app.zip"

for tool in dub python3 codesign; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "required command not found: $tool" >&2
        exit 1
    }
done

if [ "$SKIP_BUILD" = "0" ]; then
    ./tools/check_opencode_pin.sh

    echo "==> Building GUI ($BUILD_TYPE)"
    dub build :gui --build="$BUILD_TYPE"

    # The .app resolves OCCT/GLFW from Contents/Resources/lib. Give the
    # checkout binary the private rpaths before build_resources copies it.
    python3 tools/relocate_macos.py

    echo "==> Building script host (bundled plugins use it)"
    dub build :script-host-smoke --build="$BUILD_TYPE"

    echo "==> Staging embedded resources"
    DCAD_EMBED_RESOURCES=1 python3 tools/build_resources.py
fi

test -x build/resource-stage/dcad-gui || {
    echo "missing build/resource-stage/dcad-gui; run without --skip-build" >&2
    exit 1
}

echo "==> Packaging $TARGET"
mkdir -p dist
python3 tools/package_release.py "$TARGET" --out dist --version "$VERSION"

test -f "$ZIP" || {
    echo "packaging did not produce $ZIP" >&2
    exit 1
}

if [ "$INSTALL" = "0" ]; then
    echo "Built: $ZIP"
    exit 0
fi

if [ "$OPEN" = "1" ]; then
    DCAD_NO_OPEN=0 DCAD_ZIP="$ZIP" ./tools/install_macos_app.sh
else
    DCAD_NO_OPEN=1 DCAD_ZIP="$ZIP" ./tools/install_macos_app.sh
fi
