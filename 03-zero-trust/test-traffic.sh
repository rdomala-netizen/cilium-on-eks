#!/usr/bin/env bash
# Chapter 3: run the same set of requests after each policy step and compare.
# Read-only: only runs curl inside the existing client pods.
#
#   200        allowed
#   403        reached Envoy, denied by an L7 (HTTP) rule
#   BLOCKED    dropped by an L3/L4 rule (connection timed out)
#
# Usage:  ./test-traffic.sh

set -uo pipefail

BACKEND="http://backend.shop.svc.cluster.local:8080"

req() {  # req <namespace> <deployment> <description> <curl args...>
  local ns="$1" deploy="$2" desc="$3"; shift 3
  local code
  code="$(kubectl -n "$ns" exec "deploy/$deploy" -- \
          curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@" 2>/dev/null)"
  [[ -z "$code" || "$code" == "000" ]] && code="BLOCKED"
  printf '  %-45s %s\n' "$desc" "$code"
}

echo "Policies in shop: $(kubectl -n shop get ciliumnetworkpolicies.cilium.io -o name 2>/dev/null | sed 's#.*/##' | tr '\n' ' ')"
echo
echo "frontend (shop):"
req shop frontend "GET  backend /get"              "$BACKEND/get"
req shop frontend "GET  backend /status/200"       "$BACKEND/status/200"
req shop frontend "POST backend /post"             -X POST "$BACKEND/post"
req shop frontend "GET  backend /headers"          "$BACKEND/headers"
req shop frontend "GET  https://api.github.com"    https://api.github.com
req shop frontend "GET  https://example.com"       https://example.com
echo
echo "intruder (other namespace):"
req other intruder "GET  backend /get"             "$BACKEND/get"
