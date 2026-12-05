# Chapter 2 — Cilium on EKS, managed by GitOps

**Blog post:** _TODO: link to radhanadomala.com post_

The lab cluster from `00-cluster` already runs Cilium in **ENI mode** with **kube-proxy replacement**: no AWS VPC CNI, no kube-proxy. This chapter hands Cilium over to **Argo CD**, so every change from here on is a Git commit.

## What gets built

```
Argo CD (Helm, bootstrap only)
 ├── Application "cilium"   → Cilium Helm chart + 00-cluster/cilium-values.yaml from this repo
 └── Application "root"     → everything in gitops/apps/ (later chapters)
```

## Run it

1. Push this repo to GitHub first (Argo CD reads `cilium-values.yaml` and `gitops/` from there).
2. With the lab cluster up:

```bash
chmod +x install-argocd.sh
./install-argocd.sh
```

It prints the Argo CD URL (via port-forward) and the admin password. Both Applications should show **Synced** and **Healthy**.

Run it again after every `../00-cluster/up.sh`, since the cluster is rebuilt from scratch each time.

## Design decisions (and why)

| Decision | Why |
| --- | --- |
| Argo CD installed with Helm | Argo CD can't deploy itself before it exists. Everything after it goes through Git. |
| Cilium installed by `up.sh` first, then adopted | The CNI has to exist before any pod, including Argo CD, can run. Argo CD uses the **same chart version and release name**, so it takes over the existing resources instead of recreating them. |
| Cilium Application created by the script, not in `gitops/apps/` | The API server endpoint and VPC CIDR change on every rebuild. They're injected as Helm parameters; the rest of the config lives in Git. |
| `prune: false` for Cilium | A mistake in Git should never delete parts of the CNI. |
| `hubble.tls.auto.method: cronJob` | Otherwise the chart generates new certificates on every render, and Argo CD shows Cilium as permanently OutOfSync. |
| `ignoreDifferences` on Cilium's cert secrets | Cilium creates and rotates these itself. |
| `rollOutCiliumPods: true` | A config change only updates the `cilium-config` ConfigMap. Without this, Argo CD shows **Synced** while the agents keep running the old config. |

## Check a values change before pushing

`check-cilium-values.sh` uses [chartdelta](https://github.com/rdomala-netizen/chartdelta) to validate `00-cluster/cilium-values.yaml` offline:

1. **Ignored keys:** typos or wrong nesting that Helm would silently skip
2. **Rendered diff:** exactly which Kubernetes resources change, compared with the last commit

```bash
pip install chartdelta
./check-cilium-values.sh                    # uncommitted changes vs HEAD
BASE_REF=HEAD~1 ./check-cilium-values.sh    # the last commit vs the one before
```

## Try a GitOps change

Edit `00-cluster/cilium-values.yaml`, for example turn on the Bandwidth Manager:

```yaml
bandwidthManager:
  enabled: true
```

Run `./check-cilium-values.sh`, then commit and push. Argo CD picks it up within about 3 minutes (or click **Refresh**), rolls out the Cilium agents, and you can confirm with:

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep -i bandwidth
```

## Rules from now on

- Don't run `helm upgrade cilium`: Argo CD owns the release and would revert it.
- New components for later chapters go in `gitops/apps/` as Argo CD Applications.