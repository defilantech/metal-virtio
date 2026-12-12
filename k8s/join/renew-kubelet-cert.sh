#!/bin/bash
# On the Mac: renew a joined Mac worker node's kubelet serving certificate via Kubernetes's CSR API
# (kubernetes.io/kubelet-serving), keeping every IP address the machine has had in its SANs.
#
# Why: after a Mac reboot, a container machine can come back with a different vmnet DHCP address.
# The node re-registers and pods serve, but /var/snap/microk8s/current/certs/kubelet.crt still
# names only the previous address, so kubectl logs, exec and port-forward fail with x509 errors.
#
# Usage:
#   k8s/join/renew-kubelet-cert.sh [--node <k8s-node>] [--force] <machine-name> [extra-ip...]
#
# Environment:
#   CONTAINER   container CLI path (default: container)
#   KUBECTL     kubectl CLI path (default: kubectl)
set -euo pipefail

CONTAINER=${CONTAINER:-container}
KUBECTL=${KUBECTL:-kubectl}
K8S_NODE=""
FORCE=0

usage() {
  echo "Usage: $0 [--node <k8s-node>] [--force] <machine-name> [extra-ip...]" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --node)
      [ $# -ge 2 ] || { usage; exit 1; }
      K8S_NODE=$2
      shift 2
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage
      exit 1
      ;;
    *)
      break
      ;;
  esac
done

[ $# -ge 1 ] || { usage; exit 1; }
NODE=$1
shift
EXTRA_IPS=("$@")
K8S_NODE=${K8S_NODE:-$NODE}

valid_name='^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'
valid_ip='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
[[ "$NODE" =~ $valid_name ]] || { echo "invalid machine name: $NODE" >&2; exit 1; }
[[ "$K8S_NODE" =~ $valid_name ]] || { echo "invalid node name: $K8S_NODE" >&2; exit 1; }
for ip in "${EXTRA_IPS[@]+"${EXTRA_IPS[@]}"}"; do
  [[ "$ip" =~ $valid_ip ]] || { echo "invalid IPv4 address: $ip" >&2; exit 1; }
done

for bin in "$CONTAINER" "$KUBECTL" openssl; do
  command -v "$bin" >/dev/null 2>&1 || { echo "missing required command: $bin" >&2; exit 1; }
done

TMP=$(mktemp -d)
CSR_NAME=""
cleanup() {
  if [ -n "$CSR_NAME" ]; then
    "$KUBECTL" delete csr "$CSR_NAME" --ignore-not-found >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# Extract Subject Alternative Name entries from a certificate in a way that works with both
# macOS LibreSSL (/usr/bin/openssl) and OpenSSL 3+.
extract_sans() {
  openssl x509 -in "$1" -noout -text 2>/dev/null \
    | awk '/X509v3 Subject Alternative Name:/ {
        if (getline > 0) {
          n = split($0, a, ",")
          for (i = 1; i <= n; i++) {
            gsub(/^[ \t]+|[ \t]+$/, "", a[i])
            if (a[i] != "") print a[i]
          }
        }
      }'
}

# Current IP: prefer the guest's default-route source IP (avoids Calico/CNI interfaces); fall back
# to the Kubernetes Node InternalIP if needed.
CUR_IP=$("$CONTAINER" machine run -n "$NODE" -- ip -4 -o route get 1.1.1.1 2>/dev/null \
  | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')
if [ -z "$CUR_IP" ]; then
  CUR_IP=$("$KUBECTL" get node "$K8S_NODE" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
fi
[[ "$CUR_IP" =~ $valid_ip ]] || { echo "could not determine IPv4 address for machine $NODE" >&2; exit 1; }

# Pull the existing public cert (private key stays inside the VM) and collect its SANs.
CERT_PATH=/var/snap/microk8s/current/certs/kubelet.crt
KEY_PATH=/var/snap/microk8s/current/certs/kubelet.key
"$CONTAINER" machine run -n "$NODE" -- sudo cat "$CERT_PATH" > "$TMP/old.crt"

DNS_LIST=()
IP_LIST=()

add_dns() {
  local val=$1 item
  for item in "${DNS_LIST[@]+"${DNS_LIST[@]}"}"; do
    [ "$item" = "$val" ] && return 0
  done
  DNS_LIST+=("$val")
}

add_ip() {
  local val=$1 item
  for item in "${IP_LIST[@]+"${IP_LIST[@]}"}"; do
    [ "$item" = "$val" ] && return 0
  done
  IP_LIST+=("$val")
}

has_ip() {
  local needle=$1 item
  for item in "${IP_LIST[@]+"${IP_LIST[@]}"}"; do
    [ "$item" = "$needle" ] && return 0
  done
  return 1
}

add_dns "$K8S_NODE"
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  case "$entry" in
    DNS:*)
      host=${entry#DNS:}
      [[ "$host" =~ $valid_name ]] && add_dns "$host"
      ;;
    "IP Address:"*)
      ip=${entry#IP Address:}
      [[ "$ip" =~ $valid_ip ]] && add_ip "$ip"
      ;;
  esac
done < <(extract_sans "$TMP/old.crt")

need_renew=$FORCE
if ! has_ip "$CUR_IP"; then
  need_renew=1
fi
for ip in "${EXTRA_IPS[@]+"${EXTRA_IPS[@]}"}"; do
  if ! has_ip "$ip"; then
    need_renew=1
  fi
done

if [ "$need_renew" -eq 0 ]; then
  echo "kubelet.crt on $NODE already covers $CUR_IP (pass --force to reissue)"
  exit 0
fi

add_ip "$CUR_IP"
for ip in "${EXTRA_IPS[@]+"${EXTRA_IPS[@]}"}"; do
  add_ip "$ip"
done

SAN_PARTS=()
for host in "${DNS_LIST[@]}"; do
  SAN_PARTS+=("DNS:${host}")
done
for ip in "${IP_LIST[@]}"; do
  SAN_PARTS+=("IP:${ip}")
done
SAN_EXT=$(IFS=,; printf '%s' "${SAN_PARTS[*]}")

echo "requesting kubelet-serving cert for $K8S_NODE with SANs: $SAN_EXT"

# Generate the CSR inside the VM so kubelet.key never leaves it. Every argument has no spaces
# because container machine run re-splits arguments inside the guest.
"$CONTAINER" machine run -n "$NODE" -- sudo openssl req -new \
  -key "$KEY_PATH" \
  -subj "/CN=system:node:${K8S_NODE}/O=system:nodes" \
  -addext "subjectAltName=${SAN_EXT}" > "$TMP/kubelet.csr"

openssl req -in "$TMP/kubelet.csr" -noout -verify >/dev/null 2>&1 \
  || { echo "generated CSR failed verification" >&2; exit 1; }

if openssl req -in "$TMP/kubelet.csr" -noout -text | grep -q 'Public Key Algorithm: rsaEncryption'; then
  USAGES='["digital signature", "key encipherment", "server auth"]'
else
  USAGES='["digital signature", "server auth"]'
fi

CSR_NAME="kubelet-serving-${K8S_NODE}-$(date +%s)-$$"
CSR_B64=$(openssl base64 -A < "$TMP/kubelet.csr")

"$KUBECTL" apply -f - <<EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: ${CSR_NAME}
spec:
  request: ${CSR_B64}
  signerName: kubernetes.io/kubelet-serving
  usages: ${USAGES}
EOF

"$KUBECTL" certificate approve "$CSR_NAME"

CERT_B64=""
for _ in $(seq 1 30); do
  CERT_B64=$("$KUBECTL" get csr "$CSR_NAME" -o jsonpath='{.status.certificate}')
  [ -n "$CERT_B64" ] && break
  sleep 1
done
[ -n "$CERT_B64" ] || { echo "timed out waiting for CSR $CSR_NAME to be signed" >&2; exit 1; }

printf '%s' "$CERT_B64" | openssl base64 -d -A > "$TMP/kubelet.crt"
NEW_SANS=$(extract_sans "$TMP/kubelet.crt")
grep -Fxq "IP Address:${CUR_IP}" <<< "$NEW_SANS" \
  || { echo "signed cert does not contain IP Address:${CUR_IP}" >&2; exit 1; }

"$CONTAINER" machine run -i -n "$NODE" -- sudo dd of="${CERT_PATH}.new" status=none < "$TMP/kubelet.crt"
"$CONTAINER" machine run -n "$NODE" -- sudo chown --reference="$CERT_PATH" "${CERT_PATH}.new"
"$CONTAINER" machine run -n "$NODE" -- sudo chmod --reference="$CERT_PATH" "${CERT_PATH}.new"
"$CONTAINER" machine run -n "$NODE" -- sudo mv "${CERT_PATH}.new" "$CERT_PATH"
"$CONTAINER" machine run -n "$NODE" -- sudo snap restart microk8s.daemon-kubelite

echo "installed renewed kubelet.crt on $NODE:"
openssl x509 -in "$TMP/kubelet.crt" -noout -dates
printf 'SANs: %s\n' "$(printf '%s\n' "$NEW_SANS" | paste -sd ',' -)"

route_cur=$("$KUBECTL" -n kube-system get ds mac-node-routes -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="VM_ROUTE")].value}' 2>/dev/null || true)
if [ -n "$route_cur" ] && [ "$route_cur" != "${CUR_IP}/32" ]; then
  echo "note: mac-node-routes still routes ${route_cur}; update it with:"
  echo "  kubectl -n kube-system set env ds/mac-node-routes VM_ROUTE=${CUR_IP}/32"
fi
