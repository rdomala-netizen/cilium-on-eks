#!/usr/bin/env bash
# How long after the Cilium agent is Ready does Envoy become Ready, on each node?
#
# The agent removes the node.cilium.io/agent-not-ready taint as soon as it is ready,
# so pods can be scheduled during this gap. Plain L3/L4 traffic works; anything that
# needs Envoy (L7 HTTP policies, Gateway API, Ingress) doesn't yet.
#
# Most meaningful on fresh nodes: run it right after ./up.sh, or after replacing nodes.
# Usage:  ./measure-envoy-race.sh

set -uo pipefail

if ! kubectl get --raw /readyz >/dev/null 2>&1; then
  echo "kubectl can't reach a cluster (current context: $(kubectl config current-context 2>/dev/null || echo none))."
  echo "Wait for ../00-cluster/up.sh to finish, or run:"
  echo "  eksctl utils write-kubeconfig --cluster cilium-lab --region ap-southeast-2"
  exit 1
fi

ready_times() {  # node -> Ready transition time, for pods with the given label
  kubectl -n kube-system get pod -l "$1" -o jsonpath=\
'{range .items[*]}{.spec.nodeName}{" "}{.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"\n"}{end}'
}

AGENT="$(ready_times k8s-app=cilium)"
ENVOY="$(ready_times k8s-app=cilium-envoy)"

python3 - "$AGENT" "$ENVOY" <<'EOF'
import sys
from datetime import datetime

def parse(block):
    out = {}
    for line in block.strip().splitlines():
        node, ts = line.split()
        out[node] = datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ")
    return out

agent, envoy = parse(sys.argv[1]), parse(sys.argv[2])
print(f"{'node':<16} {'agent Ready (UTC)':<20} {'envoy Ready (UTC)':<20} {'gap':>6}")
for i, node in enumerate(sorted(agent), 1):
    a, e = agent[node], envoy.get(node)
    gap = f"{int((e - a).total_seconds())}s" if e else "n/a"
    print(f"{'node-' + str(i):<16} {a:%H:%M:%S}{'':<12} {(f'{e:%H:%M:%S}' if e else 'not ready'):<20} {gap:>6}")
EOF
