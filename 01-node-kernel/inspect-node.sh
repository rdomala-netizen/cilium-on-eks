#!/usr/bin/env bash
# Chapter 1 — What's in my node's kernel?
# Read-only: collects what the networking datapath looks like on one EKS node.
# Changes nothing in the cluster (only get / exec of read commands).
#
# Usage:  ./inspect-node.sh [node-name]
#         (defaults to the first node; output also saved under ./output/)

set -uo pipefail

NODE="${1:-$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')}"
CLUSTER="$(kubectl config view --minify -o jsonpath='{.clusters[0].name}' | cut -d. -f1 | sed 's#.*/##')"
OUT_DIR="$(dirname "$0")/output"
OUT="$OUT_DIR/${CLUSTER}-$(date +%Y%m%d-%H%M).txt"
mkdir -p "$OUT_DIR"

section() { printf '\n==================== %s ====================\n' "$1"; }

{
section "Cluster and node"
echo "cluster: $CLUSTER"
echo "node:    $NODE"
kubectl get node "$NODE" -o custom-columns=\
'OS:.status.nodeInfo.osImage,KERNEL:.status.nodeInfo.kernelVersion,INSTANCE:.metadata.labels.node\.kubernetes\.io/instance-type,KUBELET:.status.nodeInfo.kubeletVersion'

section "Networking DaemonSets in kube-system"
kubectl -n kube-system get ds -o wide 2>/dev/null | grep -E 'NAME|aws-node|kube-proxy|cilium' || echo "none found"

# ---------- AWS VPC CNI side ----------
if kubectl -n kube-system get ds aws-node >/dev/null 2>&1; then
  section "VPC CNI (aws-node)"
  echo "containers: $(kubectl -n kube-system get ds aws-node -o jsonpath='{.spec.template.spec.containers[*].name}')"
  echo "network policy agent args:"
  kubectl -n kube-system get ds aws-node \
    -o jsonpath='{range .spec.template.spec.containers[?(@.name=="aws-eks-nodeagent")]}{.args}{"\n"}{end}' \
    || echo "  (no aws-eks-nodeagent container)"
fi

# ---------- Cilium side ----------
CPOD="$(kubectl -n kube-system get pod -l k8s-app=cilium \
        --field-selector spec.nodeName="$NODE" -o name 2>/dev/null | head -1)"

if [[ -n "$CPOD" ]]; then
  cx() { kubectl -n kube-system exec "$CPOD" -c cilium-agent -- "$@" 2>/dev/null; }

  section "Cilium config (key settings)"
  kubectl -n kube-system get cm cilium-config -o yaml | grep -E \
    '^\s+(kube-proxy-replacement|ipam|routing-mode|tunnel-protocol|cni-chaining-mode|enable-ipv4-masquerade|bpf-lb-sock|enable-hubble|enable-wireguard|enable-bandwidth-manager):' \
    || echo "cilium-config not found"

  section "Cilium agent status on $NODE"
  cx cilium-dbg status --verbose | grep -E -A4 '^(KubeProxyReplacement|Routing|IPAM|Masquerading|Host Routing|Encryption):' \
    || cx cilium-dbg status

  section "eBPF programs attached to interfaces (bpftool net show)"
  cx bpftool net show || echo "bpftool not available in agent image"

  section "eBPF program and map counts on this node"
  echo "programs loaded: $(cx bpftool prog show | grep -cE '^[0-9]+:')"
  echo "maps loaded:     $(cx bpftool map show  | grep -cE '^[0-9]+:')"
  echo "program types:"
  cx bpftool prog show | awk '/^[0-9]+:/{print $2}' | sort | uniq -c | sort -rn

  section "Services as eBPF map entries"
  echo "services (cilium-dbg service list): $(cx cilium-dbg service list | tail -n +2 | wc -l)"
  echo "lb map entries (bpf lb list):       $(cx cilium-dbg bpf lb list | tail -n +2 | wc -l)"
  echo "sample:"
  cx cilium-dbg service list | head -6

  section "Identities and endpoints"
  echo "endpoints on this node: $(cx cilium-dbg endpoint list | tail -n +2 | grep -cE '^[0-9]+')"
  echo "identities in cluster:  $(cx cilium-dbg identity list | tail -n +2 | grep -cE '^[0-9]+')"

  section "iptables on the node (as seen from the agent's host network namespace)"
  echo "total iptables lines: $(cx iptables-save | wc -l)"
  echo "KUBE-SVC chains:      $(cx iptables-save | grep -c '^:KUBE-SVC')"
  echo "CILIUM chains:        $(cx iptables-save | grep -c '^:CILIUM')"
else
  # ---------- kube-proxy side (default EKS) ----------
  KPOD="$(kubectl -n kube-system get pod -l k8s-app=kube-proxy \
          --field-selector spec.nodeName="$NODE" -o name 2>/dev/null | head -1)"
  if [[ -n "$KPOD" ]]; then
    # kube-proxy runs in the host network namespace with the same iptables backend it writes rules with
    kx() { kubectl -n kube-system exec "$KPOD" -- "$@" 2>/dev/null; }

    section "kube-proxy mode"
    kubectl -n kube-system get cm kube-proxy-config -o yaml 2>/dev/null \
      | grep -E '^\s+mode:' || echo "  mode: (default: iptables)"

    section "Services in the cluster"
    echo "services: $(kubectl get svc -A --no-headers | wc -l)"

    section "iptables on the node (as seen from kube-proxy's host network namespace)"
    echo "total iptables lines:        $(kx iptables-save | wc -l)"
    echo "KUBE-SVC chains (Services):  $(kx iptables-save | grep -c '^:KUBE-SVC')"
    echo "KUBE-SEP chains (endpoints): $(kx iptables-save | grep -c '^:KUBE-SEP')"
    echo "rules in KUBE-SERVICES:      $(kx iptables-save | grep -c '^-A KUBE-SERVICES')"
  else
    section "Datapath"
    echo "Neither a Cilium agent nor a kube-proxy pod found on $NODE."
  fi
fi
} | tee "$OUT"

echo
echo "Saved to $OUT"