#!/bin/bash
# Throwaway spike setup: Debian 13 arm64 disk, spike-only ssh key, cloud-init seed ISO.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p vm/seed

IMG_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz"
if [ ! -f vm/disk.raw ]; then
  if [ ! -f vm/debian.tar.xz ]; then
    # Verified against Debian's own SHA512SUMS for the same directory ("latest" moves, so a fixed hash
    # would go stale; this still catches a corrupt or substituted download).
    curl -fL --progress-bar -o vm/debian.tar.xz.part "$IMG_URL"
    want=$(curl -fsSL "${IMG_URL%/*}/SHA512SUMS" | awk -v f="${IMG_URL##*/}" '$2 == f {print $1}')
    got=$(shasum -a 512 vm/debian.tar.xz.part | awk '{print $1}')
    if [ -z "$want" ] || [ "$want" != "$got" ]; then echo "the Debian image does not match SHA512SUMS" >&2; exit 1; fi
    mv vm/debian.tar.xz.part vm/debian.tar.xz
  fi
  : > vm/known_hosts   # a new disk has new host keys (scripts/ssh.sh pins them on first use)
  tar -xJf vm/debian.tar.xz -C vm   # yields vm/disk.raw
  # grow sparse to 20G; cloud-init growpart expands the root partition on first boot
  dd if=/dev/zero of=vm/disk.raw bs=1 count=0 seek=20g 2>/dev/null
fi

[ -f vm/id_spike ] || ssh-keygen -q -t ed25519 -N "" -C mvgpu-spike -f vm/id_spike

cat > vm/seed/meta-data <<EOF
instance-id: mvgpu-spike-$(date +%s)
local-hostname: mvgpu
EOF

cat > vm/seed/user-data <<EOF
#cloud-config
output: {all: '| tee -a /var/log/cloud-init-output.log /dev/hvc0'}
users:
  - name: spike
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat vm/id_spike.pub)
package_update: true
packages: [gcc, make, libc6-dev]
runcmd:
  - [sh, -c, "usermod -aG render,video spike || true"]
  - [mkdir, -p, /mnt/spike, /mnt/work]
  - [sh, -c, "grep -q virtiofs /etc/fstab || echo 'spike /mnt/spike virtiofs defaults,nofail 0 0' >> /etc/fstab"]
  - [sh, -c, "mountpoint -q /mnt/spike || mount /mnt/spike"]
  - [sh, -c, "grep -q ' /mnt/work ' /etc/fstab || echo 'work /mnt/work virtiofs defaults,nofail 0 0' >> /etc/fstab"]
  - [sh, -c, "mountpoint -q /mnt/work || mount /mnt/work"]
  - [sh, -c, "echo SPIKE-READY users=\$(getent passwd spike) keys=\$(wc -l < /home/spike/.ssh/authorized_keys) > /dev/hvc0"]
EOF

rm -f vm/seed.iso
hdiutil makehybrid -quiet -o vm/seed.iso -iso -joliet -default-volume-name cidata vm/seed
ls -la vm/disk.raw vm/seed.iso
echo "setup done"
