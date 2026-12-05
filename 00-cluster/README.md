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

Both modes: default VPC (public subnets, so **no NAT gateway**), a managed node group of **2 x Bottlerocket, on-demand `m7i-flex.large`** (free-tier eligible, for AWS Free plan accounts), 20 GiB gp3 disks, no control plane logging.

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

## Rough cost (ap-southeast-2, USD, check current pricing)

| Item | Approx. per hour |
| --- | --- |
| EKS control plane (standard support) | $0.10 |
| 2 x m7i-flex.large on-demand | ~$0.20–0.25 |
| 2 x public IPv4 addresses | $0.01 |
| Disks | < $0.01 |
| **Total** | **~$0.30–0.37/hour** |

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
