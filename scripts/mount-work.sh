#!/bin/bash
# Makes sure the guest has /mnt/work (the read-write share for its output) mounted: VMs set up before it
# existed have only /mnt/spike in their fstab. Run on the host with the VM up.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/ssh.sh "mountpoint -q /mnt/work || { sudo mkdir -p /mnt/work && sudo mount -t virtiofs work /mnt/work; }"
