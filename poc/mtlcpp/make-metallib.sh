#!/bin/bash
# Builds prebuilt/lib.metallib from tests/lib.metal with Apple's Metal compiler (needs Xcode, not
# just the command line tools). check.sh runs tests/metallib.cpp when the file is there.
set -euo pipefail

main() {
    local here
    here=$(cd "$(dirname "$0")" && pwd)
    mkdir -p "$here/prebuilt"
    xcrun -sdk macosx metal -c "$here/tests/lib.metal" -o "$here/prebuilt/lib.air"
    xcrun -sdk macosx metallib "$here/prebuilt/lib.air" -o "$here/prebuilt/lib.metallib"
    rm -f "$here/prebuilt/lib.air"
    ls -l "$here/prebuilt/lib.metallib"
}

main "$@"
exit $?
