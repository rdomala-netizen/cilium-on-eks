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

# 1. Karpenter nodes first: eksctl doesn't know about them, so they would keep running
#    (and costing money) after the cluster is gone. Stop Argo CD so it can't recreate them.
if kubectl get ns >/dev/null 2>&1 && kubectl get crd nodepools.karpenter.sh >/dev/null 2>&1; then
  echo "Stopping Argo CD's application controller..."
  kubectl -n argocd scale statefulset argocd-application-controller --replicas=0 >/dev/null 2>&1 || true
  echo "Deleting Karpenter NodePools and EC2NodeClasses (terminates Karpenter's instances)..."
  kubectl delete nodepools.karpenter.sh --all --wait=true --timeout=5m || true
  kubectl delete ec2nodeclasses.karpenter.k8s.aws --all --wait=true --timeout=5m || true
  kubectl wait --for=delete nodes -l karpenter.sh/nodepool --timeout=5m >/dev/null 2>&1 || true
fi

# 2. Delete LoadBalancer Services, so AWS load balancers don't outlive the cluster.
#    Gateways first: the Cilium operator would otherwise recreate their Services (and NLBs).
if kubectl get ns >/dev/null 2>&1; then
  if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    echo "Deleting Gateways..."
    kubectl delete gateways.gateway.networking.k8s.io --all -A --wait=true --timeout=5m || true
  fi
  echo "Deleting any LoadBalancer Services..."
  kubectl get svc -A \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
  | while read -r ns name; do
      [[ -n "$ns" ]] && kubectl -n "$ns" delete svc "$name" --wait=true
    done
fi

# 3. Delete the cluster (skip PDB-respecting drains: it's a throwaway lab)
eksctl delete cluster --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --wait --disable-nodegroup-eviction

# 4. Karpenter's CloudFormation stack (node role, controller policy, interruption queue)
if aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "Karpenter-${CLUSTER_NAME}" >/dev/null 2>&1; then
  echo "Deleting CloudFormation stack Karpenter-${CLUSTER_NAME}..."
  aws cloudformation delete-stack --region "$AWS_REGION" --stack-name "Karpenter-${CLUSTER_NAME}"
  aws cloudformation wait stack-delete-complete --region "$AWS_REGION" --stack-name "Karpenter-${CLUSTER_NAME}" || true
fi

# 5. ESO's IAM policy (eksctl removed the Pod Identity role with the cluster).
#    The Secrets Manager secret is kept on purpose: it is reused by the next cluster.
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ESO_POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/ESOSecretsRead-${CLUSTER_NAME}"
if aws iam get-policy --policy-arn "$ESO_POLICY_ARN" >/dev/null 2>&1; then
  echo "Deleting IAM policy ESOSecretsRead-${CLUSTER_NAME}..."
  aws iam delete-policy --policy-arn "$ESO_POLICY_ARN" \
    || echo "  Couldn't delete it (still attached?). Check: aws iam list-entities-for-policy --policy-arn $ESO_POLICY_ARN"
fi

# 6. Leftover check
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

KINST="$(aws ec2 describe-instances --region "$AWS_REGION" \
  --filters Name=tag-key,Values=karpenter.sh/nodepool "Name=tag:kubernetes.io/cluster/${CLUSTER_NAME},Values=owned" \
            Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
[[ -n "$KINST" ]] && echo "  Karpenter instances still running: $KINST (terminate with: aws ec2 terminate-instances --instance-ids $KINST)" \
                  || echo "  No leftover Karpenter instances."

KLT="$(aws ec2 describe-launch-templates --region "$AWS_REGION" \
  --filters "Name=tag:karpenter.k8s.aws/cluster,Values=${CLUSTER_NAME}" \
  --query 'LaunchTemplates[].LaunchTemplateName' --output text)"
[[ -n "$KLT" ]] && echo "  Karpenter launch templates still present: $KLT" \
                || echo "  No leftover Karpenter launch templates."

rm -f "$DIR/.started_at"
echo "Done."
