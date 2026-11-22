#!/bin/bash
# Inside the Mac node container machine, as root: join an existing microk8s cluster as a worker.
#   sudo k8s/join/join-worker.sh
# Reads the join command from .join next to this script (written there by the Mac without being
# printed; see README.md), deletes it, and joins. A token is never echoed.
#
# Then points the kubelet at /etc/resolv.conf: after the join it uses the cluster's
# /run/systemd/resolve/resolv.conf, which this image doesn't have (no systemd-resolved), and no
# pod sandbox can start ("open /run/systemd/resolve/resolv.conf: no such file or directory").
set -euo pipefail
F="$(cd "$(dirname "$0")" && pwd)/.join"
read -r cmd < "$F"
rm -f -- "${F:?}"
url=$(printf "%s\n" "$cmd" | awk '{print $3}')
[ -n "$url" ] || { echo "no join address in the file" >&2; exit 1; }
/snap/bin/microk8s join "$url" --worker

ARGS=/var/snap/microk8s/current/args/kubelet
if grep -q -- "--resolv-conf=/run/systemd/resolve/resolv.conf" "$ARGS" && [ ! -e /run/systemd/resolve/resolv.conf ]; then
  sed -i 's#--resolv-conf=/run/systemd/resolve/resolv.conf#--resolv-conf=/etc/resolv.conf#' "$ARGS"
  snap restart microk8s.daemon-kubelite
  echo "kubelet now uses /etc/resolv.conf"
fi
