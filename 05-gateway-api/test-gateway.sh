#!/usr/bin/env bash
# Chapter 5: send requests through the Gateway's AWS load balancer and show where they went.
# Read-only. Run from your laptop: this is real internet traffic through the NLB.
#
# Usage:  ./test-gateway.sh            # 100 requests for the split
#         N=200 ./test-gateway.sh

set -uo pipefail
N="${N:-100}"

ADDR="$(kubectl -n web get gateway web -o jsonpath='{.status.addresses[0].value}' 2>/dev/null)"
if [[ -z "$ADDR" ]]; then
  echo "The Gateway has no address yet. Check: kubectl -n web get gateway web"
  exit 1
fi
echo "Gateway address: $ADDR"

code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }
# One request -> one line: "<body> (HTTP <status>)", so the split also counts status codes
one() {
  local r; r="$(curl -s --max-time 10 -w '\n%{http_code}' "$@")"
  printf '%s (HTTP %s)\n' "$(printf '%s' "${r%$'\n'*}" | tr -d '\n')" "${r##*$'\n'}"
}

# A new NLB takes a few minutes before its DNS name resolves and targets are healthy.
# Any HTTP status means the NLB and Envoy answered; 000 means nothing answered yet.
for _ in $(seq 1 30); do
  [[ "$(code "http://$ADDR/")" != "000" ]] && break
  echo "  waiting for the load balancer to answer..."; sleep 10
done

echo
RESP="$(curl -s --max-time 10 -w '\n%{http_code}' "http://$ADDR/")"
SINGLE_CODE="${RESP##*$'\n'}"
SINGLE_BODY="$(printf '%s' "${RESP%$'\n'*}" | tr -d '\n')"
echo "Single request:            ${SINGLE_BODY:-<empty body>} (HTTP $SINGLE_CODE)"
if [[ "$SINGLE_CODE" == "404" ]]; then
  echo "  404 with an empty body is Envoy itself: the Gateway works but no HTTPRoute matches."
  echo "  Check: kubectl -n web get httproute; and the listener's attachedRoutes on the Gateway."
fi
echo
echo "Split over $N requests (no header):"
for _ in $(seq 1 "$N"); do one "http://$ADDR/"; done | sort | uniq -c | sed 's/^/  /'
echo
echo "20 requests with x-canary: true:"
for _ in $(seq 1 20); do one -H 'x-canary: true' "http://$ADDR/"; done | sort | uniq -c | sed 's/^/  /'
echo
echo "Chapter 3 backend through the Gateway:"
printf '  %-28s %s\n' "GET  /shop/get"         "$(code "http://$ADDR/shop/get")"
printf '  %-28s %s\n' "GET  /shop/status/200"  "$(code "http://$ADDR/shop/status/200")"
printf '  %-28s %s\n' "POST /shop/post"        "$(code -X POST "http://$ADDR/shop/post")"