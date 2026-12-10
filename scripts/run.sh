#!/bin/bash
# Build, ad-hoc sign (Virtualization entitlement), and boot the spike VM in the foreground.
# Extra args go to `mvgpu-host run` (e.g. --shm-gb 8 --mem-gb 16 --cpus 8).
#
# The guest sees the repo read-only at /mnt/spike and vm/work read-write at /mnt/work (its build output
# and logs; the host only reads them). The host tool and its executor are built outside the repo, so
# nothing the host runs is in a directory the guest can write; mvgpu-host refuses to start otherwise.
set -euo pipefail
cd "$(dirname "$0")/.."
BUILD="$HOME/Library/Caches/metal-virtio/build"
swift build -c release --package-path host --scratch-path "$BUILD" >/dev/null
codesign --force --sign - --entitlements host/vz.entitlements "$BUILD/release/mvgpu-host" 2>/dev/null
mkdir -p vm/work
exec "$BUILD/release/mvgpu-host" run \
  --disk vm/disk.raw --seed vm/seed.iso --efi-vars vm/efi-vars.fd \
  --share "$PWD" --work "$PWD/vm/work" --console vm/console.log "$@"
