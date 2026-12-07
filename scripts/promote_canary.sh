#!/usr/bin/env bash
set -euo pipefail

# Deploys a canary candidate behind its OWN service (demo-canary-svc), smoke-tests it in
# isolation -- never through the shared production service (demo-svc) -- and only then either
# promotes the target version into the stable Deployment or tears the candidate down, leaving
# stable completely untouched. The smoke test is the single source of truth: it does not trust
# Kubernetes readiness state, it proves the behaviour by calling the real endpoint through the
# service a real client would use.
#
# Usage: promote_canary.sh VERSION BROKEN(true|false) [REQUESTS]

VERSION="$1"
BROKEN="$2"
REQUESTS="${3:-20}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RENDERED="$(mktemp)"
PF_PORT=18080

cleanup_port_forward() {
  [ -n "${PF_PID:-}" ] && kill "$PF_PID" 2>/dev/null || true
  wait "${PF_PID:-}" 2>/dev/null || true
}
trap cleanup_port_forward EXIT

echo "== Deploying canary candidate: version=${VERSION} broken=${BROKEN} =="
sed -e "s/__VERSION__/${VERSION}/" -e "s/__BROKEN__/${BROKEN}/" \
  "${ROOT_DIR}/k8s/canary-deployment.yaml" > "$RENDERED"
kubectl apply -f "$RENDERED" >/dev/null
kubectl apply -f "${ROOT_DIR}/k8s/canary-service.yaml" >/dev/null

echo "== Waiting for the candidate to start (not trusting readiness alone) =="
sleep 6

echo "== Smoke-testing through demo-canary-svc, isolated from production traffic =="
kubectl port-forward svc/demo-canary-svc "${PF_PORT}:80" >/dev/null 2>&1 &
PF_PID=$!
sleep 2

fail_reason=""
for i in $(seq 1 "$REQUESTS"); do
  body="$(curl -s -w '\n%{http_code}' "http://localhost:${PF_PORT}/" || echo $'\n000')"
  code="$(echo "$body" | tail -n1)"
  payload="$(echo "$body" | sed '$d')"

  if [ "$code" != "200" ]; then
    fail_reason="request $i got HTTP ${code} from the canary smoke test (expected 200)"
    break
  fi

  track="$(echo "$payload" | grep -o '"track":"[^"]*"' | cut -d'"' -f4)"
  version="$(echo "$payload" | grep -o '"version":"[^"]*"' | cut -d'"' -f4)"

  if [ "$track" != "canary" ]; then
    fail_reason="request $i got track=\"${track}\" from demo-canary-svc -- isolation breach, the canary service selector is routing to non-canary pods"
    break
  fi
  if [ "$version" != "$VERSION" ]; then
    fail_reason="request $i got version=\"${version}\", expected \"${VERSION}\""
    break
  fi
done

cleanup_port_forward
trap - EXIT

if [ -n "$fail_reason" ]; then
  echo "SMOKE TEST FAILED: ${fail_reason}"
  echo "== Rolling back: deleting the canary candidate, stable is untouched =="
  kubectl delete deployment demo-canary --ignore-not-found >/dev/null
  kubectl delete service demo-canary-svc --ignore-not-found >/dev/null
  exit 1
fi

echo "SMOKE TEST PASSED: ${REQUESTS}/${REQUESTS} requests isolated to the canary, version ${VERSION} confirmed"
echo "== Promoting: rolling ${VERSION} into demo-stable =="
kubectl set env deployment/demo-stable VERSION="$VERSION" >/dev/null
kubectl rollout status deployment/demo-stable --timeout=60s

echo "== Cleaning up the candidate, now redundant =="
kubectl delete deployment demo-canary --ignore-not-found >/dev/null
kubectl delete service demo-canary-svc --ignore-not-found >/dev/null

echo "PROMOTED: demo-stable is now serving version ${VERSION}"
