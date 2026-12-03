#!/usr/bin/env bash
# Produces the files in evidence/ from ONE full automatic run on the live cluster:
#   probe-<ts>.log            per-second latency of the Main Server for the whole run
#   scale-transcript-<ts>.txt kubectl get scaledobject/hpa/pods every few seconds: 0 -> cap -> 0
#   events-<ts>.txt           kubectl get events --sort-by=.lastTimestamp
#   rbac-<ts>.txt             what the orchestrator may and may not do
#   summary-<ts>.txt          latency statistics, job counts, replica peak
# Needs: cluster up (bootstrap.sh), curl, awk. Takes about 4-6 minutes.
#   ./scripts/run-evidence.sh [burst_jobs=24] [job_seconds=30] [ephemeral_seconds=60]
set -uo pipefail
cd "$(dirname "$0")/.."
ID=138057245; NS=orch-$ID; CTX=kind-orch-$ID; MAIN=${MAIN:-http://localhost:8080}
N=${1:-24}; D=${2:-30}; E=${3:-60}
TS=$(date +%Y%m%d-%H%M%S); mkdir -p evidence
PROBE=evidence/probe-$TS.log; TRANS=evidence/scale-transcript-$TS.txt
EVENTS=evidence/events-$TS.txt; RBAC=evidence/rbac-$TS.txt; SUM=evidence/summary-$TS.txt
K() { kubectl --context "$CTX" "$@"; }
stat() { curl -s "$MAIN/queueStats"; }
num()  { sed -n "s/.*\"$1\":\([0-9]*\).*/\1/p"; }

echo "== preconditions" | tee "$SUM"
r=$(K -n $NS get deploy worker-$ID -o jsonpath='{.status.replicas}'); echo "worker replicas at start: ${r:-0}" | tee -a "$SUM"
before=$(stat | num completed); before=${before:-0}

echo "== starting the latency probe -> $PROBE"
./scripts/probe.sh "$PROBE" >/dev/null & PROBE_PID=$!
trap 'kill $PROBE_PID 2>/dev/null' EXIT
sleep 5

echo "== ephemeral job ($E s) and queue burst ($N jobs x $D s)" | tee -a "$SUM"
{ echo "# $(date +%T) POST ephemeral"; ./scripts/ephemeral.sh "$E"; echo "# $(date +%T) POST burst"; ./scripts/burst.sh "$N" "$D"; } | tee -a "$SUM"

echo "== watching KEDA (every 3 s, up to 10 min); a worker Pod is force-killed once 3+ replicas run" | tee -a "$SUM"
peak=0; killed=""; seen=0
: > "$TRANS"
for i in $(seq 1 200); do
  {
    echo "----- $(date +%T)  queue: $(stat)"
    K -n $NS get scaledobject,hpa 2>&1
    K -n $NS get pods -l student-id=$ID -o wide 2>&1
  } >> "$TRANS"
  rep=$(K -n $NS get deploy worker-$ID -o jsonpath='{.status.replicas}' 2>/dev/null); rep=${rep:-0}
  [ "$rep" -gt "$peak" ] && peak=$rep
  [ "$rep" -gt 0 ] && seen=1
  if [ -z "$killed" ] && [ "$rep" -ge 3 ]; then
    victim=$(K -n $NS get pods -l app=worker -o jsonpath='{.items[0].metadata.name}')
    echo "----- $(date +%T)  KILLING $victim (force, simulates a crash)" | tee -a "$TRANS" "$SUM"
    K -n $NS delete pod "$victim" --grace-period=0 --force 2>&1 | tee -a "$TRANS"
    killed=$victim
  fi
  if [ "$seen" = 1 ] && [ "$rep" = 0 ]; then
    q=$(stat); w=$(echo "$q" | num wait); a=$(echo "$q" | num active)
    [ "${w:-1}" = 0 ] && [ "${a:-1}" = 0 ] && break
  fi
  sleep 3
done
echo "== finished watching at $(date +%T)" | tee -a "$SUM"
sleep 5
kill $PROBE_PID 2>/dev/null

K -n $NS get events --sort-by=.lastTimestamp > "$EVENTS" 2>&1

{
  echo "# orchestrator ServiceAccount, run at $(date +%T)"
  SA=system:serviceaccount:$NS:orchestrator-$ID
  for v in "create jobs" "get jobs" "list pods" "delete jobs" "create deployments" "get secrets" "create pods"; do
    printf 'in %-16s can-i %-20s -> ' "$NS" "$v"; K auth can-i $v -n $NS --as=$SA
  done
  for ns in default kube-system keda; do
    printf 'in %-16s can-i %-20s -> ' "$ns" "create jobs"; K auth can-i create jobs -n $ns --as=$SA
  done
  printf 'cluster-wide     can-i %-20s -> ' "list nodes"; K auth can-i list nodes --as=$SA
  echo "# the same questions asked by the orchestrator process itself, with its own token"
  for ns in $NS default kube-system; do
    K -n $NS exec deploy/orchestrator-$ID -- wget -qO- http://localhost:8080/selfTest/$ns; echo
  done
  echo "# role"; K -n $NS get role orchestrator-$ID -o yaml | sed -n '/^rules:/,$p'
} > "$RBAC" 2>&1

{
  echo
  echo "== RESULT"
  echo "peak worker replicas : $peak (ScaledObject max 10; ResourceQuota ceiling see README)"
  echo "killed worker        : ${killed:-none}"
  after=$(stat | num completed); failed=$(stat | num failed)
  echo "jobs completed       : $(( ${after:-0} - before )) of $N  (failed in queue: ${failed:-?})"
  echo "probe lines          : $(wc -l < "$PROBE")"
  sed -n 's/.*latency_ms=\([0-9.]*\).*/\1/p' "$PROBE" | sort -n | awk '{v[NR]=$1} END{
      if(NR==0){print "no probe data"; exit}
      printf "latency ms           : min %.1f  p50 %.1f  p95 %.1f  max %.1f  (n=%d)\n", v[1], v[int(NR*0.5)+1], v[int((NR-1)*0.95)+1], v[NR], NR}'
  echo "probe spikes (>500ms): $(grep -c SPIKE "$PROBE")"
} | tee -a "$SUM"

echo "== watching KEDA (every 3 s, up to 10 min); a worker Pod is force-killed once 3+ replicas run" | tee -a "$SUM"
peak=0; killed=""; seen=0
: > "$TRANS"
for i in $(seq 1 200); do
  {
    echo "----- $(date +%T)  queue: $(stat)"
    K -n $NS get scaledobject,hpa 2>&1
    K -n $NS get pods -l student-id=$ID -o wide 2>&1
  } >> "$TRANS"
  rep=$(K -n $NS get deploy worker-$ID -o jsonpath='{.status.replicas}' 2>/dev/null); rep=${rep:-0}
  [ "$rep" -gt "$peak" ] && peak=$rep
  [ "$rep" -gt 0 ] && seen=1
  if [ -z "$killed" ] && [ "$rep" -ge 3 ]; then
    victim=$(K -n $NS get pods -l app=worker -o jsonpath='{.items[0].metadata.name}')
    echo "----- $(date +%T)  KILLING $victim (force, simulates a crash)" | tee -a "$TRANS" "$SUM"
    K -n $NS delete pod "$victim" --grace-period=0 --force 2>&1 | tee -a "$TRANS"
    killed=$victim
  fi
  if [ "$seen" = 1 ] && [ "$rep" = 0 ]; then
    q=$(stat); w=$(echo "$q" | num wait); a=$(echo "$q" | num active)
    [ "${w:-1}" = 0 ] && [ "${a:-1}" = 0 ] && break
  fi
  sleep 3
done
echo "== finished watching at $(date +%T)" | tee -a "$SUM"
sleep 5
kill $PROBE_PID 2>/dev/null

K -n $NS get events --sort-by=.lastTimestamp > "$EVENTS" 2>&1

{
  echo "# orchestrator ServiceAccount, run at $(date +%T)"
  SA=system:serviceaccount:$NS:orchestrator-$ID
  for v in "create jobs" "get jobs" "list pods" "delete jobs" "create deployments" "get secrets" "create pods"; do
    printf 'in %-16s can-i %-20s -> ' "$NS" "$v"; K auth can-i $v -n $NS --as=$SA
  done
  for ns in default kube-system keda; do
    printf 'in %-16s can-i %-20s -> ' "$ns" "create jobs"; K auth can-i create jobs -n $ns --as=$SA
  done
  printf 'cluster-wide     can-i %-20s -> ' "list nodes"; K auth can-i list nodes --as=$SA
  echo "# the same questions asked by the orchestrator process itself, with its own token"
  for ns in $NS default kube-system; do
    K -n $NS exec deploy/orchestrator-$ID -- wget -qO- http://localhost:8080/selfTest/$ns; echo
  done
  echo "# role"; K -n $NS get role orchestrator-$ID -o yaml | sed -n '/^rules:/,$p'
} > "$RBAC" 2>&1

{
  echo
  echo "== RESULT"
  echo "peak worker replicas : $peak (ScaledObject max 10; ResourceQuota ceiling see README)"
  echo "killed worker        : ${killed:-none}"
  after=$(stat | num completed); failed=$(stat | num failed)
  echo "jobs completed       : $(( ${after:-0} - before )) of $N  (failed in queue: ${failed:-?})"
  echo "probe lines          : $(wc -l < "$PROBE")"
  awk '{for(i=1;i<=NF;i++) if($i ~ /^latency_ms=/){split($i,a,"="); v[++n]=a[2]+0; if($0 ~ /SPIKE/) s++}}
       END{ if(n==0){print "no probe data"; exit}
            asort(v); printf "latency ms           : min %.1f  p50 %.1f  p95 %.1f  max %.1f\n", v[1], v[int(n*0.5)+1], v[int(n*0.95)+1], v[n]
            printf "probe spikes (>500ms): %d of %d\n", s+0, n }' "$PROBE"
} | tee -a "$SUM"
echo; echo "files:"; ls -1 evidence/*-$TS.*
