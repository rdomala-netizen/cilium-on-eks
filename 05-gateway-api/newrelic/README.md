# Chapter 5 — New Relic: golden signals for the Gateway

Chapter 4 measured the golden signals with Prometheus and Grafana inside the cluster. This chapter sends the same Hubble metrics, plus node and pod metrics, to **New Relic**, and measures the four signals for traffic coming in through the Gateway.

The license key never touches Git: it lives in **AWS Secrets Manager**, and the **External Secrets Operator (ESO)** copies it into a Kubernetes Secret.

## How the pieces fit

```
AWS Secrets Manager                      cluster
  cilium-lab/newrelic-license  ──ESO──▶  Secret newrelic/newrelic-license
        ▲                                        │
        │ Pod Identity (read-only,               ▼
        │ cilium-lab/* only)              nri-bundle ──────────────▶ New Relic
                                           ├─ newrelic-infrastructure   node / pod / container metrics
                                           ├─ kube-state-metrics        object state
                                           ├─ nri-kube-events           Kubernetes events
                                           └─ newrelic-prometheus-agent scrapes hubble-metrics:9965
                                                                        (newrelic.io/scrape: "true")
```

| File | What it does |
| --- | --- |
| `00-cluster/eso-setup.sh` | IAM policy (read `cilium-lab/*` secrets only) and a Pod Identity association for ESO. Run by `up.sh`. |
| `gitops/apps/external-secrets.yaml` | ESO Helm chart, sync wave -1 |
| `gitops/apps/newrelic-license.yaml` | This folder: the ClusterSecretStore and the ExternalSecret |
| `gitops/apps/newrelic.yaml` | nri-bundle 9.0.1, sync wave 1 |
| `00-cluster/cilium-values.yaml` | `hubble.metrics.serviceAnnotations`, so New Relic's Prometheus agent finds Hubble's metrics |

kube-prometheus-stack from chapter 4 stays: the Hubble ServiceMonitor needs its CRDs, and having Grafana alongside lets you compare the two views of the same counters.

## One-time setup (outside Git)

1. Use a **personal** New Relic account (the free tier allows 100 GB of ingest a month). Copy an **ingest license key** from *API keys*. EU accounts work too: the key tells the agents which region to send to.
2. Store it in Secrets Manager, without leaving it in your shell history:
   ```bash
   read -rs NR_KEY      # paste the key, press Enter (nothing is shown)
   aws secretsmanager create-secret --region ap-southeast-2 \
     --name cilium-lab/newrelic-license --secret-string "$NR_KEY"
   unset NR_KEY
   ```
   The secret is kept when the cluster is torn down, so the next lab cluster reuses it. Secrets Manager charges about USD 0.40 a month per secret; delete it when you finish the series:
   `aws secretsmanager delete-secret --region ap-southeast-2 --secret-id cilium-lab/newrelic-license --force-delete-without-recovery`

## Bring it up

On a running cluster (if it was created before this chapter, run `CLUSTER_NAME=cilium-lab ./00-cluster/eso-setup.sh` once), commit and push the files above. Then:

```bash
kubectl -n external-secrets get pods                    # 3 pods Running
kubectl get clustersecretstore aws-secrets-manager      # READY True
kubectl -n newrelic get externalsecret newrelic-license # SecretSynced, READY True
kubectl -n newrelic get pods                            # nri-bundle pods Running
kubectl -n kube-system get svc hubble-metrics -o jsonpath='{.metadata.annotations}'; echo
```

In New Relic, the cluster appears under *Kubernetes* as `cilium-lab` within a few minutes.

## Golden signals in NRQL

Hubble's counters arrive as `Metric` data with the same names and labels as in Prometheus. Run these in the *Query your data* page. They are a starting point: check the label values you actually get first with
`FROM Metric SELECT uniques(destination_workload), uniques(source_workload) WHERE metricName = 'hubble_http_requests_total' SINCE 30 minutes ago`.

| Signal | NRQL |
| --- | --- |
| Traffic (requests/s) | `FROM Metric SELECT rate(sum(hubble_http_requests_total), 1 second) WHERE destination_namespace = 'web' FACET destination_workload TIMESERIES` |
| Errors (% 5xx) | `FROM Metric SELECT filter(sum(hubble_http_requests_total), WHERE status LIKE '5%') * 100 / sum(hubble_http_requests_total) WHERE destination_namespace = 'web' TIMESERIES` |
| Latency (p95) | `FROM Metric SELECT bucketPercentile(hubble_http_request_duration_seconds_bucket, 95) WHERE destination_namespace = 'web' FACET destination_workload TIMESERIES` |
| Saturation (Envoy CPU) | `FROM K8sContainerSample SELECT average(cpuUsedCores) WHERE containerName = 'cilium-envoy' FACET nodeName TIMESERIES` |

## Troubleshooting

- **ExternalSecret not READY:** `kubectl -n newrelic describe externalsecret newrelic-license`.
  - `AccessDeniedException`: the secret name doesn't start with `cilium-lab/`, or it's in another region.
  - `unable to create session` / no credentials: the Pod Identity association is missing (`eksctl get podidentityassociation --cluster cilium-lab`), or ESO's pods started before it existed. Restart them: `kubectl -n external-secrets rollout restart deploy`.
- **nri-bundle pods in `CreateContainerConfigError`:** the `newrelic-license` Secret doesn't exist yet. They recover by themselves once ESO creates it.
- **No `hubble_*` metrics in New Relic:** check the annotations on `kube-system/hubble-metrics`, then the agent's logs: `kubectl -n newrelic logs -l app.kubernetes.io/name=newrelic-prometheus-agent --tail=50`.
