#!/usr/bin/env bash
# Tear down the lab EKS cluster and check for leftovers that keep costing money.
#
# Usage:  ./down.sh        (asks for confirmation)
#         ./down.sh -y     (no prompt)

set -uo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-cilium-lab}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ "${1:-}" != "-y" ]]; then
  read -r -p "Delete EKS cluster '$CLUSTER_NAME' in $AWS_REGION? [y/N] " ans
  [[ "$ans" == "y" || "$ans" == "Y" ]] || { echo "Cancelled."; exit 0; }
fi

if [[ -f "$DIR/.started_at" ]]; then
  echo "Cluster was created at $(cat "$DIR/.started_at") (UTC)."
fi

# 1. Delete LoadBalancer Services first, so AWS load balancers don't outlive the cluster
if kubectl get ns >/dev/null 2>&1; then
  echo "Deleting any LoadBalancer Services..."
  kubectl get svc -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
  | while read -r ns name; do
      [[ -n "$ns" ]] && kubectl -n "$ns" delete svc "$name" --wait=true
    done
fi

# 2. Delete the cluster (skip PDB-respecting drains: it's a throwaway lab)
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --wait --disable-nodegroup-eviction

# 3. Leftover check
echo
echo "Checking for leftovers..."

VOLS="$(aws ec2 describe-volumes --region "$AWS_REGION" \
  --filters Name=tag:kubernetes.io/cluster/"$CLUSTER_NAME",Values=owned \
  --query 'Volumes[].VolumeId' --output text)"
[[ -n "$VOLS" ]] && echo "  EBS volumes still present (from PVCs): $VOLS" \
                 || echo "  No leftover EBS volumes."

STACKS="$(aws cloudformation list-stacks --region "$AWS_REGION" \
  --stack-status-filter DELETE_FAILED CREATE_COMPLETE UPDATE_COMPLETE \
  --query "StackSummaries[?starts_with(StackName, 'eksctl-${CLUSTER_NAME}')].[StackName,StackStatus]" \
  --output text)"
[[ -n "$STACKS" ]] && echo "  CloudFormation stacks still present: $STACKS" \
                   || echo "  No leftover eksctl CloudFormation stacks."

# Cilium ENI mode creates its own ENIs; they normally delete with the instance
ENIS="$(aws ec2 describe-network-interfaces --region "$AWS_REGION" \
  --filters Name=status,Values=available Name=description,Values='Cilium-CNI*' \
  --query 'NetworkInterfaces[].NetworkInterfaceId' --output text)"
[[ -n "$ENIS" ]] && echo "  Unattached Cilium ENIs still present: $ENIS (delete with: aws ec2 delete-network-interface --network-interface-id <id>)" \
                 || echo "  No leftover Cilium ENIs."

rm -f "$DIR/.started_at"
echo "Done."
