#!/usr/bin/env bash
# Check 00-cluster/cilium-values.yaml offline before pushing, using chartdelta:
#   1. check-values: keys the Cilium chart silently ignores (typos, wrong nesting)
#   2. diff:         what the change does to the rendered manifests vs a git ref
#
# Needs: helm, git, chartdelta (pip install chartdelta). No cluster required.
#
# Usage:  ./check-cilium-values.sh                     # working tree vs last commit
#         BASE_REF=HEAD~1 ./check-cilium-values.sh     # last commit vs the one before
#         SUMMARY=1 ./check-cilium-values.sh           # list changed resources only
#         CILIUM_VERSION=1.20.5 ./check-cilium-values.sh

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
VALUES_REL="00-cluster/cilium-values.yaml"
BASE_REF="${BASE_REF:-HEAD}"
KUBE_VERSION="${KUBE_VERSION:-1.36}"

for bin in helm git chartdelta; do
  command -v "$bin" >/dev/null || { echo "Missing required tool: $bin"; exit 1; }
done

# Chart version: env var, else the running release, else the generated Argo CD Application
CILIUM_VERSION="${CILIUM_VERSION:-}"
if [[ -z "$CILIUM_VERSION" ]]; then
  CILIUM_VERSION="$(helm list -n kube-system --filter '^cilium$' -o yaml 2>/dev/null \
    | awk '/chart: cilium-/{sub("chart: cilium-",""); print $1}')"
fi
if [[ -z "$CILIUM_VERSION" && -f "$DIR/generated/cilium-app.yaml" ]]; then
  CILIUM_VERSION="$(awk '/targetRevision:/{gsub(/"/,"",$2); print $2; exit}' "$DIR/generated/cilium-app.yaml")"
fi
[[ -n "$CILIUM_VERSION" ]] || { echo "Set CILIUM_VERSION (e.g. CILIUM_VERSION=1.20.5)"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Cilium chart $CILIUM_VERSION, comparing working tree against $BASE_REF"
helm repo add cilium https://helm.cilium.io >/dev/null 2>&1 || true
helm repo update cilium >/dev/null
helm pull cilium/cilium --version "$CILIUM_VERSION" --untar -d "$TMP" || exit 1

# Stand-ins for the per-cluster values that install-argocd.sh injects,
# applied to both sides so they never show up as a difference
cat > "$TMP/cluster-stub.yaml" <<'EOF'
k8sServiceHost: example.eks.amazonaws.com
k8sServicePort: 443
ipv4NativeRoutingCIDR: 172.31.0.0/16
EOF

COMMON=(-r cilium -n kube-system --kube-version "$KUBE_VERSION")

echo
echo "==================== 1. Keys the chart ignores ===================="
chartdelta check-values "$TMP/cilium" "${COMMON[@]}" \
  -f "$TMP/cluster-stub.yaml" -f "$ROOT/$VALUES_REL"
CHECK_RC=$?
[[ $CHECK_RC -eq 0 ]] && echo "OK: every key in $VALUES_REL is used by the chart."

echo
echo "==================== 2. Rendered changes vs $BASE_REF ===================="
if git -C "$ROOT" show "$BASE_REF:$VALUES_REL" > "$TMP/base-values.yaml" 2>/dev/null; then
  DIFF_OPTS=(--ignore-version-labels)
  [[ -n "${SUMMARY:-}" ]] && DIFF_OPTS+=(--summary)
  chartdelta diff "$TMP/cilium" "${COMMON[@]}" "${DIFF_OPTS[@]}" \
    -f "$TMP/cluster-stub.yaml" -f "$ROOT/$VALUES_REL" \
    --base-values "$TMP/cluster-stub.yaml" --base-values "$TMP/base-values.yaml"
else
  echo "$VALUES_REL doesn't exist at $BASE_REF; skipping the diff."
fi

exit $CHECK_RC