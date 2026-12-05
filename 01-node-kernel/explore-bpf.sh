#!/usr/bin/env bash
# Chapter 1 (update): follow one pod into the eBPF programs and maps Cilium attached for it.
#
#   pod -> its interface on the node (lxc...) -> the program on that interface
#       -> the maps that program uses -> the program's bytecode -> the pod's policy map
#
# Read-only: runs bpftool and cilium-dbg inside the Cilium agent pod.
#
# Usage:  ./explore-bpf.sh                     # first non-host-network pod on the first node
#         ./explore-bpf.sh <namespace>/<pod>   # a specific pod

set -uo pipefail

section() { printf '\n==================== %s ====================\n' "$1"; }

# ---- Pick the pod ----
if [[ -n "${1:-}" ]]; then
  NS="${1%%/*}"; POD="${1##*/}"
else
  read -r NS POD < <(kubectl get pods -A -o jsonpath=\
'{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.hostNetwork}{" "}{.status.phase}{"\n"}{end}' \
    | awk '$3 != "true" && $4 == "Running" && $1 != "kube-system" {print $1, $2; exit}')
  if [[ -z "${POD:-}" ]]; then   # nothing outside kube-system yet: fall back to any pod network pod
    read -r NS POD < <(kubectl get pods -A -o jsonpath=\
'{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.spec.hostNetwork}{" "}{.status.phase}{"\n"}{end}' \
      | awk '$3 != "true" && $4 == "Running" {print $1, $2; exit}')
  fi
fi
[[ -n "${POD:-}" ]] || { echo "No running pod-network pod found."; exit 1; }

NODE="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.spec.nodeName}')"
POD_IP="$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')"
CPOD="$(kubectl -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName="$NODE" -o name | head -1)"
[[ -n "$CPOD" ]] || { echo "No Cilium agent on the pod's node."; exit 1; }
cx() { kubectl -n kube-system exec "$CPOD" -c cilium-agent -- "$@" 2>/dev/null; }

CLUSTER="$(kubectl config view --minify -o jsonpath='{.clusters[0].name}' | cut -d. -f1 | sed 's#.*/##')"
OUT_DIR="$(dirname "$0")/output"; mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/explore-${CLUSTER}-$(date +%Y%m%d-%H%M).txt"

{
section "1. The pod"
echo "pod:    $NS/$POD"
echo "pod IP: $POD_IP"

# ---- Pod -> interface: the host routes the pod's IP to its veth ----
IFACE="$(cx ip route get "$POD_IP" | grep -o 'dev [^ ]*' | awk '{print $2}' | head -1)"
section "2. Its interface on the node"
echo "route to $POD_IP: $(cx ip route get "$POD_IP" | head -1)"
echo "interface: $IFACE"

# ---- Interface -> program ----
section "3. Programs attached to $IFACE"
cx bpftool net show | grep -F "${IFACE}("
PROG_ID="$(cx bpftool net show | grep -F "${IFACE}(" | grep 'tcx/ingress' \
  | sed -E 's/.*prog_id ([0-9]+).*/\1/' | head -1)"
echo
echo "Traffic *leaving* the pod enters the host on $IFACE's ingress hook -> prog_id $PROG_ID"

# ---- Program details and its maps ----
section "4. Program $PROG_ID"
cx bpftool prog show id "$PROG_ID"
MAP_IDS="$(cx bpftool prog show id "$PROG_ID" | grep -o 'map_ids [0-9,]*' | awk '{print $2}' | tr ',' ' ')"

section "5. Maps used by program $PROG_ID"
for m in $MAP_IDS; do
  cx bpftool map show id "$m" | head -1
done

# ---- Bytecode ----
section "6. First 40 lines of its bytecode (with source line references)"
cx bpftool prog dump xlated id "$PROG_ID" linum | head -40

# ---- The pod's policy map ----
EP_ID="$(cx cilium-dbg endpoint list | awk -v ip="$POD_IP" 'index($0, ip) {print $1; exit}')"
section "7. Policy map for this pod (Cilium endpoint $EP_ID)"
cx cilium-dbg bpf policy get "$EP_ID" | head -20

# ---- Whole-node view ----
section "8. All eBPF maps on the node, by type"
echo "maps loaded: $(cx bpftool map show | grep -cE '^[0-9]+:')"
cx bpftool map show | awk '/^[0-9]+:/{print $2}' | sort | uniq -c | sort -rn

section "9. A few of Cilium's well-known maps"
cx bpftool map show | grep -E 'name cilium_(lb4_serv|lb4_back|ct4_glo|ipcache|lxc|policy|metrics)' | head -12
} | tee "$OUT"

echo
echo "Saved to $OUT"