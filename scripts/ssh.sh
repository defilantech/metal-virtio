#!/bin/bash
# ssh into the spike VM. systemd-networkd sends a DUID, not the MAC, so find the lease by
# hostname (set by cloud-init), falling back to the ARP table for the fixed MAC. The leases file
# lists the newest lease first and keeps expired ones, so take the first lease with that name.
set -euo pipefail
cd "$(dirname "$0")/.."
IP=$(awk '
  /^{/ {ip=""; name=""}
  /ip_address=/ {sub(/.*ip_address=/, ""); ip=$0}
  /name=/ && !/ip_address/ {sub(/.*name=/, ""); name=$0}
  /^}/ {if (name == "mvgpu" && first == "") first=ip}
  END {print first}' /var/db/dhcpd_leases 2>/dev/null || true)
if [ -z "$IP" ]; then
  IP=$(arp -an | awk '/52:54:0:4d:56:47/ {gsub(/[()]/, "", $2); print $2; exit}')
fi
if [ -z "$IP" ]; then echo "no address for spike VM yet" >&2; exit 1; fi
# The guest picks its hostname and another VM on the network could answer at the address, so the VM's
# host key is pinned on first use (vm/known_hosts; scripts/setup.sh clears it for a new disk).
exec ssh -q -i vm/id_spike -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=vm/known_hosts \
  -o IdentitiesOnly=yes -o ConnectTimeout=5 -o LogLevel=ERROR "spike@$IP" "$@"
