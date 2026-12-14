# Security

This is a personal learning lab for running Cilium on Amazon EKS. It is not production software, and the clusters it builds are short-lived.

## Reporting a problem

If you find a security problem, please report it privately instead of opening a public issue. For example:

- a credential, key or account detail committed to the repo
- a manifest, policy or script that would be unsafe to copy into a real cluster
- a way for a change to this repo to do more on the lab cluster than it should

Use **Report a vulnerability** on the repo's [Security tab](https://github.com/rdomala-netizen/cilium-on-eks/security/advisories/new). Only the repo owner can see the report.

This is a side project, so replies may take a few days.

## How the repo is protected

- `main` only changes through pull requests. Force-pushes and deletion are blocked.
- Argo CD deploys this repo through the `cilium-on-eks` project ([gitops/apps/project.yaml](gitops/apps/project.yaml)). The project limits which repos and charts it may use, which namespaces it may deploy into, and which cluster-wide resources it may create.
- Secrets are never stored in Git. They come from AWS Secrets Manager through External Secrets.
- GitHub secret scanning and push protection are on.
