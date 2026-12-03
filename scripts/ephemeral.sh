#!/usr/bin/env bash
# Post one ephemeral job through the Main Server.   ./scripts/ephemeral.sh <seconds>
MAIN=${MAIN:-http://localhost:8080}
D=${1:-60}
curl -s -X POST "$MAIN/work" -H 'content-type: application/json' -d "{\"type\":\"ephemeral\",\"durationSec\":$D}"; echo
