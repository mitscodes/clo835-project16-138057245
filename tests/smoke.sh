#!/usr/bin/env bash
# Local smoke test (no Kubernetes): real Redis + the three services + a fake Kubernetes API.
# Needs: redis-server, node, curl.  Run from the repo root after `npm ci` in each app/ folder.
set -euo pipefail
ID=138057245; PW=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d " \n"); T=$(mktemp -d); cd "$(dirname "$0")/.."
pids=()
cleanup() { kill "${pids[@]}" 2>/dev/null || true; rm -rf "$T"; }
trap cleanup EXIT
export STUDENT_ID=$ID QUEUE_NAME=orch-$ID REDIS_HOST=127.0.0.1 REDIS_PORT=16379 REDIS_PASSWORD=$PW
mkdir -p "$T/sa"; head -c 12 /dev/urandom | od -An -tx1 | tr -d " \n" > "$T/sa/token"; echo orch-$ID > "$T/sa/namespace"
redis-server --port 16379 --requirepass $PW --save "" --appendonly no >/dev/null & pids+=($!)
OUT=$T/jobs.jsonl node tests/fake-k8s.js & pids+=($!)
sleep 1
PORT=18081 SA_DIR=$T/sa K8S_API_URL=http://127.0.0.1:18080 node app/orchestrator/server.js >$T/orch.log & pids+=($!)
PORT=18082 ORCH_URL=http://127.0.0.1:18081 node app/main/server.js >$T/main.log & pids+=($!)
POD_NAME=w1 node app/worker/worker.js >$T/w1.log & pids+=($!)
sleep 2
MAIN=http://127.0.0.1:18082
echo "--- quick request";  curl -s $MAIN/ping; echo
echo "--- queue burst via Main Server (6 jobs x 2s, 1 worker)"
curl -s -X POST $MAIN/work -H 'content-type: application/json' -d '{"type":"queue","durationSec":2,"count":6}' | cut -c1-200; echo
echo "--- BullMQ keys in Redis:"; redis-cli -p 16379 -a $PW --no-auth-warning keys 'bull:*' | sort | head -20
echo "--- wait/active lengths right now:"
redis-cli -p 16379 -a $PW --no-auth-warning llen bull:orch-$ID:wait
redis-cli -p 16379 -a $PW --no-auth-warning llen bull:orch-$ID:active
echo "--- ephemeral job via Main Server"
curl -s -X POST $MAIN/work -H 'content-type: application/json' -d '{"type":"ephemeral","durationSec":5}'; echo
echo "--- latency probe while the queue drains (10 samples)"
for i in $(seq 1 10); do curl -s -o /dev/null -w '%{time_total}\n' $MAIN/ping; sleep 1; done | sort -n | tail -3
curl -s http://127.0.0.1:18081/queueStats; echo
echo "--- readyz"; curl -s http://127.0.0.1:18081/readyz; echo
echo "--- RBAC self test"
curl -s http://127.0.0.1:18081/selfTest/orch-$ID; echo
curl -s http://127.0.0.1:18081/selfTest/default; echo
echo "--- bad input"
curl -s -X POST $MAIN/work -H 'content-type: application/json' -d '{"type":"queue","durationSec":99999}'; echo
curl -s -X POST $MAIN/work -H 'content-type: application/json' -d '{"type":"nope"}'; echo
sleep 6; curl -s http://127.0.0.1:18081/queueStats; echo
J=$(redis-cli -p 16379 -a $PW --no-auth-warning keys "bull:orch-$ID:*" | grep -E ':1$' | head -1); echo "job hash key: $J"
curl -s http://127.0.0.1:18081/jobs/1; echo
echo "--- fake k8s received:"; cut -c1-400 $T/jobs.jsonl
echo "--- worker log (tail)"; tail -3 $T/w1.log
