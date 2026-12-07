#!/usr/bin/env bash
# Create a low-cost lab EKS cluster in the default VPC.
#
#   CNI=cilium (default): no VPC CNI, no kube-proxy. Cilium in ENI mode with
#                         kube-proxy replacement and Hubble, installed with Helm.
#   CNI=aws:              default EKS networking (VPC CNI with network policy
#                         enabled + kube-proxy). Use for the chapter 1 "before" numbers.
#
# Both: managed node group of 2 x Bottlerocket (on-demand, free-tier-eligible type by default), public subnets (no NAT gateway).
#
# Usage:  ./up.sh
#         CNI=aws ./up.sh
#         SPOT=true INSTANCE_TYPES=t3.medium,t3a.medium ./up.sh   # cheaper Spot nodes, Paid plan accounts only
#         CLUSTER_NAME=cilium-lab AWS_REGION=ap-southeast-2 K8S_VERSION=1.36 CILIUM_VERSION=<x.y.z> ./up.sh
#
# Works with macOS's built-in bash 3.2.

set -euo pipefail

CNI="${CNI:-cilium}"
CLUSTER_NAME="${CLUSTER_NAME:-cilium-lab}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
K8S_VERSION="${K8S_VERSION:-1.36}"                        # keep on a standard-support version (extended support costs 6x)
CILIUM_VERSION="${CILIUM_VERSION:-}"                      # empty = latest chart; pin it once you've tested one
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.3}"      # match gitops/apps/gateway-api-crds.yaml and your Cilium version's docs
INSTANCE_TYPES="${INSTANCE_TYPES:-m7i-flex.large}"         # AWS Free plan: must be free-tier eligible (check with describe-instance-types)
SPOT="${SPOT:-false}"                                     # Free plan: on-demand. On a Paid plan: SPOT=true INSTANCE_TYPES=t3.medium,t3a.medium
NODES="${NODES:-1}"                                       # managed "system" nodes; Karpenter adds the rest on demand
KARPENTER="${KARPENTER:-true}"                            # Cilium mode only: set up Karpenter's AWS prerequisites
DIR="$(cd "$(dirname "$0")" && pwd)"
CFG="$DIR/cluster.yaml"

[[ "$CNI" == "cilium" || "$CNI" == "aws" ]] || { echo "CNI must be 'cilium' or 'aws'"; exit 1; }

REQUIRED="aws eksctl kubectl"
[[ "$CNI" == "cilium" ]] && REQUIRED="$REQUIRED helm"
for bin in $REQUIRED; do
  command -v "$bin" >/dev/null || { echo "Missing required tool: $bin"; exit 1; }
done

echo "AWS identity: $(aws sts get-caller-identity --query Arn --output text)"
echo "CNI mode:     $CNI"

# Re-running after a failure resumes: every step below skips what already exists.
EXISTS=false
if eksctl get cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" >/dev/null 2>&1; then
  echo "Cluster $CLUSTER_NAME already exists in $AWS_REGION: resuming the remaining steps."
  eksctl utils write-kubeconfig --cluster "$CLUSTER_NAME" --region "$AWS_REGION"
  EXISTS=true
fi

# ---- Default VPC and one public subnet per AZ (max 3) ----
VPC_ID="$(aws ec2 describe-vpcs --region "$AWS_REGION" \
  --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)"
if [[ "$VPC_ID" == "None" || -z "$VPC_ID" ]]; then
  echo "No default VPC in $AWS_REGION. Create one with: aws ec2 create-default-vpc --region $AWS_REGION"
  exit 1
fi
VPC_CIDR="$(aws ec2 describe-vpcs --region "$AWS_REGION" --vpc-ids "$VPC_ID" \
  --query 'Vpcs[0].CidrBlock' --output text)"

SUBNET_YAML=""
SUBNET_COUNT=0
while read -r az id; do
  SUBNET_YAML+="      ${az}: { id: ${id} }"$'\n'
  SUBNET_COUNT=$((SUBNET_COUNT + 1))
done < <(aws ec2 describe-subnets --region "$AWS_REGION" \
          --filters Name=vpc-id,Values="$VPC_ID" Name=default-for-az,Values=true \
          --query 'Subnets[].[AvailabilityZone,SubnetId]' --output text \
        | sort -k1,1 | awk '!seen[$1]++' | head -3)

if (( SUBNET_COUNT < 2 )); then
  echo "EKS needs subnets in at least 2 AZs; found $SUBNET_COUNT in $VPC_ID."
  exit 1
fi

VERSION_LINE=""
[[ -n "$K8S_VERSION" ]] && VERSION_LINE="  version: \"$K8S_VERSION\""
TYPES_YAML="[\"${INSTANCE_TYPES//,/\", \"}\"]"

# ---- Mode-specific parts of the config ----
if [[ "$CNI" == "cilium" ]]; then
  ADDONS_YAML='addonsConfig:
  disableDefaultAddons: true        # no vpc-cni, kube-proxy or coredns; coredns is added after Cilium'
  TAINTS_YAML='    taints:
      # Keeps workloads off a node until the Cilium agent is ready (Cilium removes it)
      - key: node.cilium.io/agent-not-ready
        value: "true"
        effect: NoExecute'
  CILIUM_IAM_YAML='      attachPolicy:                  # extra EC2 reads the Cilium operator needs in ENI mode
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Action:
              - ec2:DescribeSubnets
              - ec2:DescribeVpcs
              - ec2:DescribeSecurityGroups
              - ec2:DescribeRouteTables
            Resource: "*"'
else
  ADDONS_YAML='addons:
  - name: vpc-cni
    version: latest
    # Turns on the VPC CNI network policy agent (eBPF-based) - used in chapter 1
    configurationValues: '"'"'{"enableNetworkPolicy": "true"}'"'"'
  - name: kube-proxy
    version: latest
  - name: coredns
    version: latest'
  TAINTS_YAML=""
  CILIUM_IAM_YAML=""
fi

# ---- Generate the eksctl config ----
cat > "$CFG" <<EOF
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig

metadata:
  name: ${CLUSTER_NAME}
  region: ${AWS_REGION}
${VERSION_LINE}
  tags:
    project: cilium-on-eks
    lifecycle: ephemeral
    cni: ${CNI}

vpc:
  id: ${VPC_ID}
  subnets:
    public:
${SUBNET_YAML}
${ADDONS_YAML}

managedNodeGroups:
  - name: bottlerocket-spot
    amiFamily: Bottlerocket          # latest Bottlerocket release for this Kubernetes version
    instanceTypes: ${TYPES_YAML}
    spot: ${SPOT}
    desiredCapacity: ${NODES}
    minSize: ${NODES}
    maxSize: ${NODES}
    volumeSize: 20                   # eksctl's default is 80 GiB; 20 is plenty for a lab
    volumeType: gp3
    labels:
      role: lab
${TAINTS_YAML}
    bottlerocket:
      enableAdminContainer: true     # node shell via SSM -> enter-admin-container -> sudo sheltie
    iam:
      attachPolicyARNs:              # defaults + SSM so you can open a node shell
        - arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy
        - arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy   # ENI permissions (used by VPC CNI or the Cilium operator)
        - arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly
        - arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
${CILIUM_IAM_YAML}
EOF

echo
echo "Generated $CFG:"
echo "----------------------------------------"
cat "$CFG"
echo "----------------------------------------"

if [[ "$CNI" == "aws" ]]; then
  if [[ "$EXISTS" == "false" ]]; then
    echo "Creating cluster $CLUSTER_NAME (about 15-20 minutes)..."
    eksctl create cluster -f "$CFG"
  fi
else
  # 1. Control plane only. eksctl refuses node groups in the same config when the
  #    VPC CNI is disabled, so create from a copy with the managedNodeGroups section removed.
  CP_CFG="$DIR/cluster-control-plane.yaml"
  sed '/^managedNodeGroups:/,$d' "$CFG" > "$CP_CFG"
  if [[ "$EXISTS" == "false" ]]; then
    echo "Step 1/4: creating control plane from $CP_CFG (about 10-15 minutes)..."
    eksctl create cluster -f "$CP_CFG"
  else
    echo "Step 1/4: control plane already exists, skipping."
  fi

  # 2. Cilium, pointed straight at the API server (there is no kube-proxy to reach it via the Service IP)
  API_HOST="$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
    --query 'cluster.endpoint' --output text | sed 's#^https://##')"
  # Gateway API CRDs must exist before Cilium starts, or Cilium's Gateway API
  # support stays off until the operator restarts. Argo CD manages the same
  # CRDs later (gitops/apps/gateway-api-crds.yaml): keep the versions in step.
  echo "Step 2/4: installing Gateway API CRDs ($GATEWAY_API_VERSION) and Cilium (API server: $API_HOST)..."
  kubectl apply --server-side -f \
    "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
  helm repo add cilium https://helm.cilium.io >/dev/null 2>&1 || true
  helm repo update cilium >/dev/null
  VERSION_FLAG=""
  [[ -n "$CILIUM_VERSION" ]] && VERSION_FLAG="--version $CILIUM_VERSION"
  # shellcheck disable=SC2086
  helm upgrade --install cilium cilium/cilium $VERSION_FLAG \
    --namespace kube-system \
    -f "$DIR/cilium-values.yaml" \
    --set k8sServiceHost="$API_HOST" \
    --set k8sServicePort=443 \
    --set ipv4NativeRoutingCIDR="$VPC_CIDR" \
    --set prometheus.serviceMonitor.enabled=false \
    --set operator.prometheus.serviceMonitor.enabled=false \
    --set hubble.metrics.serviceMonitor.enabled=false \
    --set dashboards.enabled=false \
    --set hubble.metrics.dashboards.enabled=false
  # The ServiceMonitors and dashboards above need the Prometheus Operator CRDs and the
  # monitoring namespace, which only exist once Argo CD installs kube-prometheus-stack.
  # Argo CD's cilium app turns them back on from cilium-values.yaml (it retries until then).

  # 3. Nodes join; Cilium makes them Ready and removes the agent-not-ready taint
  echo "Step 3/4: creating the Bottlerocket node group..."
  eksctl create nodegroup -f "$CFG"
  kubectl -n kube-system rollout status ds/cilium --timeout=10m

  # 4. CoreDNS now that pods can get IPs
  echo "Step 4/4: adding CoreDNS..."
  if ! aws eks describe-addon --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" --addon-name coredns >/dev/null 2>&1; then
    eksctl create addon --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name coredns
  fi
  # The addon is created asynchronously, and reports DEGRADED until its pods run (the
  # node may still be waiting for Cilium). Wait for the Deployment to appear and roll out,
  # then for EKS to report ACTIVE. (aws eks wait addon-active gives up on DEGRADED.)
  for _ in $(seq 1 30); do kubectl -n kube-system get deploy coredns >/dev/null 2>&1 && break; sleep 10; done
  kubectl -n kube-system rollout status deploy/coredns --timeout=10m || true
  for _ in $(seq 1 30); do
    ADDON_STATUS=$(aws eks describe-addon --cluster-name "$CLUSTER_NAME" --region "$AWS_REGION" \
      --addon-name coredns --query addon.status --output text)
    [[ "$ADDON_STATUS" == "ACTIVE" ]] && break
    sleep 10
  done
  echo "CoreDNS addon: $ADDON_STATUS"

  # 5. Karpenter's AWS side (IAM, interruption queue, Pod Identity, discovery tags).
  #    Karpenter itself, the EC2NodeClass and the NodePool are installed by Argo CD.
  if [[ "$KARPENTER" == "true" ]]; then
    echo "Step 5: Karpenter prerequisites..."
    CLUSTER_NAME="$CLUSTER_NAME" AWS_REGION="$AWS_REGION" "$DIR/karpenter-setup.sh"

    # 6. External Secrets Operator's AWS side (IAM policy + Pod Identity), chapter 5.
    #    ESO itself, the ClusterSecretStore and the ExternalSecret are installed by Argo CD.
    echo "Step 6: External Secrets prerequisites..."
    CLUSTER_NAME="$CLUSTER_NAME" AWS_REGION="$AWS_REGION" "$DIR/eso-setup.sh"
  fi
fi

date -u +%Y-%m-%dT%H:%M:%SZ > "$DIR/.started_at"

echo
kubectl get nodes -o custom-columns=\
'NAME:.metadata.name,OS:.status.nodeInfo.osImage,KERNEL:.status.nodeInfo.kernelVersion,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type,CAPACITY:.metadata.labels.eks\.amazonaws\.com/capacityType'
echo
kubectl -n kube-system get ds,deploy
if [[ "$CNI" == "cilium" ]] && command -v cilium >/dev/null; then
  echo
  cilium status --wait
fi
echo
echo "Cluster is up ($CNI). It costs money while it runs: tear it down with ./down.sh when you finish."