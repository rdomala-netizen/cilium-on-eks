# Chapter 5 — Traffic in: Cilium Gateway API behind an AWS NLB

**Blog post:** _coming soon_

On EKS, the usual way in is the AWS Load Balancer Controller: an ALB per Ingress, with routing done by AWS. Cilium can do the routing itself with the **Gateway API**: an AWS Network Load Balancer only forwards TCP to the nodes, and Envoy on each node handles paths, headers, weights and rewrites.

This chapter builds that up **one Git commit at a time**, then sends gateway traffic into chapter 3's zero-trust namespace.

## What gets built

| Resource | Namespace | Purpose |
| --- | --- | --- |
| `echo-v1` (x2), `echo-v2` (x1) | `web` | Tiny HTTP apps that reply with their version |
| Gateway `web` | `web` | Becomes the `cilium-gateway-web` LoadBalancer Service, and an internet-facing NLB |
| HTTPRoute `web` | `web` | Basic, then canary, then header routing |
| HTTPRoute `shop-api` + policy | `shop` | Chapter 3's backend at `/shop`, behind its L7 rules |
| External Secrets Operator, nri-bundle | `external-secrets`, `newrelic` | Golden signals in New Relic, license key from AWS Secrets Manager |

## Prerequisites

- Lab cluster up (`00-cluster/up.sh`, which now installs the Gateway API CRDs before Cilium), and Argo CD (`02-cilium-gitops/install-argocd.sh`)
- Chapter 3's policies at step 3 (they come back automatically from Git)

## Steps

### Step 0: turn on Gateway API

1. Commit `gitops/apps/gateway-api-crds.yaml`, `gitops/apps/gateway-demo.yaml` and this folder (with only `app.yaml` enabled). Argo CD takes over the CRDs and deploys the echo apps.
2. `00-cluster/cilium-values.yaml` has:
   ```yaml
   gatewayAPI:
     enabled: true
   ```
   If you're adding it yourself, do it on a branch, run `02-cilium-gitops/check-cilium-values.sh`, open a PR and merge. The Cilium agents and operator roll out.
3. Check: `kubectl get gatewayclass` shows `cilium` with `ACCEPTED True`.

**Order matters:** Cilium only enables Gateway API if the CRDs exist when the operator starts. If the GatewayClass never appears, restart the operator: `kubectl -n kube-system rollout restart deploy/cilium-operator`.

### Step 0b: New Relic

Set up the license key in AWS Secrets Manager and bring up ESO and nri-bundle: see [`newrelic/README.md`](newrelic/README.md). Do this before step 1, so New Relic records the Gateway from its first request.

### Steps 1–4

Each is one edit to [`manifests/kustomization.yaml`](manifests/kustomization.yaml), then commit, push, and run `./test-gateway.sh`.

| Step | Change | What it shows |
| --- | --- | --- |
| 1 | Uncomment `gateway.yaml` and `routes/01-basic.yaml` | A Gateway gets an AWS NLB; all traffic to `echo-v1` |
| 2 | Swap `01-basic` for `02-canary` | Weighted split: 90% v1, 10% v2 |
| 3 | Swap `02-canary` for `03-header` | `x-canary: true` always gets v2 |
| 4a | Uncomment `04-shop-route` | `/shop` points at chapter 3's backend, and is refused |
| 4b | Uncomment `04-shop-allow-gateway` | The Gateway's identity is allowed, with the same HTTP rules |

After step 1, the NLB takes **3–5 minutes** to become reachable. `test-gateway.sh` waits for it.

### Expected results

| | Step 1 | Step 2 | Step 3 | Step 4a | Step 4b |
| --- | --- | --- | --- | --- | --- |
| Split, no header | all `echo-v1` | ~90 / ~10 | ~90 / ~10 | ~90 / ~10 | ~90 / ~10 |
| With `x-canary: true` | all `echo-v1` | ~90 / ~10 | all `echo-v2` | all `echo-v2` | all `echo-v2` |
| `GET /shop/get` | 404 | 404 | 404 | 503 (denied) | 200 |
| `POST /shop/post` | 404 | 404 | 404 | 503 (denied) | 403 |

## Look under the hood

```bash
kubectl -n web get gateway web                       # PROGRAMMED, and the NLB's DNS name
kubectl -n web get svc cilium-gateway-web -o yaml    # the NLB annotations copied from the Gateway
kubectl -n web get httproute web -o yaml             # status.parents: Accepted / ResolvedRefs

kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &
hubble observe --server localhost:4245 -n web --protocol http --last 20
hubble observe --server localhost:4245 -n shop --from-label reserved:ingress --last 20
```

## Troubleshooting

- **Gateway has no address:** `kubectl -n web describe svc cilium-gateway-web` shows events from the AWS load balancer controller. If it says no suitable subnets were found, tag the default VPC's subnets for public load balancers:
  ```bash
  VPC=$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
  for s in $(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --query 'Subnets[].SubnetId' --output text); do
    aws ec2 create-tags --resources $s --tags Key=kubernetes.io/role/elb,Value=1
  done
  ```
- **Route not working:** check the HTTPRoute's `status.parents` conditions. `NotAllowedByListeners` means the Gateway's `allowedRoutes` doesn't include the route's namespace.

## Cost

The NLB costs roughly USD 0.03/hour plus traffic, on top of the cluster (the AWS Free plan's load balancer hours cover ALB and CLB, not NLB). `00-cluster/down.sh` deletes Gateways and LoadBalancer Services before deleting the cluster, so the NLB is removed too. The Secrets Manager secret is about USD 0.40 a month; New Relic's free tier covers this lab.
