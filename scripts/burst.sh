#!/usr/bin/env bash
# Post a burst of queue jobs through the Main Server.   ./scripts/burst.sh <count> <seconds-per-job>
MAIN=${MAIN:-http://localhost:8080}
N=${1:-20}; D=${2:-30}
curl -s -X POST "$MAIN/work" -H 'content-type: application/json' -d "{\"type\":\"queue\",\"count\":$N,\"durationSec\":$D}" | cut -c1-220; echo
