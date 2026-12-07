#!/usr/bin/env bash
# AWS side of External Secrets Operator (ESO) for the lab cluster. Called by up.sh;
# safe to re-run. ESO itself comes from Argo CD (gitops/apps/external-secrets.yaml).
#
#   1. IAM policy ESOSecretsRead-<cluster>: read-only access to secrets named <cluster>/*
#      in Secrets Manager (and nothing else)
#   2. EKS Pod Identity association: the external-secrets service account in the
#      external-secrets namespace gets that policy
#
# ESO uses the AWS SDK's default credential chain, so with Pod Identity the
# ClusterSecretStore needs no auth section at all.
#
# The secrets themselves are NOT created here. Create them once, by hand, outside Git:
#   aws secretsmanager create-secret --region ap-southeast-2 \
#     --name cilium-lab/newrelic-license --secret-string '<your license key>'

set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-cilium-lab}"
AWS_REGION="${AWS_REGION:-ap-southeast-2}"
ESO_NAMESPACE="external-secrets"
ESO_SA="external-secrets"
POLICY_NAME="ESOSecretsRead-${CLUSTER_NAME}"
ROLE_NAME="ESORole-${CLUSTER_NAME}"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

# ---- 1. Read-only policy, scoped to this cluster's secrets ----
if ! aws iam get-policy --policy-arn "$POLICY_ARN" >/dev/null 2>&1; then
  DOC="$(mktemp)"
  trap 'rm -f "$DOC"' EXIT
  cat > "$DOC" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "secretsmanager:GetSecretValue",
        "secretsmanager:DescribeSecret",
        "secretsmanager:ListSecretVersionIds",
        "secretsmanager:GetResourcePolicy"
      ],
      "Resource": "arn:aws:secretsmanager:${AWS_REGION}:${ACCOUNT_ID}:secret:${CLUSTER_NAME}/*"
    }
  ]
}
EOF
  aws iam create-policy --policy-name "$POLICY_NAME" --policy-document "file://$DOC" >/dev/null
  echo "Created IAM policy $POLICY_NAME"
else
  echo "IAM policy $POLICY_NAME already exists"
fi

# ---- 2. Pod Identity association for ESO's service account ----
# (karpenter-setup.sh has already installed the eks-pod-identity-agent addon)
if ! eksctl get addon --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name eks-pod-identity-agent >/dev/null 2>&1; then
  eksctl create addon --cluster "$CLUSTER_NAME" --region "$AWS_REGION" --name eks-pod-identity-agent
fi

if ! eksctl get podidentityassociation --cluster "$CLUSTER_NAME" --region "$AWS_REGION" \
       --namespace "$ESO_NAMESPACE" --service-account-name "$ESO_SA" 2>/dev/null | grep -q "$ESO_SA"; then
  # A failed earlier attempt leaves eksctl's role stack in ROLLBACK_COMPLETE; clear it first.
  ROLE_STACK="eksctl-${CLUSTER_NAME}-podidentityrole-${ESO_NAMESPACE}-${ESO_SA}"
  ROLE_STACK_STATUS=$(aws cloudformation describe-stacks --region "$AWS_REGION" --stack-name "$ROLE_STACK" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)
  if [[ "$ROLE_STACK_STATUS" == *ROLLBACK* || "$ROLE_STACK_STATUS" == *FAILED* ]]; then
    echo "Removing failed stack $ROLE_STACK ($ROLE_STACK_STATUS)"
    aws cloudformation update-termination-protection --region "$AWS_REGION" \
      --stack-name "$ROLE_STACK" --no-enable-termination-protection >/dev/null 2>&1 || true
    aws cloudformation delete-stack --region "$AWS_REGION" --stack-name "$ROLE_STACK"
    aws cloudformation wait stack-delete-complete --region "$AWS_REGION" --stack-name "$ROLE_STACK"
  fi

  eksctl create podidentityassociation --cluster "$CLUSTER_NAME" --region "$AWS_REGION" \
    --namespace "$ESO_NAMESPACE" --service-account-name "$ESO_SA" \
    --role-name "$ROLE_NAME" \
    --permission-policy-arns "$POLICY_ARN"
else
  echo "Pod Identity association for ${ESO_NAMESPACE}/${ESO_SA} already exists"
fi

# ---- Reminder: the secret itself ----
if aws secretsmanager describe-secret --region "$AWS_REGION" \
     --secret-id "${CLUSTER_NAME}/newrelic-license" >/dev/null 2>&1; then
  echo "Secret ${CLUSTER_NAME}/newrelic-license found in Secrets Manager."
else
  echo "Secret ${CLUSTER_NAME}/newrelic-license not found. Create it once (outside Git) before the"
  echo "New Relic apps sync:"
  echo "  aws secretsmanager create-secret --region $AWS_REGION --name ${CLUSTER_NAME}/newrelic-license --secret-string '<license key>'"
fi

echo "ESO prerequisites done. Argo CD installs ESO, the ClusterSecretStore and the ExternalSecret."
