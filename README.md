# Kubernetes Canary Deploy with Automatic Rollback

A canary rollout for a real Kubernetes Deployment: a candidate version is deployed behind its
own isolated Service, smoke-tested through that service exactly the way a real client would hit
it, and only promoted into the stable Deployment if every single request confirms it's actually
the candidate answering — not just that *a* pod answered. If the smoke test fails for any reason,
the candidate is torn down and the stable Deployment is never touched.

Built as a portfolio demonstration (no proprietary code or employer data involved).

## Why "the pod is Ready" isn't the same as "safe to promote"

The demo app's `/healthz` is deliberately shallow — it reports the process is up and says
nothing about whether the real endpoint (`/`) is doing the right thing. That's realistic: most
readiness probes just ping a liveness-style endpoint, not the business logic. A canary candidate
can be fully Ready and still be completely broken.

A naive canary gate trusts Kubernetes' own readiness probe: pod Ready → traffic is fine. This
project deliberately doesn't. `scripts/promote_canary.sh` treats the isolated smoke test as the
single source of truth and checks three things on every one of the 20 sampled requests:

1. HTTP 200.
2. The response body's `track` field is `"canary"` — proving the request actually reached the
   candidate.
3. The response body's `version` field matches the version being promoted.

Check 2 exists because of a real bug this project's own test suite caught during development.

## A real bug the test suite caught

The first version of `k8s/canary-service.yaml` selected only on `app: demo`:

```yaml
selector:
  app: demo
```

That label is shared by *both* the stable Deployment and the canary Deployment — the intent was
"route to the canary," but the selector didn't say which track. With 2 stable replicas and 1
canary replica all matching, `demo-canary-svc` load-balanced across all three. A smoke test that
only checked `HTTP 200` would see mostly-successful responses even when the canary itself was
completely broken, because two-thirds of its requests were silently being answered by production
pods instead.

The fix was one line — add `track: canary` to the selector so the "isolated" service is actually
isolated:

```yaml
selector:
  app: demo
  track: canary
```

A status-code-only smoke test would never have caught this. Asserting the `track` field in every
response is what makes the isolation real instead of assumed.

## Architecture

```mermaid
flowchart TD
    Client[Real traffic] --> SVC[demo-svc<br/>selector: app=demo, track=stable]
    SVC --> S1[demo-stable pod 1]
    SVC --> S2[demo-stable pod 2]

    Script[promote_canary.sh] -->|deploy candidate| Canary[demo-canary pod<br/>track=canary]
    Script -->|smoke test, 20 requests| CSVC[demo-canary-svc<br/>selector: app=demo, track=canary]
    CSVC --> Canary

    Script -->|all 20 confirm track=canary + version matches| Promote[kubectl set env demo-stable VERSION=target]
    Script -->|any request fails, wrong track, or wrong version| Rollback[delete demo-canary + demo-canary-svc]
    Promote --> SVC
    Rollback -.->|stable untouched| SVC
```

## Sequence: broken candidate, then a healthy one

```mermaid
sequenceDiagram
    participant S as promote_canary.sh
    participant CSvc as demo-canary-svc (isolated)
    participant Canary as canary pod
    participant Stable as demo-stable

    S->>Canary: deploy candidate (broken=true)
    S->>CSvc: 20x GET /
    CSvc->>Canary: routed correctly (selector fixed)
    Canary-->>CSvc: HTTP 500
    CSvc-->>S: smoke test fails on request 1
    S->>Canary: delete (rollback)
    Note over Stable: never touched, still serving the previous version

    S->>Canary: deploy candidate (broken=false, version=v2)
    S->>CSvc: 20x GET /
    CSvc->>Canary: routed correctly
    Canary-->>CSvc: HTTP 200, track=canary, version=v2
    CSvc-->>S: 20/20 confirmed
    S->>Stable: kubectl set env VERSION=v2 (rolling update)
    S->>Canary: delete (promotion complete, candidate now redundant)
```

## What's actually proven, not just claimed

`tests/integration-test.sh` runs against a real `kind` cluster — not a mock, not a dry-run:

1. **Broken canary → autorollback**: deploys a candidate whose `/` handler always returns 500,
   runs the promote script, and asserts it exits non-zero, `demo-stable`'s version is unchanged,
   and the canary Deployment/Service are gone.
2. **Healthy canary → promotion**: deploys a working v2 candidate and asserts the script exits 0,
   `demo-stable` is now running v2, and the candidate is cleaned up.
3. **Zero blast radius, proven by continuous traffic**: for the entire duration of both scenarios,
   a pod running inside the cluster hits `demo-svc` (the real production Service) every 200ms
   through Kubernetes' own `kube-proxy` load balancing. Every single response is asserted to be
   `200 stable` — proving the broken candidate never reached a real user, not just that the script
   said so.

All three run as a real step in CI (`.github/workflows/ci.yml`), which spins up an actual `kind`
cluster on every push.

## Stack

Kubernetes (Deployments, Services, label selectors), Python/FastAPI (demo app), Bash, `kind`,
GitHub Actions.

## Running it locally

Requires `kind`, `kubectl`, and Docker.

```bash
docker build -t demo-app:test ./app
kind create cluster
kind load docker-image demo-app:test
chmod +x scripts/promote_canary.sh tests/integration-test.sh
./tests/integration-test.sh
```

## Project layout

- `app/` — minimal FastAPI demo app; `/` reports its own `track` and `version`, `/healthz` is the
  readiness probe.
- `k8s/` — stable Deployment/Service and the canary Deployment/Service template.
- `scripts/promote_canary.sh` — the gate: deploy candidate, isolated smoke test, promote or roll
  back.
- `tests/integration-test.sh` — the 3 checks above, against a real `kind` cluster.
