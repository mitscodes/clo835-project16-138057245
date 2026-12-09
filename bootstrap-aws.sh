
#!/usr/bin/env bash

# bootstrap-aws.sh - CLO835 Project 16 (student 138057245)

# Runs ON THE KUBEADM MASTER (kubectl already configured). Same steps as bootstrap.sh, no kind.

set -euo pipefail

cd "$(dirname "$0")"

ID=138057245

NS=orch-$ID

KEDA_VERSION=2.21.1

START=$(date +%s)

step() { printf '\n[%s  +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - START ))" "$*"; }

K() { kubectl "$@"; }



step "0/7 preflight: all nodes Ready"

K wait --for=condition=Ready nodes --all --timeout=300s

K get nodes -o wide



step "1/7 KEDA $KEDA_VERSION (server-side apply)"

K apply --server-side --force-conflicts -f "manifests/keda-$KEDA_VERSION.yaml" >/dev/null

for d in keda-operator keda-metrics-apiserver keda-admission; do

  K -n keda rollout status "deploy/$d" --timeout=300s

done



step "2/7 namespace, ResourceQuota, ConfigMap"

K apply -f manifests/00-namespace.yaml -f manifests/01-resourcequota.yaml -f manifests/02-configmap.yaml



step "3/7 Redis password Secret"

if K -n "$NS" get secret "redis-auth-$ID" >/dev/null 2>&1; then

  echo "secret already exists, keeping it"

else

  PW=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')

  K -n "$NS" create secret generic "redis-auth-$ID" --from-literal=password="$PW"

  K -n "$NS" label secret "redis-auth-$ID" student-id="$ID"

fi



step "4/7 Redis, RBAC, Orchestrator, Main Server, worker Deployment"

K apply -f manifests/10-redis.yaml -f manifests/20-rbac.yaml

K apply -f manifests/30-orchestrator.yaml -f manifests/31-main.yaml -f manifests/32-worker.yaml

for d in redis orchestrator main; do

  K -n "$NS" rollout status "deploy/$d-$ID" --timeout=300s

done



step "5/7 KEDA ScaledObject (retry while the webhook warms up)"

for i in $(seq 1 20); do

  if K apply -f manifests/40-scaledobject.yaml; then break; fi

  [ "$i" = 20 ] && { echo "ERROR: could not create the ScaledObject"; exit 1; }

  echo "webhook not ready yet, retry $i/20"; sleep 5

done

K -n "$NS" wait --for=condition=Ready "scaledobject/worker-$ID" --timeout=120s



step "6/7 smoke test through the Main Server"

K -n "$NS" exec "deploy/main-$ID" -- wget -qO- http://localhost:8080/ping; echo

K -n "$NS" exec "deploy/main-$ID" -- wget -qO- http://localhost:8080/queueStats; echo



step "7/7 which pod runs on which node"

K -n "$NS" get pods -o wide

K -n keda get pods -o wide

K -n "$NS" get all,scaledobject,sa,role,rolebinding,resourcequota

step "DONE in $(( $(date +%s) - START ))s. Client endpoint: http://<any node public IP>:30080"

