#!/usr/bin/env bash
# Latency probe: one line per second against the Main Server. Leave it running for the whole demo.
#   ./scripts/probe.sh                 prints to the screen
#   ./scripts/probe.sh evidence/x.log  prints and also appends to a file
MAIN=${MAIN:-http://localhost:8080}
OUT=${1:-/dev/null}
echo "probing $MAIN/ping once per second (a line marked SPIKE means > 500 ms)"
while true; do
  r=$(curl -s -o /dev/null -m 5 -w '%{http_code} %{time_total}' "$MAIN/ping" || echo "000 5.000")
  code=${r% *}; sec=${r#* }
  ms=$(awk -v s="$sec" 'BEGIN{printf "%.1f", s*1000}')
  flag=$(awk -v m="$ms" -v c="$code" 'BEGIN{print (m>500||c!=200)?"  <-- SPIKE":""}')
  line="$(date +%T.%3N)  http=$code  latency_ms=$ms$flag"
  echo "$line" | tee -a "$OUT"
  sleep 1
done
