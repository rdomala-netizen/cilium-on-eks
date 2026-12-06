#!/usr/bin/env bash
# Karpenter's AWS-side prerequisites for the lab cluster. Called by up.sh (Cilium mode);
# safe to re-run. Karpenter itself, the EC2NodeClass and the NodePool come from Argo CD:
#   gitops/apps/karpenter.yaml, gitops/apps/karpenter-nodepool.yaml, 00-cluster/karpenter/
#
#   1. CloudFormation stack from Karpenter's getting-started guide:
#      KarpenterNodeRole-<cluster>, the KarpenterController*Policy-<cluster> managed policies,
#      interruption queue <cluster>
#   2. EKS Pod Identity agent + association: the karpenter service account gets the controller policy
#   3. Access entry, so nodes launched with KarpenterNodeRole can join the cluster
#   4. karpenter.sh/discovery tags on the cluster's subnets (the EC2NodeClass selects them)
#
# The Karpenter version is read from gitops/apps/karpenter.yaml so the IAM policy and the
# controller always match.

set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-cilium-lab}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"

KARPENTER_VERSION="${KARPENTER_VERSION:-$(awk '/targetRevision:/{gsub(/"/,"",$2); print $2; exit}' "$ROOT/gitops/apps/karpenter.yaml")}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
echo "Karpenter $KARPENTER_VERSION for cluster $CLUSTER_NAME"

# ---- 1. CloudFormation: node role, controller policy, interruption queue ----
TMPL="$(mktemp)"
trap 'rm -f "$TMPL"' EXIT
URL="https://raw.githubusercontent.com/aws/karpenter-provider-aws/v${KARPENTER_VERSION}/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml"
if ! curl -fsSL "$URL" -o "$TMPL"; then
  LATEST="$(curl -fsSL https://api.github.com/repos/aws/karpenter-provider-aws/releases/latest \
    | grep -m1 '"tag_name"' | sed -E 's/.*"v?([^"]+)".*/\1/')"
  echo "Couldn't download the CloudFormation template for Karpenter v${KARPENTER_VERSION}."
  echo "Latest Karpenter release: ${LATEST:-unknown}. Set targetRevision in gitops/apps/karpenter.yaml to it and re-run."
  exit 1
fi
aws cloudformation deploy --region "$AWS_REGION" \
  --stack-name "Karpenter-${CLUSTER_NAME}" \
  --template-file "$TMPL" \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "ClusterName=${CLUSTER_NAME}" \
  --no-fail-on-empty-changeset

# ---- 2. Pod Identity for the Karpenter controller ----
if ! eksctl get addon --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name eks-pod-identity-agent >/dev/null 2>&1; then
  eksctl create addon --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name eks-pod-identity-agent
fi
if ! eksctl get podidentityassociation --cluster "$CLUSTER_NAME" --region "$AWS_REGION" \
       --namespace kube-system --service-account-name karpenter 2>/dev/null | grep -q karpenter; then
  # The controller permissions are split across several managed policies, and the
  # split changes between Karpenter versions. Read the ARNs from the stack itself.
  POLICY_ARNS=$(aws cloudformation list-stack-resources --region "$AWS_REGION" \
    --stack-name "Karpenter-${CLUSTER_NAME}" \
    --query "StackResourceSummaries[?ResourceType=='AWS::IAM::ManagedPolicy'].PhysicalResourceId" \
    --output text | tr '\t' ',')
  if [[ -z "$POLICY_ARNS" ]]; then
    echo "No managed policies found in stack Karpenter-${CLUSTER_NAME}" >&2; exit 1
  fi
  echo "Controller policies: ${POLICY_ARNS//,/ }"

  # A failed earlier attempt leaves eksctl's role stack in ROLLBACK_COMPLETE; clear it first.
  ROLE_STACK="eksctl-${CLUSTER_NAME}-podidentityrole-kube-system-karpenter"
  ROLE_STACK_STATUS=$(aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$ROLE_STACK" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)
  if [[ "$ROLE_STACK_STATUS" == *ROLLBACK* || "$ROLE_STACK_STATUS" == *FAILED* ]]; then
    echo "Removing failed stack $ROLE_STACK ($ROLE_STACK_STATUS)"
    aws cloudformation delete-stack --region "$AWS_REGION" --stack-name "$ROLE_STACK"
    aws cloudformation wait stack-delete-complete --region "$AWS_REGION" --stack-name "$ROLE_STACK"
  fi

  eksctl create podidentityassociation --cluster "$CLUSTER_NAME" --region "$AWS_REGION" \
    --namespace kube-system --service-account-name karpenter \
    --role-name "KarpenterControllerRole-${CLUSTER_NAME}" \
    --permission-policy-arns "$POLICY_ARNS"
fi

# ---- 3. Let Karpenter's nodes join ----
aws eks create-access-entry --region "$AWS_REGION" --cluster-name "$CLUSTER_NAME" \
  --principal-arn "arn:aws:iam::${ACCOUNT_ID}:role/KarpenterNodeRole-${CLUSTER_NAME}" \
  --type EC2_LINUX >/dev/null 2>&1 && echo "Access entry created for KarpenterNodeRole-${CLUSTER_NAME}" \
  || echo "Access entry for KarpenterNodeRole-${CLUSTER_NAME} already exists"

# ---- 4. Discovery tags on the cluster's subnets ----
SUBNETS="$(aws eks describe-cluster --region "$AWS_REGION" --name "$CLUSTER_NAME" \
  --query 'cluster.resourcesVpcConfig.subnetIds' --output text)"
# shellcheck disable=SC2086
aws ec2 create-tags --region "$AWS_REGION" --resources $SUBNETS \
  --tags "Key=karpenter.sh/discovery,Value=${CLUSTER_NAME}"
echo "Tagged subnets for Karpenter discovery: $SUBNETS"

echo "Karpenter prerequisites done. Argo CD installs Karpenter and the NodePool."