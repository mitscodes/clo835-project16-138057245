#!/usr/bin/env bash
# bootstrap.sh - CLO835 Project 16 (student 138057245)
# A clean host with ONLY Docker, kind and kubectl -> the complete, working system.
# Idempotent: safe to run again. No manual steps. Target: under 15 minutes.
#
#   ./bootstrap.sh                 pull the images from GHCR (default)
#   BUILD_LOCAL=1 ./bootstrap.sh   build the 3 images with docker and load them into kind instead
set -euo pipefail
cd "$(dirname "$0")"

ID=138057245
NS=orch-$ID
CLUSTER=orch-$ID
CTX=kind-$CLUSTER
KEDA_VERSION=2.21.1
IMAGE_PREFIX=ghcr.io/mitscodes/orch$ID
IMAGE_TAG=1.0.0
START=$(date +%s)

step() { printf '\n[%s  +%ss] %s\n' "$(date +%T)" "$(( $(date +%s) - START ))" "$*"; }
K() { kubectl --context "$CTX" "$@"; }

step "0/9 preflight"
for c in docker kind kubectl; do
  command -v "$c" >/dev/null 2>&1 || { echo "ERROR: '$c' is not installed"; exit 1; }
done
docker info >/dev/null 2>&1 || { echo "ERROR: the Docker daemon is not reachable (is it running, are you in the docker group?)"; exit 1; }

step "1/9 kind cluster $CLUSTER (node image pinned in kind-config.yaml)"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  echo "cluster already exists, reusing it"
else
  kind create cluster --config kind-config.yaml --wait 180s
fi
K get nodes

if [ "${BUILD_LOCAL:-0}" = "1" ]; then
  step "2/9 BUILD_LOCAL=1: building images and loading them into kind"
  for a in main orchestrator worker; do
    docker build -q -t "$IMAGE_PREFIX-$a:$IMAGE_TAG" "app/$a"
    kind load docker-image "$IMAGE_PREFIX-$a:$IMAGE_TAG" --name "$CLUSTER"
  done
else
  step "2/9 images are pulled from GHCR by the cluster ($IMAGE_PREFIX-*:$IMAGE_TAG)"
fi

step "3/9 KEDA $KEDA_VERSION from the vendored manifest (server-side apply: the CRDs are too big for client-side)"
K apply --server-side --force-conflicts -f "manifests/keda-$KEDA_VERSION.yaml" >/dev/null
for d in keda-operator keda-metrics-apiserver keda-admission; do
  K -n keda rollout status "deploy/$d" --timeout=300s
done

step "4/9 namespace, ResourceQuota, ConfigMap"
K apply -f manifests/00-namespace.yaml -f manifests/01-resourcequota.yaml -f manifests/02-configmap.yaml

step "5/9 Redis password Secret (generated here, never stored in git)"
if K -n "$NS" get secret "redis-auth-$ID" >/dev/null 2>&1; then
  echo "secret already exists, keeping it"
else
  PW=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
  K -n "$NS" create secret generic "redis-auth-$ID" --from-literal=password="$PW"
  K -n "$NS" label secret "redis-auth-$ID" student-id="$ID"
fi

step "6/9 Redis, RBAC, Orchestrator, Main Server, worker Deployment"
K apply -f manifests/10-redis.yaml -f manifests/20-rbac.yaml
K apply -f manifests/30-orchestrator.yaml -f manifests/31-main.yaml -f manifests/32-worker.yaml
for d in redis orchestrator main; do
  K -n "$NS" rollout status "deploy/$d-$ID" --timeout=300s
done

step "7/9 KEDA ScaledObject (retry while the admission webhook warms up)"
for i in $(seq 1 20); do
  if K apply -f manifests/40-scaledobject.yaml; then break; fi
  [ "$i" = 20 ] && { echo "ERROR: could not create the ScaledObject"; exit 1; }
  echo "webhook not ready yet, retry $i/20"; sleep 5
done
K -n "$NS" wait --for=condition=Ready "scaledobject/worker-$ID" --timeout=120s

step "8/9 waiting for the worker Deployment to settle at 0 replicas"
for i in $(seq 1 40); do
  r=$(K -n "$NS" get deploy "worker-$ID" -o jsonpath='{.status.replicas}' 2>/dev/null || true)
  [ -z "$r" ] || [ "$r" = 0 ] && break
  sleep 5
done
echo "worker replicas: ${r:-0}"

step "9/9 smoke test through the Main Server (inside the cluster, no curl needed on the host)"
K -n "$NS" exec "deploy/main-$ID" -- wget -qO- http://localhost:8080/ping; echo
K -n "$NS" exec "deploy/main-$ID" -- wget -qO- http://localhost:8080/queueStats; echo

echo
K -n "$NS" get all,scaledobject,sa,role,rolebinding,resourcequota
step "DONE in $(( $(date +%s) - START ))s. Client endpoint: http://localhost:8080   (try: curl localhost:8080/ping)"
