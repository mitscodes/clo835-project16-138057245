#!/usr/bin/env bash
# teardown.sh - remove the project and prove nothing is left.
#   ./teardown.sh            delete the project namespace (Jobs, Pods, ScaledObject, Redis, ...); keeps kind + KEDA
#   ./teardown.sh --cluster  also delete the kind cluster
set -uo pipefail
ID=138057245; NS=orch-$ID; CTX=kind-orch-$ID
K() { kubectl --context "$CTX" "$@"; }

K -n "$NS" delete scaledobject --all --ignore-not-found      # first, so KEDA stops managing the workers
K delete namespace "$NS" --ignore-not-found --wait=true      # deletes every namespaced object in it
echo "--- leftovers mentioning $ID in any namespace (expect none):"
K get jobs,pods,scaledobjects,triggerauthentications -A 2>/dev/null | grep "$ID" || echo "none"
echo "--- namespace:"; K get namespace "$NS" 2>&1 | tail -1
if [ "${1:-}" = "--cluster" ]; then kind delete cluster --name "orch-$ID"; fi
