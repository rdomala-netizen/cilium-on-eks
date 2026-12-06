# Chapter 4 — Where are my VPC Flow Logs? Golden signals with Hubble and Grafana

**Blog post:** _coming soon_

VPC Flow Logs tell you that two IPs exchanged packets. They can't tell you that `POST /orders` started failing, or that one service's P99 latency jumped. Hubble can: for traffic going through Envoy, it records every HTTP request's method, path, status code and duration, and exports them as Prometheus metrics, with no changes to the app.

This chapter sets up the **golden signals** (throughput, errors, latency, plus saturation from node metrics) and then changes the app's behaviour **through Git** to watch each signal move.

Part 2 of this chapter adds [`httpmon`](https://github.com/rdomala-netizen/httpmon), a small eBPF agent written from scratch, to compare against Hubble on the same dashboard.

## What gets built

| Component | Where | Purpose |
| --- | --- | --- |
| kube-prometheus-stack | `monitoring` | Prometheus (6h retention) and Grafana; no Alertmanager |
| Cilium + Hubble metrics | `kube-system` | Agent, operator and Hubble metrics, incl. `httpV2` labelled by workload, plus dashboards |
| `web` (nginx, x2) | `signals` | Front service: proxies every request to `api` |
| `api` (go-httpbin, x2) | `signals` | The API behind it |
| `loadgen` | `signals` | Steady traffic to `web`; its mix of errors and slow requests lives in `kustomization.yaml` |
| L7 visibility policies | `signals` | Send both hops through Envoy, so Hubble sees HTTP for `web` and `api` |

Every request makes two hops (`loadgen → web → api`), so Hubble UI draws a chain, and each workload gets its own golden signals. An error or slow response from `api` also shows up at `web`.

## Steps

### Step 0: monitoring stack

Commit `gitops/apps/monitoring.yaml`. Argo CD installs kube-prometheus-stack (including the ServiceMonitor CRDs that step 1 needs).

```bash
kubectl -n monitoring get pods
kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 --decode; echo
kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
# open http://localhost:3000  (user: admin)
```

### Step 1: Cilium and Hubble metrics (a PR to `cilium-values.yaml`)

Add the settings from [`cilium-values-metrics.yaml`](cilium-values-metrics.yaml) to `00-cluster/cilium-values.yaml`, merging the `operator:` block into the existing one. Then:

```bash
cd ../02-cilium-gitops && ./check-cilium-values.sh
```

It should report no ignored keys. Open a PR, merge, and let the Cilium pods roll. In Grafana, the **Cilium** and **Hubble** dashboards appear (from ConfigMaps in `monitoring`), and Prometheus has `hubble_http_requests_total`... once there's HTTP traffic through Envoy.

### Step 2 onwards: the golden signals

Commit `gitops/apps/signals-demo.yaml` to deploy the app. Then change one value at a time in [`manifests/kustomization.yaml`](manifests/kustomization.yaml), commit and push:

| Step | Change | Signal | What to look for in Grafana |
| --- | --- | --- | --- |
| 2 | Deploy (`RATE=4`) | Baseline | ~4 req/s to `web` and to `api`, 100% success |
| 3 | `RATE=12` | Throughput | Request rate triples on both hops |
| 4 | `ERROR_PCT=20` | Errors | A `500` series appears at `api` *and* at `web`; success rate ~80% |
| 5 | `SLOW_PCT=10` (with `SLOW_SECONDS=2`) | Latency | P50 stays low; P95 and P99 jump towards 2s, on both hops |
| 6 | `api` replicas `2` → `6` (the `replicas:` block) | Saturation | New `api` pods go Pending, Karpenter launches a node, they start. Watch `kubectl get nodeclaims,nodes -w` |

For saturation, the kube-prometheus-stack **Node Exporter / Nodes** and **Kubernetes / Compute Resources** dashboards show CPU, memory and network per node and pod. Set `api` back to `2` and Karpenter removes the extra node about 2 minutes later.

## Hubble UI

```bash
kubectl -n kube-system port-forward svc/hubble-ui 12000:80   # open http://localhost:12000
```

Pick the `signals` namespace: `loadgen → web → api`, with HTTP methods and paths on each box. The load generator runs all the time, so the map is always busy.

## Dashboards and queries

Look for the Hubble HTTP dashboard (by workload) and select `web` or `api` as the destination workload. If it isn't in the Cilium chart's dashboards for your version, import the L7 HTTP metrics dashboard JSON from the Cilium repository.

The same signals in PromQL:

```promql
# Throughput: requests per second, by destination workload
sum by (destination_workload) (rate(hubble_http_requests_total{destination_namespace="signals"}[1m]))

# Errors: share of responses that are 5xx
sum(rate(hubble_http_requests_total{destination_namespace="signals", status=~"5.."}[1m]))
  / sum(rate(hubble_http_requests_total{destination_namespace="signals"}[1m]))

# Latency: P50 / P95 / P99
histogram_quantile(0.99, sum by (le) (rate(hubble_http_request_duration_seconds_bucket{destination_namespace="signals"}[5m])))
```

Exact metric and label names can differ between Cilium versions: check them in Prometheus (**Graph**, then start typing `hubble_http`).

## Notes

- **No L7 policy, no HTTP metrics.** Hubble only sees HTTP for traffic that goes through Envoy. `http: [{}]` allows everything, while turning visibility on.
- **The knobs are Git changes.** `configMapGenerator` gives the ConfigMap a new name whenever a value changes, so the loadgen pod restarts with the new mix, with no manual restart needed.
- **Resources:** the stack adds roughly 1.5 GiB of memory across the two nodes.
