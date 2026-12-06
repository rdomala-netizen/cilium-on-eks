# Chapter 1 — What's in my node's kernel?

**Blog post:** _TODO: link to radhanadomala.com post_

Before changing anything about networking on EKS, look at what is already running on a node: which eBPF programs are attached, how Services are implemented (iptables or eBPF maps), and who enforces NetworkPolicy.

## What this chapter shows

- The five eBPF networking hooks (XDP, TC, socket, kprobes, tracepoints) and which ones an EKS node actually uses
- That the AWS VPC CNI network policy agent already uses eBPF
- How a Cilium node replaces iptables Service rules with eBPF map entries

## Run it

Requirements: `kubectl` pointing at the cluster. Nothing is installed or changed; the script only reads.

```bash
chmod +x inspect-node.sh
./inspect-node.sh                 # first node in the cluster
./inspect-node.sh <node-name>     # a specific node
```

Output is printed and saved to `output/<context>-<timestamp>.txt`.

## What to compare

| Question | Where to look in the output |
| --- | --- |
| Is kube-proxy still running? | "Networking DaemonSets" |
| Is Cilium replacing kube-proxy? | `kube-proxy-replacement` in config, `KubeProxyReplacement` in agent status |
| Is Cilium chained with the VPC CNI or in ENI mode? | `cni-chaining-mode`, `ipam` |
| Which hooks are in use? | "bpftool net show" and "program types" |
| How many Services are eBPF map entries? | "Services as eBPF map entries" |
| How much iptables is left? | `KUBE-SVC chains` vs `CILIUM chains` |

## Go deeper: follow one pod into eBPF

`explore-bpf.sh` picks a running pod (or the one you name) and follows it down the stack: its interface on the node, the program attached to that interface, the maps the program uses, the program's bytecode, and the pod's policy map.

```bash
./explore-bpf.sh                      # first non-system pod it finds
./explore-bpf.sh argocd/<pod-name>    # a specific pod
```

## Sample output

[`sample-output/cilium-eni-kpr.txt`](sample-output/cilium-eni-kpr.txt): a node on the lab cluster running Cilium 1.20 in ENI mode with kube-proxy replacement (EKS 1.36, Bottlerocket 1.70, `m7i-flex.large`). Account-specific identifiers are masked.
