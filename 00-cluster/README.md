# 00 — Lab cluster

A throwaway EKS cluster for the series: create it at the start of a session, destroy it at the end.

Two networking modes:

| | `CNI=cilium` (default) | `CNI=aws` |
| --- | --- | --- |
| Pod IPs | Cilium ENI mode (real VPC IPs) | AWS VPC CNI |
| Services | Cilium eBPF (kube-proxy replacement) | kube-proxy (iptables) |
| NetworkPolicy | Cilium | VPC CNI network policy agent |
| Observability | Hubble (relay + UI) | none |
| Use it for | Every chapter from 2 onwards | Chapter 1 "before" numbers |

Both modes: default VPC (public subnets, so **no NAT gateway**), a managed node group of **1 x Bottlerocket, on-demand `m7i-flex.large`** (free-tier eligible, for AWS Free plan accounts). In Cilium mode, **Karpenter** adds more nodes on demand. 20 GiB gp3 disks, no control plane logging.

## Prerequisites

- AWS CLI v2 with credentials for your lab account
- `eksctl`, `kubectl`, `helm` (`brew install eksctl kubectl helm`)
- Optional: `cilium` CLI (`brew install cilium-cli`) — `up.sh` runs `cilium status` if it's installed

## Use

```bash
./up.sh              # Cilium cluster, ~20–25 min
CNI=aws ./up.sh      # default EKS networking, ~15–20 min
./down.sh            # ~10 min; deletes LoadBalancer Services, the cluster, then checks for leftovers
```

Optional overrides:

```bash
CLUSTER_NAME=cilium-lab AWS_REGION=ap-southeast-2 K8S_VERSION=1.36 CILIUM_VERSION=<x.y.z> ./up.sh
```

Pin `CILIUM_VERSION` once you've tested a version, so every rebuild is the same.

**AWS Free plan accounts** can only launch free-tier-eligible instance types (otherwise launches fail with `InvalidParameterCombination ... not eligible for Free Tier`). The defaults are set for that. To see which types your account can use:

```bash
aws ec2 describe-instance-types --region ap-southeast-2 --filters Name=free-tier-eligible,Values=true \
  --query 'InstanceTypes[].[InstanceType,VCpuInfo.DefaultVCpus,MemoryInfo.SizeInMiB]' --output table
INSTANCE_TYPES=c7i-flex.large ./up.sh   # pick one with 2 vCPU and at least 4 GiB
```

On a Paid plan account, Spot is cheaper: `SPOT=true INSTANCE_TYPES=t3.medium,t3a.medium ./up.sh`.

## How the Cilium build works

A node can't become Ready without a CNI, so `up.sh` builds in four steps:

1. Control plane only, with EKS's default add-ons disabled (no VPC CNI, kube-proxy or CoreDNS)
2. Cilium installed with Helm, using `cilium-values.yaml`, and pointed straight at the API server endpoint, since there's no kube-proxy
3. The Bottlerocket node group, tainted `node.cilium.io/agent-not-ready` so nothing schedules before Cilium is running. Cilium removes the taint.
4. CoreDNS, once pods can get IPs

The Cilium operator allocates ENIs using the node role (`AmazonEKS_CNI_Policy` plus a few extra EC2 read permissions).

**Why Helm and not Argo CD here?** Argo CD needs a working pod network to run, so the CNI has to be installed before it. Once Argo CD is running, an Argo CD Application can take over the `cilium` release in `kube-system` using the same chart version and `cilium-values.yaml`.

## Karpenter: nodes on demand

The managed node group is a single "system" node: Karpenter itself, Argo CD and other core pods run there. Everything else lands on nodes Karpenter launches when pods are Pending, and removes about 2 minutes after they're no longer needed.

| Piece | Where it comes from |
| --- | --- |
| Node IAM role, controller IAM policy, interruption queue | `karpenter-setup.sh` (Karpenter's CloudFormation template), run by `up.sh` |
| Pod Identity for the controller, access entry for the node role, subnet discovery tags | `karpenter-setup.sh` |
| Karpenter controller | Argo CD: `gitops/apps/karpenter.yaml` (OCI chart from `public.ecr.aws`) |
| EC2NodeClass and NodePool | Argo CD: `gitops/apps/karpenter-nodepool.yaml` -> `karpenter/nodepool.yaml` |
| Envoy readiness gate | Argo CD: `gitops/apps/envoy-gate.yaml` -> `envoy-gate/` |

- **Version:** set it once, in `gitops/apps/karpenter.yaml` (`targetRevision`). `karpenter-setup.sh` reads it from there so the IAM policy always matches. If the version doesn't exist, the script prints the latest release.
- **Free plan:** the NodePool only allows `m7i-flex.large` and `c7i-flex.large`, on-demand, up to 8 vCPUs in total.
- **Cilium:** new nodes start with the `node.cilium.io/agent-not-ready` taint, which Cilium removes once its agent is running.
- **Envoy readiness gate:** Cilium removes that taint as soon as the *agent* is Ready, without waiting for Envoy. So Karpenter nodes also get `cilium-on-eks/envoy-not-ready`, which the `envoy-gate` DaemonSet (`envoy-gate/`, deployed by Argo CD) removes once **both** the agent and `cilium-envoy` are Ready. Its init container does the waiting, and a `pause` container keeps the pod running. See how long each node waited with `kubectl -n kube-system logs -l app=envoy-gate -c wait-and-untaint`. The managed system node isn't gated: it boots before Argo CD exists.
- **Teardown:** `down.sh` stops Argo CD, deletes the NodePool and EC2NodeClass (terminating Karpenter's instances), deletes the cluster, then the CloudFormation stack. Karpenter's instances aren't part of the cluster's CloudFormation, so this order matters.

Watch it work:

```bash
kubectl get nodepools,nodeclaims
kubectl get nodes -L karpenter.sh/nodepool,node.kubernetes.io/instance-type
kubectl -n kube-system logs deploy/karpenter -f
```

## Rough cost (ap-southeast-2, USD, check current pricing)

| Item | Approx. per hour |
| --- | --- |
| EKS control plane (standard support) | $0.10 |
| m7i-flex.large on-demand (per node: 1 system node + whatever Karpenter adds) | ~$0.10–0.13 each |
| 2 x public IPv4 addresses | $0.01 |
| Disks | < $0.01 |
| **Total, 2 nodes running** | **~$0.30–0.37/hour** |

On the Free plan this comes out of your credits. A 3-hour session uses about $1 of them. Leaving the cluster running uses roughly $8–9 a day, so run `./down.sh` every time, and keep an eye on remaining credits and the plan's expiry date in the Billing console.

## Open a node shell

```bash
INSTANCE_ID=$(kubectl get node <node-name> -o jsonpath='{.spec.providerID}' | cut -d/ -f5)
aws ssm start-session --target "$INSTANCE_ID" --region ap-southeast-2
# inside the session:
enter-admin-container
sudo sheltie
```

## Notes

- Nodes get public IPs because the default VPC only has public subnets. Pods get private VPC IPs, and Cilium masquerades their internet traffic through the node.
- Each instance type has a limited number of ENIs and IPs, which caps pods per node (roughly 29 on a `.large`). That's fine for the lab.
- Default VPC subnets aren't tagged for load balancers (`kubernetes.io/role/elb`). That matters from chapter 4 onwards.
