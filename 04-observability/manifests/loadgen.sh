#!/bin/sh
# Sends a steady stream of requests to web (which forwards them to api). The mix comes from environment variables:
#   RATE          requests per second
#   ERROR_PCT     % of requests that ask for an HTTP 500        (/status/500)
#   SLOW_PCT      % of requests that take SLOW_SECONDS to answer (/delay/N)
#   SLOW_SECONDS  how slow the slow requests are
#   POST_PCT      % of the remaining requests sent as POST      (/post), the rest are GET /get

TARGET="${TARGET:-http://web:8080}"
INTERVAL="$(awk "BEGIN { print 1 / ${RATE:-4} }")"
echo "loadgen: rate=${RATE}/s errors=${ERROR_PCT}% slow=${SLOW_PCT}% (${SLOW_SECONDS}s) post=${POST_PCT}%"

while true; do
  r=$((RANDOM % 100))
  if [ "$r" -lt "${ERROR_PCT:-0}" ]; then
    path="/status/500"; method="GET"
  elif [ "$r" -lt $(( ${ERROR_PCT:-0} + ${SLOW_PCT:-0} )) ]; then
    path="/delay/${SLOW_SECONDS:-1}"; method="GET"
  elif [ "$((RANDOM % 100))" -lt "${POST_PCT:-0}" ]; then
    path="/post"; method="POST"
  else
    path="/get"; method="GET"
  fi
  # Background each request so slow responses don't lower the request rate
  curl -s -o /dev/null --max-time 15 -X "$method" "$TARGET$path" &
  sleep "$INTERVAL"
done
