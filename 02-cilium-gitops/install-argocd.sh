#!/usr/bin/env bash
# Chapter 2 — Hand Cilium over to Argo CD.
#
#   1. Install Argo CD with Helm (it can't deploy itself before it exists)
#   2. Create the 'cilium' Application: same chart version and values as the
#      running Helm release, so Argo CD adopts it without changing anything
#   3. Create the 'root' app of apps for everything else in gitops/apps/
#
# Run after ../00-cluster/up.sh, and after pushing this repo to GitHub
# (Argo CD reads cilium-values.yaml and gitops/ from there).
#
# Usage:  ./install-argocd.sh
#         REPO_URL=https://github.com/<you>/cilium-on-eks.git ./install-argocd.sh

set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/rdomala-netizen/cilium-on-eks.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-}"   # empty = latest; pin once tested
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
GEN="$DIR/generated"
mkdir -p "$GEN"

for bin in kubectl helm; do
  command -v "$bin" >/dev/null || { echo "Missing required tool: $bin"; exit 1; }
done

# ---- Read what the running Cilium release uses, so Argo CD matches it exactly ----
if ! helm status cilium -n kube-system >/dev/null 2>&1; then
  echo "No 'cilium' Helm release in kube-system. Run ../00-cluster/up.sh first."
  exit 1
fi
CILIUM_VERSION="${CILIUM_VERSION:-$(helm list -n kube-system --filter '^cilium$' -o yaml \
  | awk '/chart: cilium-/{sub("chart: cilium-",""); print $1}')}"
API_HOST="$(helm get values cilium -n kube-system -o yaml | awk '/^k8sServiceHost:/{print $2}')"
NATIVE_CIDR="$(helm get values cilium -n kube-system -o yaml | awk '/^ipv4NativeRoutingCIDR:/{print $2}')"

echo "Cilium chart version: $CILIUM_VERSION"
echo "API server host:      $API_HOST"
echo "Native routing CIDR:  $NATIVE_CIDR"
echo "Git repo:             $REPO_URL ($REPO_BRANCH)"
[[ -n "$CILIUM_VERSION" && -n "$API_HOST" && -n "$NATIVE_CIDR" ]] || {
  echo "Could not read the current Cilium settings from Helm."; exit 1; }

# ---- 1. Argo CD ----
echo
echo "Step 1/3: installing Argo CD..."
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm repo update argo >/dev/null
VERSION_FLAG=""
[[ -n "$ARGOCD_CHART_VERSION" ]] && VERSION_FLAG="--version $ARGOCD_CHART_VERSION"
# shellcheck disable=SC2086
helm upgrade --install argocd argo/argo-cd $VERSION_FLAG \
  --namespace argocd --create-namespace \
  -f "$DIR/argocd-values.yaml" \
  --wait --timeout 10m

# ---- 2. Argo CD project: limits what the Applications below may deploy, and from where ----
kubectl apply -f "$ROOT/gitops/apps/project.yaml"

# ---- 2b. Cilium Application (cluster-specific values injected here, the rest from Git) ----
echo
echo "Step 2/3: creating the cilium Application..."
cat > "$GEN/cilium-app.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: cilium
  namespace: argocd
spec:
  project: cilium-on-eks
  destination:
    server: https://kubernetes.default.svc
    namespace: kube-system
  sources:
    - repoURL: https://helm.cilium.io
      chart: cilium
      targetRevision: "${CILIUM_VERSION}"
      helm:
        releaseName: cilium            # must match the existing release so resources are adopted, not duplicated
        valueFiles:
          - \$values/00-cluster/cilium-values.yaml
        parameters:                    # change on every rebuild, so not stored in Git
          - name: k8sServiceHost
            value: "${API_HOST}"
          - name: k8sServicePort
            value: "443"
          - name: ipv4NativeRoutingCIDR
            value: "${NATIVE_CIDR}"
    - repoURL: ${REPO_URL}
      targetRevision: ${REPO_BRANCH}
      ref: values
  syncPolicy:
    automated:
      prune: false                     # never let a Git mistake delete parts of the CNI
      selfHeal: true
    syncOptions:
      - ServerSideApply=true
      - RespectIgnoreDifferences=true
      - SkipDryRunOnMissingResource=true   # ServiceMonitors wait for the CRDs from the monitoring app
    retry:                                 # keep trying until kube-prometheus-stack is installed
      limit: 10
      backoff:
        duration: 30s
        factor: 2
        maxDuration: 5m
  ignoreDifferences:                   # certs Cilium generates itself
    - kind: Secret
      name: cilium-ca
      namespace: kube-system
      jsonPointers: [/data]
    - kind: Secret
      name: hubble-server-certs
      namespace: kube-system
      jsonPointers: [/data]
    - kind: Secret
      name: hubble-relay-client-certs
      namespace: kube-system
      jsonPointers: [/data]
EOF
kubectl apply -f "$GEN/cilium-app.yaml"

# ---- 3. Root app of apps ----
echo
echo "Step 3/3: creating the root app of apps..."
kubectl apply -f "$ROOT/gitops/root.yaml"

# ---- Wait for Cilium to be Synced and Healthy ----
echo
echo "Waiting for the cilium Application to sync (up to 5 minutes)..."
for _ in $(seq 1 30); do
  SYNC="$(kubectl -n argocd get application cilium -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
  HEALTH="$(kubectl -n argocd get application cilium -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
  echo "  sync=$SYNC health=$HEALTH"
  [[ "$SYNC" == "Synced" && "$HEALTH" == "Healthy" ]] && break
  sleep 10
done

kubectl -n argocd get applications

PASS="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 --decode)"
cat <<EOF

Argo CD UI:
  kubectl -n argocd port-forward svc/argocd-server 8080:80
  open http://localhost:8080   (user: admin, password: ${PASS})

From now on, change Cilium by editing 00-cluster/cilium-values.yaml and pushing to Git.
Don't run 'helm upgrade cilium' any more: Argo CD owns the release.
EOF