# Chapter 3 — Where's my security group? Zero-trust policies on EKS

**Blog post:** _coming soon_

Security groups decide traffic by IP and port. On Kubernetes, pod IPs change constantly, so Cilium decides by **identity** (pod labels) instead, and can go further than a security group: HTTP methods and paths, and egress by DNS name.

This chapter adds policies to a small demo app **one Git commit at a time**, and watches each step in Hubble.

## The demo app

| Pod | Namespace | Role |
| --- | --- | --- |
| `frontend` | `shop` | Client that should be allowed to call the backend |
| `backend` (x2) | `shop` | HTTP API ([go-httpbin](https://github.com/mccutchen/go-httpbin)) on port 8080 |
| `intruder` | `other` | Client in another namespace that should be blocked |

Argo CD deploys it from [`manifests/`](manifests/) through the `zero-trust-demo` Application in `gitops/apps/`.

## Prerequisites

- Lab cluster up (`00-cluster/up.sh`) and Argo CD installed (`02-cilium-gitops/install-argocd.sh`)
- Hubble CLI: `brew install hubble`

## Steps

Each step is one edit to [`manifests/kustomization.yaml`](manifests/kustomization.yaml), then commit, push, and run `./test-traffic.sh`.

| Step | Change in `kustomization.yaml` | What it shows |
| --- | --- | --- |
| 0 | App only | Default Kubernetes: everything can talk to everything |
| 1 | Uncomment `01-default-deny` | Deny all in `shop`, except DNS |
| 2 | Uncomment both `02-...` files | Identity-based L4 allow: frontend → backend:8080 |
| 3 | Comment out `02-backend-ingress-l4`, uncomment `03-backend-ingress-l7` | L7: only `GET /get` and `GET /status/*` |

### Expected results from `./test-traffic.sh`

`200` = allowed, `403` = denied by an HTTP rule (Envoy answered), `BLOCKED` = dropped by an L3/L4 rule.

| Request | Step 0 | Step 1 | Step 2 | Step 3 |
| --- | --- | --- | --- | --- |
| frontend → `GET /get` | 200 | BLOCKED | 200 | 200 |
| frontend → `GET /status/200` | 200 | BLOCKED | 200 | 200 |
| frontend → `POST /post` | 200 | BLOCKED | 200 | 403 |
| frontend → `GET /headers` | 200 | BLOCKED | 200 | 403 |
| frontend → `api.github.com` | 200 | BLOCKED | BLOCKED | BLOCKED |
| frontend → `example.com` | 200 | BLOCKED | BLOCKED | BLOCKED |
| intruder → `GET /get` | 200 | BLOCKED | BLOCKED | BLOCKED |

### Coming in chapter 6: egress by DNS name

`policies/04-frontend-egress-fqdn.yaml` allows the frontend to reach `api.github.com` and nothing else on the internet, by DNS name rather than IP. It's covered in chapter 6, alongside Egress Gateway, as part of controlling traffic that leaves the cluster.

## Sample output

Results from a real run are in [`sample-output/`](sample-output/): the test results for each step, Hubble flows (drops, HTTP and DNS), and the Envoy timing measurements.

## Watch it in Hubble

```bash
kubectl -n kube-system port-forward svc/hubble-relay 4245:80 &

hubble observe --server localhost:4245 -n shop --verdict DROPPED -f   # L3/L4 drops
hubble observe --server localhost:4245 -n shop --protocol http -f     # HTTP requests and 403s
hubble observe --server localhost:4245 -n shop --protocol dns -f      # DNS lookups (steps 1+)
```

Or the service map: `kubectl -n kube-system port-forward svc/hubble-ui 12000:80`, then open http://localhost:12000 and pick the `shop` namespace.

## Bonus: agent ready isn't datapath ready

The Cilium agent removes the `node.cilium.io/agent-not-ready` taint as soon as **it** is ready. Envoy runs as a separate DaemonSet (`cilium-envoy`) and can take longer. In that gap, pods can start on the node while L7 policies, Gateway API and Ingress traffic don't work yet.

Measure the gap on fresh nodes, right after `up.sh`:

```bash
./measure-envoy-race.sh
```

To get another fresh node later, scale the node group up by one:

```bash
eksctl scale nodegroup --cluster cilium-lab --region ap-southeast-2 \
  --name bottlerocket-spot --nodes 3 --nodes-max 3
```

## Notes

- **L4 and L7 rules for the same port don't mix well.** An L4-only rule for frontend → backend:8080 alongside an L7 rule would allow every request. That's why step 3 replaces the step 2 policy (same name) instead of adding to it.
- **Default deny needs DNS.** Without the DNS egress rule in step 1, pods can't resolve Service names at all.
- **`toFQDNs` depends on the DNS proxy.** It only works because step 1's DNS rule sends lookups through Cilium, which learns the IPs `api.github.com` resolves to.
