#!/usr/bin/env bash
# Redact AWS account details from script output before publishing it.
#
# Usage:  ./redact.sh <file>              -> writes <file>.redacted.txt next to it
#         ./redact.sh <file> > out.txt    -> (with -o -) prints to stdout instead
#
# Replaces:
#   - 12-digit AWS account IDs           123456789012            -> XXXXXXXXXXXX
#   - EKS API endpoints                  ABC123....gr7.<region>.eks.amazonaws.com -> XXXX.eks.amazonaws.com
#   - kubeconfig user in eksctl contexts you@cilium-lab.<region>.eksctl.io -> user@cilium-lab...
#   - node names                         ip-172-31-40-58.<region>.compute.internal -> ip-x-x-x-x.<region>.compute.internal
#   - IPv4 addresses (keeps first two octets so the VPC range is still visible)  172.31.40.58 -> 172.31.x.x
#   - AWS resource IDs                   i-0abc..., eni-..., vpc-..., subnet-..., sg-..., vol-..., ami-..., lt-...
#   - MAC addresses
#
# Always skim the result before publishing: no pattern list catches everything.

set -euo pipefail

IN="${1:?usage: ./redact.sh <file> [-o -]}"
[[ -f "$IN" ]] || { echo "No such file: $IN"; exit 1; }

redact() {
  perl -pe '
    s/\b\d{12}\b/XXXXXXXXXXXX/g;
    s/\b[A-F0-9]{32}\.[a-z0-9]+\.[a-z0-9-]+\.eks\.amazonaws\.com/XXXX.eks.amazonaws.com/gi;
    s/\b[\w.+-]+@([\w-]+\.[\w-]+\.eksctl\.io)/user\@$1/g;
    s/\bip-\d{1,3}-\d{1,3}-\d{1,3}-\d{1,3}\b/ip-x-x-x-x/g;
    s/\b(\d{1,3}\.\d{1,3})\.\d{1,3}\.\d{1,3}\b/$1.x.x/g;
    s/\b(i|eni|vpc|subnet|sg|vol|ami|lt|rtb|igw|nat)-[0-9a-f]{8,17}\b/$1-xxxxxxxx/g;
    s/\b([0-9a-f]{2}:){5}[0-9a-f]{2}\b/xx:xx:xx:xx:xx:xx/gi;
  ' "$IN"
}

if [[ "${2:-}" == "-o" && "${3:-}" == "-" ]]; then
  redact
else
  OUT="${IN%.txt}.redacted.txt"
  redact > "$OUT"
  echo "Wrote $OUT"
  echo "Changed lines: $(diff "$IN" "$OUT" | grep -c '^>' || true)"
fi