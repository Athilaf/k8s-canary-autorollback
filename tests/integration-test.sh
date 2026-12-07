#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

cleanup() {
  kubectl delete pod loadgen --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete deployment demo-canary --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete service demo-canary-svc --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete deployment demo-stable --ignore-not-found >/dev/null 2>&1 || true
  kubectl delete service demo-svc --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

stable_version() {
  kubectl get deployment demo-stable \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="VERSION")].value}'
}

echo "== Deploying demo-stable (version v1) and demo-svc =="
kubectl apply -f k8s/stable-deployment.yaml >/dev/null
kubectl apply -f k8s/stable-service.yaml >/dev/null
kubectl rollout status deployment/demo-stable --timeout=60s >/dev/null

echo "== Starting continuous load against demo-svc from inside the cluster (real production traffic, real kube-proxy load balancing) =="
kubectl run loadgen --image=curlimages/curl:8.10.1 --restart=Never --command -- \
  timeout 120 sh -c '
    while true; do
      out="$(curl -s -w "\n%{http_code}" http://demo-svc/ || printf "\n000")"
      code="$(echo "$out" | tail -n1)"
      track="$(echo "$out" | sed "\$d" | sed -n "s/.*\"track\":\"\([^\"]*\)\".*/\1/p")"
      echo "${code} ${track}"
      sleep 0.2
    done
  ' >/dev/null
kubectl wait --for=condition=Ready pod/loadgen --timeout=30s >/dev/null

echo ""
echo "== Scenario 1: broken canary candidate -- expect smoke test failure and autorollback =="
set +e
./scripts/promote_canary.sh v2-broken true 20
PROMOTE_EXIT=$?
set -e

if [ "$PROMOTE_EXIT" -eq 0 ]; then
  echo "FAIL: promote_canary.sh should have failed for a broken candidate" >&2
  exit 1
fi
echo "PASS: promote_canary.sh correctly refused the broken candidate (exit ${PROMOTE_EXIT})"

[ "$(stable_version)" = "v1" ] || { echo "FAIL: demo-stable version changed despite a failed canary (got: $(stable_version))" >&2; exit 1; }
echo "PASS: demo-stable still on v1 -- the rejected canary never touched production"

kubectl get deployment demo-canary >/dev/null 2>&1 && { echo "FAIL: demo-canary should have been deleted after rollback" >&2; exit 1; }
echo "PASS: canary candidate cleaned up after rollback"

echo ""
echo "== Scenario 2: healthy canary candidate -- expect isolated smoke test pass and promotion =="
./scripts/promote_canary.sh v2 false 20
echo "PASS: promote_canary.sh promoted the healthy candidate"

[ "$(stable_version)" = "v2" ] || { echo "FAIL: demo-stable did not pick up v2 (got: $(stable_version))" >&2; exit 1; }
echo "PASS: demo-stable is now serving v2"

kubectl get deployment demo-canary >/dev/null 2>&1 && { echo "FAIL: demo-canary should have been cleaned up after promotion" >&2; exit 1; }
echo "PASS: canary candidate cleaned up after promotion"

echo ""
echo "== Checking production traffic throughout both scenarios =="
LOG_FILE="$(mktemp)"
kubectl logs loadgen > "$LOG_FILE" 2>/dev/null || true
kubectl delete pod loadgen --ignore-not-found --wait=false >/dev/null 2>&1 || true

TOTAL=$(wc -l < "$LOG_FILE")
if [ "$TOTAL" -lt 10 ]; then
  echo "FAIL: suspiciously little production traffic logged (${TOTAL} lines) -- load generator may not have run" >&2
  exit 1
fi
if grep -qv '^200 stable$' "$LOG_FILE"; then
  echo "FAIL: production traffic saw a non-200 response or a non-stable track during canary evaluation" >&2
  grep -v '^200 stable$' "$LOG_FILE" >&2
  exit 1
fi
echo "PASS: all ${TOTAL} production requests stayed 200/stable -- the canary evaluation never reached real users, broken or not"

echo ""
echo "ALL INTEGRATION CHECKS PASSED"
