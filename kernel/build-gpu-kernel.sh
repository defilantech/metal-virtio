#!/bin/bash
# Build an arm64 kernel for container VMs that carry the Metal virtio-gpu device:
# apple/containerization's kernel/config-arm64 (at the tag container 1.8.0 pins), built against the
# source its kernel/Makefile uses, plus the options listed in each fragment file. No patches.
# Modules are off in cz's config, so every option is built in (=y).
# Runs on any arm64 Linux with a native toolchain (the spike VM works).
# Usage: build-gpu-kernel.sh <config-arm64> <outdir> <name> <fragment>...
#   gpu.fragment                              -> plain GPU containers (4K pages)
#   gpu.fragment 16k.fragment                 -> plain GPU containers (16K pages)
#   gpu.fragment k8s-node.fragment            -> Kubernetes node container machines (4K pages)
#   gpu.fragment k8s-node.fragment 16k.fragment -> Kubernetes node container machines (16K pages)
# Fragment lines are kernel config names without the CONFIG_ prefix; prefix with ! to disable.
set -euo pipefail
KVER=${KVER:-6.18.5}
CONFIG=$(realpath "$1"); OUT=$(realpath -m "$2"); NAME=$3; shift 3
WORK=${WORK:-$HOME/kbuild-gpu}
mkdir -p "$WORK" "$OUT"
FRAGS=(); for f in "$@"; do FRAGS+=("$(realpath "$f")"); done
cd "$WORK"
if [ ! -f "linux-$KVER.tar.xz" ]; then
  curl -fsSLo "linux-$KVER.tar.xz.part" "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$KVER.tar.xz"
  curl -fsSLo "sha256sums-$KVER.asc" "https://cdn.kernel.org/pub/linux/kernel/v6.x/sha256sums.asc"
  if [ "${KERNEL_GPG_VERIFY:-0}" = "1" ] || [ -n "${KERNEL_GPG_KEYRING:-}" ]; then
    if [ -n "${KERNEL_GPG_KEYRING:-}" ]; then
      gpgv --keyring "$KERNEL_GPG_KEYRING" "sha256sums-$KVER.asc"
    else
      gpg --verify "sha256sums-$KVER.asc"
    fi
  fi
  want=$(awk -v f="linux-$KVER.tar.xz" '$2 == f {print $1}' "sha256sums-$KVER.asc")
  got=$(sha256sum "linux-$KVER.tar.xz.part" | awk '{print $1}')
  if [ -z "$want" ] || [ "$want" != "$got" ]; then echo "linux-$KVER.tar.xz does not match sha256sums.asc" >&2; exit 1; fi
  mv "linux-$KVER.tar.xz.part" "linux-$KVER.tar.xz"
fi
[ -d "linux-$KVER" ] || tar -xf "linux-$KVER.tar.xz"
cd "linux-$KVER"
prev_ps=""
[ -f .config ] && prev_ps=$(grep -E '^CONFIG_ARM64_(4K|16K|64K)_PAGES=y' .config || true)
cp "$CONFIG" .config
OPTS=$(grep -h -v -E '^\s*(#|$)' "${FRAGS[@]}")
while IFS= read -r o; do
  [ -n "$o" ] || continue
  case "$o" in
    !*) ./scripts/config --disable "${o#!}" ;;
    *)  ./scripts/config --enable "$o" ;;
  esac
done <<< "$OPTS"
make ARCH=arm64 olddefconfig >/dev/null
missing=0
while IFS= read -r o; do
  [ -n "$o" ] || continue
  case "$o" in
    !*)
      opt=${o#!}
      if grep -q "^CONFIG_$opt=" .config; then
        echo "CONFIG_$opt is still set" >&2
        missing=1
      fi
      ;;
    *)
      grep -q "^CONFIG_$o=y" .config || { echo "CONFIG_$o did not stick" >&2; missing=1; }
      ;;
  esac
done <<< "$OPTS"
[ $missing -eq 0 ] || exit 1
cur_ps=$(grep -E '^CONFIG_ARM64_(4K|16K|64K)_PAGES=y' .config || true)
if [ -n "$prev_ps" ] && [ "$prev_ps" != "$cur_ps" ]; then
  make ARCH=arm64 clean >/dev/null
fi
make ARCH=arm64 -j"$(nproc)" Image
cp arch/arm64/boot/Image "$OUT/vmlinux-arm64-$NAME"
cp .config "$OUT/config-arm64-$NAME"
echo "built $OUT/vmlinux-arm64-$NAME ($KVER)"
