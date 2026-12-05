# Cilium on EKS

A hands-on series for EKS engineers: each chapter takes something you already know from AWS and shows the Cilium equivalent on a real EKS cluster. Every chapter has a folder here and a blog post on [radhanadomala.com](https://radhanadomala.com).

| # | Chapter | Folder | Post |
| --- | --- | --- | --- |
| 0 | Lab cluster (eksctl, Bottlerocket, Cilium ENI mode) | [00-cluster](00-cluster/) | — |
| 1 | What's in my node's kernel? | [01-node-kernel](01-node-kernel/) | _coming soon_ |
| 2 | Cilium on EKS, managed by GitOps (Argo CD) | [02-cilium-gitops](02-cilium-gitops/) | _ |
| 3 | Where's my security group? Zero-trust policies | [03-zero-trust](03-zero-trust/) | _coming soon_ |

## Quick start

```bash
cd 00-cluster
./up.sh        # create the lab cluster (Cilium, EKS 1.36)
cd ../02-cilium-gitops && ./install-argocd.sh   # Argo CD takes over Cilium
cd ../00-cluster && ./down.sh -y   # tear it down when you're finished
```

See [00-cluster/README.md](00-cluster/README.md) for prerequisites, options and costs.
