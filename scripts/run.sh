#!/bin/bash
# Build, ad-hoc sign (Virtualization entitlement), and boot the spike VM in the foreground.
# Extra args go to `mvgpu-host run` (e.g. --shm-gb 64 --mem-gb 12).
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --package-path host >/dev/null
codesign --force --sign - --entitlements host/vz.entitlements host/.build/release/mvgpu-host 2>/dev/null
exec host/.build/release/mvgpu-host run \
  --disk vm/disk.raw --seed vm/seed.iso --efi-vars vm/efi-vars.fd \
  --share "$PWD" --console vm/console.log "$@"
