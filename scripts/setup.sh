#!/bin/bash
# Throwaway spike setup: Debian 13 arm64 disk, spike-only ssh key, cloud-init seed ISO.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p vm/seed

IMG_URL="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz"
if [ ! -f vm/disk.raw ]; then
  [ -f vm/debian.tar.xz ] || curl -fL --progress-bar -o vm/debian.tar.xz "$IMG_URL"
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
  - [mkdir, -p, /mnt/spike]
  - [sh, -c, "grep -q virtiofs /etc/fstab || echo 'spike /mnt/spike virtiofs defaults,nofail 0 0' >> /etc/fstab"]
  - [sh, -c, "mountpoint -q /mnt/spike || mount /mnt/spike"]
  - [sh, -c, "echo SPIKE-READY users=\$(getent passwd spike) keys=\$(wc -l < /home/spike/.ssh/authorized_keys) > /dev/hvc0"]
EOF

rm -f vm/seed.iso
hdiutil makehybrid -quiet -o vm/seed.iso -iso -joliet -default-volume-name cidata vm/seed
ls -la vm/disk.raw vm/seed.iso
echo "setup done"
