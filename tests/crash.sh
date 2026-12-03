#!/usr/bin/env bash
# Local test of the crash-recovery claim: SIGKILL a worker mid-job, a second worker must finish the job.
set -euo pipefail
ID=138057245; PW=$(head -c 8 /dev/urandom | od -An -tx1 | tr -d " \n"); T=$(mktemp -d); cd "$(dirname "$0")/.."
pids=(); cleanup() { kill "${pids[@]}" 2>/dev/null || true; rm -rf "$T"; }; trap cleanup EXIT
export STUDENT_ID=$ID QUEUE_NAME=orch-$ID REDIS_HOST=127.0.0.1 REDIS_PORT=16379 REDIS_PASSWORD=$PW
redis-server --port 16379 --requirepass $PW --save "" --appendonly no >/dev/null & pids+=($!)
sleep 1
POD_NAME=victim node app/worker/worker.js >$T/victim.log & victim=$!; pids+=($victim)
sleep 2
PORT=18081 node app/orchestrator/server.js >$T/orch.log & pids+=($!)
sleep 1
curl -s -X POST http://127.0.0.1:18081/queueJob -H 'content-type: application/json' -d '{"durationSec":8,"count":1}'; echo
sleep 3
echo "--- active list before the crash:"; redis-cli -p 16379 -a $PW --no-auth-warning lrange bull:orch-$ID:active 0 -1
kill -9 $victim; echo "--- SIGKILLed worker 'victim' at $(date +%T); starting worker 'survivor'"
POD_NAME=survivor node app/worker/worker.js >$T/survivor.log & pids+=($!)
for i in $(seq 1 40); do
  s=$(curl -s http://127.0.0.1:18081/jobs/1 | node -pe 'JSON.parse(require("fs").readFileSync(0)).state'); echo "t+${i}s state=$s"
  [ "$s" = completed ] && break; sleep 1
done
curl -s http://127.0.0.1:18081/jobs/1; echo
echo "--- survivor log:"; cut -c1-220 $T/survivor.log
