# gitops/apps

Argo CD Applications managed by the `root` app (see `../root.yaml`).
Each chapter adds its Application here. Argo CD only reads `.yaml` / `.json` files, so this README is ignored.

Cilium is **not** here: its Application is created by `02-cilium-gitops/install-argocd.sh`, because it needs cluster-specific values (the API server endpoint and VPC CIDR) that change every time the lab cluster is rebuilt.
