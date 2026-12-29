# BuildBuddy Executor Setup

This directory contains the Helm configuration for the BuildBuddy executor deployment.

## Longshore runtime qualification

`values-longshore-qualification.yaml` overlays `values.yaml` for a separate,
operator-approved executor release and pool. It pins an executor version with
the configurable OCI syscall allowlist, adding only the three io_uring calls.
It does not upgrade the default or workflow releases. Do not apply this overlay
to an existing general-purpose release.

Render with chart version `0.0.461` and both values files. Supply internal
executor authentication separately; never commit it. Select a prepared node,
then verify the new executor's inherited memlock limit and actual action runtime.
The executor retains the chart's privileged OCI-host configuration; this is not
permission to disable seccomp or add capabilities to the test action.

Run the existing NIF tests with `--config=remote`. These tests select
`test.Pool=longshore-qualification`; other targets keep their normal routing.
A remote default execution-property flag is insufficient because the existing
execution platform already supplies properties. There is no unsupported-runtime
skip or alternate transport. Install the pool before enabling this test target
in CI; an unavailable pool cannot supply a passing result.

Rendering and analysis are preparation, not runtime qualification. The pool must
pass the native tests and receive operator acceptance before being retained for
normal CI. Full CI remains a separate gate.

## Overview

The BuildBuddy executors connect to the org's own BuildBuddy instance at
`grpcs://carverauto.buildbuddy.io:443` (`config.executor.app_target` in `values.yaml`) to
provide Remote Build Execution (RBE) for the Bazel builds.

**Not** `remote.buildbuddy.io` — that is BuildBuddy's shared cloud, a different frontend
(34.98.106.0 vs 34.98.126.170). The executor's `app_target` and the Bazel client's
`--remote_executor` must name the *same* instance: the fleet registers with that instance's
scheduler, so if they diverge the executors sit idle and the build silently runs somewhere
else. The client side lives in `//.bazelrc`: `build:cache_only` owns cache/BES transport and
`build:remote_base` (therefore `ci`) inherits it.

## Configuration

- **Location**: `k8s/buildbuddy/values.yaml`
- **Namespace**: `buildbuddy`
- **Release Name**: `buildbuddy`

Key fields you should see in `values.yaml`:

```yaml
resources:
  requests:
    cpu: "16"
    memory: "16Gi"
    ephemeral-storage: "130Gi"
  limits:
    cpu: "32"
    memory: "32Gi"
    ephemeral-storage: "140Gi"

extraVolumes:
  - name: cache-volume
    emptyDir:
      sizeLimit: 120Gi

extraVolumeMounts:
  - name: cache-volume
    mountPath: /cache

config:
  executor:
    local_cache_directory: /cache
    local_cache_size_bytes: 80000000000
    root_directory: /cache/remotebuilds/
```

### Current Setup

- **Replicas**: 3 (autoscaler target queue length = 5, min=3, max=10)
- **Resources per executor**:
  - CPU: 16-32 cores (request-limit)
  - Memory: 16-32Gi (request-limit)
  - Ephemeral Storage: 130-140Gi (request-limit, covering the 120Gi `/cache` `emptyDir`)
- **Cache path**: `/cache` (per-pod `emptyDir` with `sizeLimit: 120Gi`; `local_cache_size_bytes: 80GB` on `buildbuddy`, `40GB` + `60GB` `max_runner_disk_size_bytes` on `buildbuddy-workflows` / `buildbuddy-workflows-lig` / `buildbuddy-workflows-pr`)
- **Bazel repo cache hostPath**: `/mnt/buildbuddy/bazel-caches` (`buildbuddy`), `/mnt/buildbuddy/bazel-caches-workflows` (`buildbuddy-workflows`), `/mnt/buildbuddy/bazel-caches-workflows-lig` (`buildbuddy-workflows-lig`), `/mnt/buildbuddy/bazel-caches-workflows-pr` (`buildbuddy-workflows-pr`)
- **Remote builds dir**: `/cache/remotebuilds/`

### Node Affinity

At most one executor per node (required), preferably away from the three `k8s-cp2` workers, which
share an overloaded Proxmox host (see `values.yaml`). No node is excluded. `k8s-cp3-worker3` was excluded after the 2026-08-09 DiskPressure incident
(BuildBuddy hostPath on `/var/lib/buildbuddy` filling the OS disk). That cache
was purged and moved to `/mnt/buildbuddy`; kubelet DiskPressure on that node is
False. Re-adding a `NotIn` here strands a 1.2T cache disk. Keep caches off root.

## Setup

### Prerequisites

- Kubernetes cluster with `buildbuddy` namespace created
- Helm 3.x installed
- BuildBuddy API key (get from BuildBuddy dashboard)

### Initial Setup

1. **Create the namespace** (if it doesn't exist):
   ```bash
   kubectl create namespace buildbuddy
   ```

2. **Create values.yaml from template**:
   ```bash
   cp k8s/buildbuddy/values.yaml.template k8s/buildbuddy/values.yaml
   ```

3. **Edit values.yaml and add your API key**:
   ```bash
   # Edit the api_key field in values.yaml
   vim k8s/buildbuddy/values.yaml
   ```

   Or use the deployment script:
   ```bash
   ./k8s/buildbuddy/deploy.sh
   ```

> **⚠️ SECURITY**: `values.yaml` is gitignored and should NEVER be committed. Only the template is versioned.

### Deployment

**Prerequisite: add the BuildBuddy chart repo.** Both options below install
`buildbuddy/buildbuddy-executor`, which resolves against a locally configured Helm
repo. Without this you get `Error: repo buildbuddy not found`:

```bash
helm repo add buildbuddy https://helm.buildbuddy.io
helm repo update buildbuddy
```

**Option 1: Using deploy.sh script** (Recommended)
```bash
# First, create a Kubernetes secret with your API key
kubectl create secret generic buildbuddy-api-key \
  -n buildbuddy \
  --from-literal=api-key='YOUR_API_KEY_HERE'

# Then run the deployment script
./k8s/buildbuddy/deploy.sh
```

**Option 2: Manual deployment**
```bash
# Set API key in values.yaml first, then:
helm upgrade --install buildbuddy buildbuddy/buildbuddy-executor \
  -n buildbuddy \
  -f k8s/buildbuddy/values.yaml
```

### Add auto scalar

```bash
kubectl apply -f k8s/buildbuddy/scaledobject.yaml

kubectl get scaledobject,hpa -n buildbuddy
```

### Verify Status

```bash
# Check pods
kubectl get pods -n buildbuddy -l app.kubernetes.io/name=buildbuddy-executor

# Check logs
kubectl logs -n buildbuddy -l app.kubernetes.io/name=buildbuddy-executor --tail=50

# Check HPA
kubectl get hpa -n buildbuddy
```

## Troubleshooting

### Pods Being Evicted

If pods are being evicted due to resource pressure:
1. Check node resources: `kubectl describe node <node-name>`
2. Common causes:
   - **Ephemeral storage exhaustion**: Ensure `resources.requests/limits.ephemeral-storage` reflect `130Gi`/`140Gi` (covering the `120Gi` `/cache` `emptyDir` plus container logs/writable layer)
   - **Memory pressure**: Adjust memory limits
   - **Disk pressure**: Check node disk usage
3. Confirm the cache mount is present: `kubectl exec -n buildbuddy <pod> -- ls -la /cache`
4. Reduce resource requests/limits in `values.yaml` if needed
5. Add node affinity to avoid problematic nodes
6. Reduce cache size (`local_cache_size_bytes`)
7. Clean up evicted pods: `kubectl delete pods --field-selector status.phase=Failed -n buildbuddy`

### Cache Backing Storage

- **Executor `/cache` (`cache-volume`)**: per-pod `emptyDir` with `sizeLimit: 120Gi` (`130Gi` request / `140Gi` limit on `ephemeral-storage`).
  - **Why not `hostPath`**: `/cache` previously mounted `/mnt/buildbuddy/cache` (`values.yaml`) and `/mnt/buildbuddy/cache-workflows` (`values-workflows.yaml`). Every executor pod instance creates its own `<uuid>` directory under `/cache`, capped at `local_cache_size_bytes`, and never reclaims prior pods' UUID directories across rollouts or node reschedules. On 2026-10-07, `k8s-cp4-worker2` accumulated 9 orphaned UUID directories (508 GB), crossing the kubelet's 10% free eviction threshold and evicting CNPG, StarRocks, and the executor pod under `DiskPressure`. Using a size-limited `emptyDir` lets the kubelet enforce the `120Gi` ceiling and delete the directory automatically whenever a pod terminates (`carverauto/gitops` PR #161).
  - **Cache + workspace sizing inside `120Gi` (~128.8 GB)**:

    | Fleet | `/cache` `emptyDir` `sizeLimit` | `ephemeral-storage` (req / lim) | `local_cache_size_bytes` | `max_runner_disk_size_bytes` | Headroom for `/cache/remotebuilds/` |
    |---|---|---|---|---|---|
    | `buildbuddy` (`values.yaml`) | `120Gi` | `130Gi` / `140Gi` | `80 GB` | — | ~45 GiB for active action working dirs |
    | `buildbuddy-workflows` (`values-workflows.yaml`) | `120Gi` | `130Gi` / `140Gi` | `40 GB` | `60 GB` | ~28.8 GB for one in-flight runner disk cache (~22G) |
    | `buildbuddy-workflows-lig` (`values-workflows-lig.yaml`) | `120Gi` | `130Gi` / `140Gi` | `40 GB` | `60 GB` | ~28.8 GB for one in-flight runner disk cache (~22G) |
    | `buildbuddy-workflows-pr` (`values-workflows-pr.yaml`) | `120Gi` | `130Gi` / `140Gi` | `40 GB` | `60 GB` | ~28.8 GB for one in-flight runner disk cache (~22G) |

- **Bazel repo caches and cache proxy remain `hostPath`s**:
  - `/mnt/buildbuddy/bazel-caches`, `/mnt/buildbuddy/bazel-caches-workflows`, `/mnt/buildbuddy/bazel-caches-workflows-lig`, and `/mnt/buildbuddy/bazel-caches-workflows-pr` hold stable per-node Bazel `--repository_cache` and `--repo_contents_cache` trees (16–27 GB, no per-instance UUID directories) that runners reuse across pod restarts.
  - `/mnt/buildbuddy/cache-proxy` backs `bb-cache-proxy` (`values-cache-proxy.yaml`, 100 GB).
- **Orphaned `hostPath` cleanup after migrating from pre-`emptyDir` releases**:
  - Once all executor pods on a cluster run with `emptyDir` for `cache-volume` (verify via `kubectl -n buildbuddy get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.volumes[?(@.name=="cache-volume")]}{"\n"}{end}'`), remove `/mnt/buildbuddy/cache`, `/mnt/buildbuddy/cache-workflows`, `/mnt/buildbuddy/cache-workflows-lig`, and `/mnt/buildbuddy/cache-workflows-pr` on each worker node by exact absolute path (`farm01` cleaned up on 2026-10-08).
  - **Do NOT delete** `/mnt/buildbuddy/bazel-caches*` or `/mnt/buildbuddy/cache-proxy`.

### Connection Issues

If executors can't connect to remote.buildbuddy.io:
1. Verify API key is correct in `values.yaml`
2. Check executor logs: `kubectl logs -n buildbuddy <pod-name>`
3. Verify network connectivity from pods

## Monitoring

Executors expose Prometheus metrics on port 9090:
- Endpoint: `http://<pod-ip>:9090/metrics`
- Annotations are set for automatic Prometheus scraping

## Executor Pods vs. Bazel Action Image

Two different container images are involved in remote execution:

1. **BuildBuddy executor pods (Helm)** – run the BuildBuddy binary and should stay on the upstream image `gcr.io/flame-public/buildbuddy-executor-enterprise:<tag>` unless we intentionally rebuild the executor ourselves.
2. **Bazel action image** – the toolchain container (`registry.carverauto.dev/serviceradar/rbe-executor:<tag>`) that Bazel runs for each action via `exec_properties`. This is where we add compilers, Postgres libraries, etc.

Before either image publish below, initialize the shared publisher with scoped
`HARBOR_BUILD_ROBOT_USERNAME/SECRET` and `HARBOR_PROMOTION_ROBOT_USERNAME/SECRET`
credentials. Keep them out of shell history. `oras` and Python 3 must be installed.

```bash
export RUNNER_TEMP="$(mktemp -d)"
export GITHUB_ENV="$RUNNER_TEMP/publisher.env"
python3 scripts/ci/harbor-publish.py setup
set -a
. "$GITHUB_ENV"
set +a
# After publication: python3 "$HARBOR_PUBLISH_TOOL" cleanup
```

The helper checks fresh physical capacity before build uploads and promotion.
Every command below uses its build-only Docker config. Promotion verifies exact
manifest, platform, blob, and attachment closure; read `receipt.json` in
`HARBOR_LIFECYCLE_DIR` before changing a consumer reference. Retain the receipt,
run cleanup, and remove the temporary directory when finished.

Only the Bazel action image is customized today. After updating `docker/Dockerfile.rbe`:

1. Set `TAG` to a new immutable version, then build and promote:
   ```bash
   python3 "$HARBOR_PUBLISH_TOOL" build docker buildx build \
     --platform linux/amd64 \
     -f docker/Dockerfile.rbe \
     -t "registry.carverauto.dev/serviceradar-builds/rbe-executor:${TAG}" \
     --push .
   python3 "$HARBOR_PUBLISH_TOOL" promote --repositories rbe-executor --tag "$TAG"
   ```
2. Pin the protected receipt digest everywhere it is referenced for Bazel (`MODULE.bazel`, `MODULE.bazel.lock`, `build/rbe/BUILD`, `mobile/platforms/BUILD.bazel`, `buildbuddy.yaml`, and `warmup_additional_images` in `k8s/buildbuddy/values.yaml`). `build/platforms/BUILD.bazel` is no longer on this list: the two RBE platforms that pinned the tag there were dead and have been removed.
3. (Optional) If we ever choose to run a custom executor pod image, update `k8s/buildbuddy/values.yaml` and redeploy via `./k8s/buildbuddy/deploy.sh`.

Remote builds automatically use the refreshed Bazel action image as soon as the new tag is referenced in the Bazel exec platform configs—no Helm redeploy is required for that step.

### Workflow runner image bumps

The workflow runner image (`registry.carverauto.dev/serviceradar/buildbuddy-workflow-runner:<tag>`,
from `docker/images/Dockerfile.workflow-runner`) is versioned on its own `v1.0.24.x` patch line --
it is NOT re-tagged in lockstep with the action image above (see the Dockerfile header for why
the lockstep rule was retired). After changing `docker/images/Dockerfile.workflow-runner`:

1. Merge the Dockerfile change, then publish it under a new immutable tag from CI:
   ```bash
   gh workflow run publish-dockerfile-image.yml --ref staging \
     -f image=buildbuddy-workflow-runner -f tag=v1.0.24.6
   ```
   The workflow (`.github/workflows/publish-dockerfile-image.yml`) refuses a tag that already
   exists, builds on a GitHub-hosted runner with the build robot only, then signs and promotes
   the reported digest on the in-cluster signing runner. Its summary and its retained receipt
   give the protected digest. Do not run the build by hand: promotion requires the image's
   Cosign signature, which only the signing runner can make, and a hand-pushed tag cannot be
   repaired because Harbor holds this repository immutable (v1.0.24.4 was pushed with buildx's
   default attestation index and is deliberately unreferenced).
2. Pin the protected receipt digest in the three places that reference it: every `container_image` in `buildbuddy.yaml`
   (`grep 'buildbuddy-workflow-runner:' buildbuddy.yaml` re-derives the list),
   `warmup_additional_images` in `k8s/buildbuddy/values-workflows.yaml`, and the pinned image
   strings under [`build/contracts/ci_gate/`](../../build/contracts/ci_gate/)
   (`git grep 'buildbuddy-workflow-runner:' -- build/contracts/ci_gate/`). Push the image BEFORE
   moving any reference -- the PR's own BazelCI workflow runs in the new image.
3. The warm-list half takes effect at the next workflow-fleet Helm rollout; nothing else is
   needed for workflow steps, which name the image per run from `buildbuddy.yaml`.

## Two fleets

There are **two helm releases of the same chart** in this namespace, and they must not be
confused:

| release | values | pool | replicas | mem requests | `/cache` volume | Bazel repo `hostPath` | runs |
|---|---|---|---|---|---|---|---|
| `buildbuddy` | `values.yaml` | default (`""`) | 3, KEDA 3-10 | 16Gi | `emptyDir` (`120Gi`, `80GB` cache) | `/mnt/buildbuddy/bazel-caches` | build actions |
| `buildbuddy-workflows` | `values-workflows.yaml` | `workflows` | 1, unscaled | 40Gi | `emptyDir` (`120Gi`, `40GB` cache + `60GB` runner) | `/mnt/buildbuddy/bazel-caches-workflows` | the CI runner |

The fleet places one 40GB workflow run. `limits.memory` is 56Gi, matching farm01, and that
limit is advertised in full (60,129,542,144 bytes), so a second 40GB run does not fit. An
unmeasured benchmark action still requests 50GB and fits alone. Putting this on the build
fleet means either it cannot be placed (22.7 GiB advertised) or, if you size the build fleet up,
one runner reserves 40Gi on all three pods and squeezes out the very fan-out it is driving.

Deploy the workflow fleet with the same API key the build fleet uses:

```bash
API_KEY=$(kubectl get secret buildbuddy-api-key -n buildbuddy -o jsonpath='{.data.api-key}' | base64 -d)

helm upgrade --install buildbuddy-workflows buildbuddy/buildbuddy-executor \
  -n buildbuddy \
  -f k8s/buildbuddy/values-workflows.yaml \
  --set config.executor.api_key="$API_KEY"
```

`deploy.sh` deliberately does not do this — it hardcodes `RELEASE_NAME=buildbuddy` and would
overwrite the build fleet with these values.

Four things to know before deploying:

- **The release name and the `-f` must agree, and nothing checks it.** Because the workflow fleet has no scripted path, its upgrades are typed by hand, and `helm upgrade buildbuddy-workflows ... -f values.yaml` succeeds silently. It strips `poolName` (the pod joins the default pool, `workflows` goes empty), sets `replicas: 3`, and reverts to the build fleet's `bazel-caches` `hostPath` and cache budgets — with no error until the next staging push reports `no registered executors in pool "workflows"`. The mirror-image slip is worse: an edit to `values.yaml` applied to the *workflows* release leaves the build fleet silently un-upgraded, on values weeks old. Both have happened. After either deploy, diff intent against reality: `helm get values <release> -n buildbuddy`.
- **Check a node can hold 40Gi first.** `kubectl get nodes -o custom-columns='NODE:.metadata.name,MEM:.status.allocatable.memory'`. A request nothing can satisfy leaves the pod `Pending` and the workflow fails with the same `no registered executors` message as before, only now after a helm deploy.
- **The Bazel repo-cache `hostPath` differs on purpose, while `/cache` is a per-pod `emptyDir`.** Each executor pod gets its own `120Gi` `emptyDir` at `/cache` (so two pods can never share or leak filecache directories), and `/mnt/buildbuddy/bazel-caches-workflows` stays distinct from `/mnt/buildbuddy/bazel-caches` so the two fleets' init containers and runners cannot contend on a single node.
- **KEDA does not touch this release.** `scaledobject.yaml` targets the Deployment `buildbuddy-buildbuddy-executor` by name, and a second release produces a different name. Rename this release into a collision and KEDA will start driving it to `minReplicaCount: 3`.

Verify after deploying. A `Running` pod proves scheduling, not pool registration — check both:

```bash
kubectl get deploy -n buildbuddy
#   buildbuddy-buildbuddy-executor             3/3   <- untouched
#   buildbuddy-workflows-buildbuddy-executor   1/1

kubectl exec -n buildbuddy <workflow-pod> -- printenv | grep -i pool
#   MY_POOL=workflows

kubectl logs -n buildbuddy -l app.kubernetes.io/instance=buildbuddy-workflows --tail=200 \
  | grep "Initialized task scheduler"
#   CPU: 0 of 16,000 milliCPU allocated, Memory: 0 of 60,129,542,144 bytes allocated
```

`MY_POOL` is the variable the chart renders top-level `poolName` into; that is how you know
the key was not silently ignored. Empty output means it was, in which case this pod joined the
default pool and is now accepting build actions — the workflow would fail with `no registered
executors in pool "workflows"` while a 40Gi executor quietly competed with the build fleet.

The scheduler line is the second half, because the right pool at the wrong size fails the same
way. On the build fleet, memory is `limits.memory` minus a flat 10 GB; the workflows fleet
advertises the full `limits.memory` with no reduction (farm01's 56Gi executors advertise
60,129,542,144, and this fleet uses that same limit — see `values-workflows.yaml`). Read the
number off the log line rather than assuming either rule, and confirm it clears what
`resource_requests` in `buildbuddy.yaml` asks for. One 40GB task fits; two do not.

### Dedicated LargeIngestionGate pool

Pool `workflows` has members on two clusters: `buildbuddy-workflows` here and farm01's
`buildbuddy-workflows` release (3 replicas, 56Gi limits). `buildbuddy-workflows-2` no longer
belongs to this fleet: since 2026-11-30 it serves a separate private pool (two 8 CPU / 32Gi
executors), so never upgrade it with `values-workflows.yaml`. A further release on this cluster serves a pool of its own:

| cluster | release | values | pool | replicas | volumes | runs |
|---|---|---|---|---|---|---|
| carverauto | `buildbuddy-workflows-lig` | `values-workflows-lig.yaml` | `workflows-lig` | 1, unscaled | `/cache`: `emptyDir` (`120Gi`); `/mnt/buildbuddy/bazel-caches-workflows-lig` | LargeIngestionGate only |
| carverauto | `buildbuddy-workflows-pr` | `values-workflows-pr.yaml` | `workflows-pr` | 4 (one per node, not on `k8s-cp2-worker1` or `k8s-cp3-worker3`, preferably away from RBE and StarRocks) | `/cache`: `emptyDir` (`120Gi`); `/mnt/buildbuddy/bazel-caches-workflows-pr` | BazelCI, BazelCI Core Integration, BazelCI Web-NG DB |

Each `buildbuddy-workflows-pr` executor requests 32Gi/8 CPU with limits 40Gi/12 CPU and
`max_runner_count: 1`, and otherwise uses the same oci, DNS, private-IP and Bazel-cache setup
as `workflows`, with its own `hostPath` Bazel repo cache. `values-workflows-pr.yaml` holds its values
without the API key, and explains its placement rules: a workflow runner runs outside the
executor pod's cgroup, so pod requests do not reflect the CPU a Core Integration run uses, and
the scheduler cannot keep these executors off busy nodes on its own. Upgrade it the same way
as the LargeIngestionGate release below, with `buildbuddy-workflows-pr` and
`-f k8s/buildbuddy/values-workflows-pr.yaml`. Any change to its placement rolls all four
executors; each drains its running task first.

Why a pool of its own: LargeIngestionGate (each staging push plus nightly, ~16 runs/day) and
BazelCI (PRs, ~49 runs/day, ~22 min) shared pool `workflows` and kept evicting each other's
warm runner, so ~45% of runs started cold (cold `bazel build //...` up to 36 min against 1-5
min warm; one PR run hit BuildBuddy's 1h remote-run cap). `buildbuddy.yaml` sends
LargeIngestionGate to `pool: "workflows-lig"` and the three pull-request BazelCI actions to
`pool: "workflows-pr"` (Helm release `buildbuddy-workflows-pr`, `values-workflows-pr.yaml`);
every other action stays on `workflows`. Deploy
the executor BEFORE merging a pool change, or the next staging push fails with
`no registered executors in pool "workflows-lig"`.

Why this cluster and not farm01: the release first lived on farm01, and LargeIngestionGate
failed there every time. farm01 reaches the srql-fixtures CNPG, which runs on this cluster,
over a LAN bridge, and the gate's DB-heavy test timed out (>30 min, failed) on every farm01
run -- three runs before the pool move and every run after it. On carverauto executors the
same test passes in 3-4 min and the whole workflow takes 5-16 min. farm01 may host this pool
again only once it has a local srql-fixtures instance (planned separately); until then, do
not register a `workflows-lig` executor there, because BuildBuddy would hand it runs that
cannot pass.

Memory stays 72Gi requests / 80Gi limits (12/16 CPU, `max_shutdown_duration: 3570s`,
`runner_pool.max_runner_count: 1`). `buildbuddy-workflows` is 40Gi/56Gi so it places one
40GB run; this pool's one LargeIngestionGate action fits the 80Gi advertisement. One paused
runner leaves the ~28.8 GB emptyDir headroom for the in-flight disk cache.

Required pod anti-affinity on `kubernetes.io/hostname` keeps this pod off any node running
`buildbuddy`, `buildbuddy-workflows`, `buildbuddy-workflows-2` or another
`buildbuddy-workflows-lig` pod. Check that such a node still has 72Gi allocatable before
installing; otherwise the pod stays `Pending` and the gate fails with the
`no registered executors` message above.

Install with the same API key the other releases on this cluster use:

```bash
API_KEY=$(kubectl --context carverauto get secret buildbuddy-api-key -n buildbuddy \
  -o jsonpath='{.data.api-key}' | base64 -d)

helm --kube-context carverauto upgrade --install buildbuddy-workflows-lig \
  buildbuddy/buildbuddy-executor --version 0.0.461 \
  -n buildbuddy \
  -f k8s/buildbuddy/values-workflows-lig.yaml \
  --set config.executor.api_key="$API_KEY"

kubectl --context carverauto exec -n buildbuddy <lig-pod> -- printenv MY_POOL
#   workflows-lig

kubectl --context carverauto logs -n buildbuddy \
  -l app.kubernetes.io/instance=buildbuddy-workflows-lig --tail=200 \
  | grep "Initialized task scheduler"
#   CPU: 0 of 16,000 milliCPU allocated, Memory: 0 of 85,899,345,920 bytes allocated
```

The same release-name/`-f` pairing warning as above applies: applying this file to
`buildbuddy-workflows` moves that release's capacity out of `workflows` into `workflows-lig`.

## Workflows (`buildbuddy.yaml`)

The repo-root `buildbuddy.yaml` drives CI. Four things about it are easy to get wrong.

### `steps`, not `bazel_commands`

`bazel_commands` is a legacy field and no longer in the documented schema; it still parses.
`steps` takes **bash** commands rather than bazel subcommands, which matters for the
integration tier: `set -a; . "$FIXTURE_ENV"; set +a` must run in the *same shell* as the
bazel calls that consume it, so those belong in one multi-line `- run: |` step. Separate
steps do not share an environment.

### RBE is selected by the repository profile

BuildBuddy supplies the API key header to workflow invocations, but repository profiles still
own service and platform selection. `--config=ci` inherits `build:remote_base`, which adds the
Linux executor/platform and inherits cache/BES transport from `build:cache_only`. The ignored
`.bazelrc.remote` is absent in BuildBuddy workflows because the workflow runtime injects the key;
developer workstations use that file for the same credential header.

### `self_hosted: true` requires a matching `pool`

Every executor here is self-hosted, so the runner should be too. But `self_hosted` defaults
the workflow pool to the name `workflows`, and `values.yaml` sets **no** `poolName` — these
executors are in the unnamed default pool. Without a matching `pool` the run fails with:

```
No registered executors in pool "workflows" with os "linux" with arch "amd64"
```

`pool: ""` does **not** fix this: an empty string reads as *unset*, so it falls straight back
to `workflows`. BuildBuddy's default pool name is literally the empty string, and there is no
way to spell that in the action YAML.

**RESOLVED, and not the way this section originally guessed.** We briefly set `pool: "default"`,
betting the app's `default_pool_name` was `default`. That bet was *correct* — the scheduler
resolved it to the unnamed default pool — but it did not matter, because the next failure was
a different one wearing similar words:

```
no registered executors in pool "" with os "linux" with arch "amd64" can fit a task
with milli_cpu=3000, memory_bytes=25769803776
```

Read the two apart carefully, because they are diagnosed completely differently:

| message | meaning |
|---|---|
| `No registered executors in pool "X"` | the pool name is wrong or that fleet is not deployed |
| `... in pool "X" ... **can fit** a task with ...` | the pool was found; no member is large enough |

The second is a sizing problem, and `25769803776` is exactly 24 GiB — the action's
`resource_requests`.

**The ceiling is what the startup line advertises, not `requests` — and the formula differs by
fleet.** Read it off the executor's own startup line rather than inferring it:

```bash
kubectl logs -n buildbuddy <pod> | grep "Initialized task scheduler"
#   CPU: 0 of 16,000 milliCPU allocated, Memory: 0 of 24,359,738,368 bytes allocated   (build fleet)
```

| fleet | `limits.memory` | advertised | largest task |
|---|---|---|---|
| build | 32Gi = 34,359,738,368 | 24,359,738,368 (22.7 GiB, limits − 10e9) | 22 GiB |
| workflows | 56Gi = 60,129,542,144 | 60,129,542,144 (56 GiB, full limit — same figure farm01 advertises) | 40 GiB, one at a time |

The build fleet still advertises `limits` minus a flat 10 GB; the workflows fleet does not
reduce at all as of the 2026-09-27 resize (farm01's 56Gi workflow fleet likewise advertises its
full limit). Do not assume either rule carries to the other fleet or survives the next chart/image
change — re-read the log line. Full measurement in `values-workflows.yaml`.

CPU is the limit unreduced: `limits.cpu: "16"` → 16,000 milliCPU. So a fleet can advertise
plenty of CPU while rejecting a task purely on memory, and the message names only the fit
failure, not which dimension missed.

Two consequences. `resource_requests` in `buildbuddy.yaml` is in **GiB** despite the `GB`
suffix — `"14GB"` produced a VM BuildBuddy described as "15.03GB total", which is 14 GiB in
decimal. And raising `requests` alone never helps task placement; raise `limits`, then re-read
the log line.

The runner genuinely needs ~40GB, so the fix was the second-deployment alternative rather than
a pool rename: `pool: "workflows"` in `buildbuddy.yaml` against the dedicated fleet in
`values-workflows.yaml`. See "Two fleets" above. `build/rbe/BUILD` is deliberately **not**
touched — it sets no `Pool`, so build actions keep going to the default pool.

If you ever do need to rename the *default* pool, the three files still have to land together:

| file | change |
|---|---|
| `k8s/buildbuddy/values.yaml` | top-level `poolName: <name>` (sibling of `image`/`replicas`, **not** under `config.executor`) |
| `build/rbe/BUILD` | add `"Pool": "<name>"` to `rbe_platform` `exec_properties` |
| `buildbuddy.yaml` | `pool: "<name>"` — only if you want workflows there too |

Naming the executors without naming the pool in `rbe_platform` sends every RBE request to a
pool with no executors, which breaks all remote builds, not just workflows.

To see what the executors actually register as:

```bash
kubectl exec -n buildbuddy <executor-pod> -- printenv | grep -i pool
```

The workflow actions use the dedicated `workflows` fleet described above (LargeIngestionGate
uses the `workflows-lig` pool; see "Dedicated LargeIngestionGate pool"), not these three build
executors. Their current `resource_requests` live in `buildbuddy.yaml` (memory varies per
action — measured workflows request less than unmeasured load tests; disk is 40GB); change
those together with `values-workflows.yaml` when adjusting placement capacity.

### Where the runner runs decides what it can reach

This is not about fan-out. Compile actions can still use RBE/cache. It matters because every
database-facing **`TestRunner` action must execute on the runner that can resolve and reach
`srql-fixture-rw.srql-fixtures.svc.cluster.local`**. The integration workflow therefore uses
`--strategy=TestRunner=local` for the lifecycle tests and all eight shards. The prepare binary is
`bazel run`, so Bazel builds it under the selected profile and launches it on the runner. With a
cloud runner, lifecycle and shard actions all fail to reach the fixture rather than only the setup
steps failing.

Full reachability matrix and the fixture-credential design: `../../openspec/notes/archive/bazel-bb-ci.md`.

### The runner's Bazel caches: what is shared, and what must not be

Every workflow runner bind-mounts the executor's `/bazel-caches` volume as `/bazel-cache`
(the `oci.mounts` entry in `values-workflows.yaml`). Two of the Bazel client's three caches
live there and are shared by every Bazel server on the pod; the third deliberately does not:

| cache | location | shared across runners? | counts against `max_runner_disk_size_bytes`? |
|---|---|---|---|
| `--repository_cache` | `/bazel-cache/repo` | yes -- content-addressed, write-once | no -- bind mount, not the workspace |
| `--repo_contents_cache` | `/bazel-cache/repo-contents` | yes -- file-locked (`gc_lock`) | no -- same mount |
| `--disk_cache` | `/home/buildbuddy/bazel-disk-cache` on each runner's rootfs | no -- one overlay per container | no -- outside the workspace bind |

The disk cache cannot be shared because a paused runner keeps a resident Bazel server
(`startup --max_idle_secs=0`) beside the in-flight one. The workflows pod advertises 56Gi,
which fits one 40GB run and not two. That paused server stays
idle but alive until its next task or eviction. With `--experimental_disk_cache_gc_max_size`
set, **each** of those servers runs its own disk-cache GC as an idle task after
`--experimental_disk_cache_gc_idle_delay` (5m default). The GC serializes only against other
GC passes (`<cache>/gc/lock`); readers take no lock -- so one server's background deletions
raced another server's reads on the shared directory and failed BazelCI on a Markdown-only
PR with `(Exit 34): [unix_jni.cc:444] /bazel-cache/disk/ac/b4/<hash> (Permission denied)`
(https://github.com/carverauto/serviceradar/issues/4863, invocation
`f525cc80-510b-49ab-80e0-fbc2579e7796` on `buildbuddy-workflows-...-25f5v`, 2026-09-27;
executor logs showed a parked runner's server idle on the same cache for the entire run).

`build:ci --disk_cache=/home/buildbuddy/bazel-disk-cache` (`.bazelrc`) is an absolute path on
the runner rootfs, inside the home `useradd --create-home` already gave uid 1001, and not a
bind of `/bazel-caches`. The runner is that user
(`docker/images/Dockerfile.workflow-runner`). `/` is root:root 0755, so a directory created
directly under `/` fails with the same Permission denied the init container exists to prevent
on the shared mount. `~` does not work either. The workflow OCI spec sets no `HOME` (env is
`PATH` and `HOSTNAME`), so `ci_runner` `ensureHomeDir()` sets `HOME` to
`/buildbuddy-execroot/.home` before Bazel, and Bazel expands `~` from `user.home`. That
directory is inside the workspace bind. `Workspace.DiskUsageBytes` walks only that bind when
deciding `max_runner_disk_size_bytes` (60GB in `values-workflows.yaml`), so a cache there is
added to the checkout and the output base. GC does not trim it until the server has been idle
for 5 minutes, and a recycled runner holding all three can be rejected with
`max_disk_usage_exceeded`.

`/home/buildbuddy/bazel-disk-cache` is on the runner rootfs. Each container's writable layer
is its own overlay upperdir,
`/cache/remotebuilds/executor/oci/run/<cid>/tmp/rootfs.upper`, inside the pod's `120Gi`
`/cache` `emptyDir` volume alongside the workspace and the 40 GB filecache, not
tmpfs. The filecache startup scan does not walk `remotebuilds` (it only scans group
directories). The upperdir is outside `/buildbuddy-execroot`, so the 60GB recycle limit does
not include the disk cache. The cache counts against the `120Gi` `/cache` `emptyDir` instead,
trimmed toward `--experimental_disk_cache_gc_max_size=6G` only after the server has been
idle for 5 minutes (`build:ci` only; `build:remote` stays `50G` on workstation disks). That
6G is not the in-flight size. The cache retired off the shared hostPath was ~22G, and both
workflow pools set `max_runner_count: 1` so one such cache is in flight. 40 GB filecache +
60 GB workspace leaves ~28.8 GB of the `120Gi` emptyDir for it. A recycled runner keeps the
same container, so its cache stays warm; removing the runner deletes the bundle, and the cache
with it. A fresh runner's missing action outputs come from the remote cache. Do not add an
`oci.mounts` entry for this path: one shared directory is the Exit 34 race.

**No helm redeploy is required for the fix to take effect.** The runner reads `.bazelrc` from
its per-run checkout, so the per-runner disk cache begins with the first run of the merged
commit. The `values-workflows.yaml` change (the init container stops creating
`/bazel-caches/disk`) is hygiene and lands with the next executor rollout; until then the
extra directory is harmless -- the init container chowns the `/bazel-caches` parent, so a
pre-fix checkout that still asks for `/bazel-cache/disk` can create it.

**farm01 is unaffected.** Its workflow replicas already use a 56Gi limit, which places one
40GB run; this fleet now matches that. They park recycled runners the same way, so the
idle-GC race was latent on farm01 too and the same per-runner cache closes it. No farm01
values change is needed.

**Reclaiming the old shared disk cache.** The stale host directories
`/mnt/buildbuddy/bazel-caches-workflows/disk` (~22G when retired; plus
`bazel-caches-workflows-2/disk` on the second release's node, and the matching dirs on
farm01's nodes) can be removed by hand on each node once the change has rolled out. Nothing
reads them anymore.

## Cache proxy

Three `bb-cache-proxy-buildbuddy-enterprise-cache-proxy-{0,1,2}` pods run the
[BuildBuddy Enterprise Cache Proxy](https://www.buildbuddy.io/docs/enterprise-proxy) chart in
this namespace. The proxy is a read/write-through cache in front of the BuildBuddy Cloud cache
at `carverauto.buildbuddy.io`: it serves what it already holds from inside the cluster and only
crosses the WAN for what it does not. Keeping that bulk traffic between our own servers is the
entire point of running it.

### The failure mode this section exists to prevent

**A cache proxy that nothing addresses is indistinguishable from a healthy one.** It registers
with the app, appears in the Cache Proxy tab, reports its version and uptime, passes its health
checks — and carries no traffic, because a proxy is never chosen automatically. Every client
has to name it. That is the state this cluster was in until the wiring below was added: three
proxies deployed, registered, visible in the UI, and idle.

There are exactly **two** hops to point at it, and they are independent — either works without
the other.

### 1. Executors (the bulk of the traffic)

`config.executor.cache_target` in both `values.yaml` and `values-workflows.yaml`.

This is the one that matters. Left unset it **defaults to `app_target`**, so cache traffic
follows the control plane out to BuildBuddy Cloud. Setting it splits the two: ByteStream, CAS,
ActionCache, Capabilities and the OCI fetcher move to the proxy, while scheduler registration,
task assignment and execution status stay on `app_target`. Across 3–10 executors at
`--jobs=100`, that is every action input read and every action output write.

`app_target` must keep naming the app — the proxy hosts no scheduler, so the two are not
interchangeable.

Deploy as usual (`./deploy.sh` for the build fleet; the workflow fleet is the hand-typed
`helm upgrade buildbuddy-workflows ... -f values-workflows.yaml`, see **Two fleets**), then
confirm the executor actually dialled it:

```bash
kubectl logs -n buildbuddy -l app.kubernetes.io/name=buildbuddy-executor --tail=200 \
  | grep 'Connecting to cache target'
# want: Connecting to cache target "grpc://bb-cache-proxy-...svc.cluster.local:1985"
```

### 2. Bazel clients through the public TLS edge (the default)

`build:cache_only` in `//.bazelrc` moves only `--remote_cache` to
`grpcs://cache-proxy.carverauto.dev:443`. That hostname terminates TLS on the shared Envoy
gateway and forwards HTTP/2 gRPC to the proxy's ClusterIP Service on port 1985. This is what
workstations and `--config=remote` use. BazelCI (`--config=ci`) overrides `--remote_cache` to
the same in-cluster h2c Service the executors use, because hairpinning the runner through the
shared Envoy+Coraza listener RST_STREAMs `FindMissingBlobs`.

**There is nothing to opt into.** `--config=ci` inherits `remote_base`, so CI and
`make test` take the proxy path. A host-native integration run selects `build:cache_only`
directly, retaining the same cache/BES transport without selecting Linux RBE:

```bash
make build-workspace-cache    # bazel build -c opt --config=ci //...
make test                     # bazel test -c opt --config=ci //... (unit tiers)
bazel test -c opt --config=cache_only --config=database_env --strategy=TestRunner=local \
  --//build:enable_integration_tests --test_tag_filters= --nocache_test_results \
  //elixir/serviceradar_core:integration_tests_s0
```

The shard command assumes the matching disposable database was provisioned first. Follow the
explicit sweep/prepare/migrate/provision/test/teardown sequence in `AGENTS.md` or the
`srql-fixtures-db-tests` skill. There is no shell wrapper: Bazel does not order lifecycle targets
or guarantee a finalizer across invocations.

`make build-workspace-cache` and `make test-cache` still exist, but only as aliases that swap in
the CI flags — `BAZEL_CACHE_PROXY_CONFIG` in `//Makefile` is deliberately **empty**.

> **Do not write `--config=cache_proxy`.** Its transport settings now live in
> `build:cache_only`, inherited by `build:remote_base`; the old profile no longer exists. Bazel
> treats an undefined config as a hard error, not a warning:
>
> ```
> ERROR: Config value 'cache_proxy' is not defined in any .rc file   (exit 2)
> ```
>
> so a stale reference takes out an entire entrypoint rather than quietly skipping the proxy.
> `//buildbuddy_cache_proxy_config_test.py` asserts that every `--config` named by `//Makefile`
> or `//buildbuddy.yaml` is defined in `//.bazelrc`, precisely because this already happened
> once.

The routes are intentionally different:

| hop | endpoint | purpose |
|---|---|---|
| executor `cache_target` | `grpc://bb-cache-proxy-buildbuddy-enterprise-cache-proxy.buildbuddy.svc.cluster.local:1985` | bulk CAS/ActionCache traffic stays inside the cluster |
| Bazel `build:ci` `--remote_cache` | same in-cluster h2c Service | BazelCI client in the workflow runner does not hairpin through Envoy |
| Bazel `build:cache_only` / `build:remote` `--remote_cache` | `grpcs://cache-proxy.carverauto.dev:443` | workstations use public DNS and TLS |
| Bazel executor and BES | `grpcs://carverauto.buildbuddy.io` | scheduling and build-event services remain upstream |

The executors keep the in-cluster FQDN rather than the public edge, and that asymmetry is
deliberate: they are ordinary pods, so their traffic never leaves the cluster and never pays for
TLS termination at the gateway.

Do not point `--remote_executor`, `--bes_backend`, or `--bes_results_url` at the proxy. It hosts
none of those services, and the failure is silent rather than loud — the proxy is a BuildBuddy
server too, so it accepts the RPCs and the build simply stops appearing where anyone looks for
it. `--remote_bytestream_uri_prefix=carverauto.buildbuddy.io` is likewise required: Bazel derives
`bytestream://` artifact URIs from `--remote_cache`, while the BES and UI still fetch those
artifacts through the upstream BuildBuddy hostname. Get it wrong and builds still pass — only the
timing profile quietly fails to load.

Keep the `try-import` entries at the bottom of `//.bazelrc`. An rc file can only override
configs defined before it, so an override in `.bazelrc.remote` placed above `build:cache_only`
or `build:remote_base` is silently overwritten by them.

Measured on a full `//...` from a workstation: **~11 min direct, ~3-4 min through the proxy.**
The win is round-trip latency, not bandwidth — a `//...` build issues thousands of
`GetActionResult` and `FindMissingBlobs` calls, each costing a WAN RTT to BuildBuddy Cloud
against roughly a millisecond to the proxy. Reasoning about bytes predicts a small win and is
wrong by ~3x, because `--remote_download_minimal` already suppressed the byte volume.

### Authentication and transport boundary

The public listener is TLS-only. Envoy terminates TLS and routes gRPC; it does not replace or
duplicate BuildBuddy authentication. The cache proxy's native BuildBuddy authentication is the
authoritative access decision. Clients send their existing BuildBuddy credential, and the proxy
delegates remote authentication/JWT validation to the upstream BuildBuddy instance with JWT
reparsing disabled.

The client credential remains in BuildBuddy's runner configuration or the gitignored
`.bazelrc.remote`; it MUST NOT be committed to `.bazelrc`, the Makefile, workflow YAML, Helm
values, or the GitOps route. The proxy's own upstream key is separate, lives in the
`buildbuddy-cache-proxy-api-key` Kubernetes Secret, and is injected with `--set` as documented in
`values-cache-proxy.yaml`.

Do not use a TCP connect or an anonymous Capabilities response as proof of authorization:
Capabilities may be readable without a credential. A validation canary MUST execute a protected
ActionCache/CAS operation. Any real authenticated build — `make build-workspace` or
`bazel test -c opt --config=ci //...` — does that and is the preferred end-to-end check, since
both now route through the proxy by default.

### Staged rollout and rollback

1. Deploy the shared-gateway route, certificate reconciliation, DNS record, cross-namespace
   grant, and h2c edge Service from the GitOps repository. The Helm-managed proxy Service stays
   `ClusterIP`; no listener, LoadBalancer, or NodePort is added to it.
2. Confirm public DNS, certificate verification, and HTTP/2 ALPN before sending credentials:

   ```bash
   openssl s_client -connect cache-proxy.carverauto.dev:443 \
     -servername cache-proxy.carverauto.dev -alpn h2 </dev/null
   ```

3. With a local ignored `.bazelrc.remote` holding the credential header, run
   `make build-workspace-cache`, then `make test`. Confirm the BuildBuddy invocation and the
   cache-proxy hit/read/write metrics.
4. Run `bazel test //:buildbuddy_cache_proxy_config_test` to catch endpoint, bytestream-prefix,
   dangling-`--config`, or Make-alias drift.

**Rollback** is a one-line change of `build:cache_only --remote_cache` in `//.bazelrc` back to
`grpcs://carverauto.buildbuddy.io`. Because the proxy is now the default rather than an opt-in,
there is no per-job switch to flip: an edge outage affects every remote build until that line
changes, which is the trade accepted in exchange for nobody having to remember a flag.

Rollback is still client-first, because that one line is the only client-side dependency on the
public route. The executor fleet reaches the proxy over the internal ClusterIP path throughout
and is untouched by it, so the public GitOps route can be withdrawn after clients have reverted
without interrupting remote execution or its high-volume cache traffic.

The backend service itself must remain private after every chart upgrade:

```bash
kubectl get svc -n buildbuddy bb-cache-proxy-buildbuddy-enterprise-cache-proxy -o wide
# want: TYPE ClusterIP, EXTERNAL-IP <none>
```

### Three releases, one namespace

`values-cache-proxy.yaml` captures this release. Note it is a **different chart** from the two
executor fleets in **Two fleets** above, so the warnings there about matching release name to
`-f` apply with one addition: the proxy's API key is not in the file, so an upgrade that omits
`--set config.cache_proxy.api_key=...` leaves it unable to authenticate upstream.

Executor `/cache` now uses a per-pod `120Gi` `emptyDir` (`values.yaml`,
`values-workflows.yaml`, `values-workflows-lig.yaml`), while the remaining `hostPath`s in this
namespace stay distinct — `/mnt/buildbuddy/bazel-caches*` for the executors' Bazel repo caches
and `/mnt/buildbuddy/cache-proxy` for the cache proxy — so no two cache managers ever share a
directory. Their size budgets still stack on one worker disk; see the `max_size_bytes` note in
`values-cache-proxy.yaml` for the DiskPressure arithmetic before raising any of them.

### Measuring the split

`./podmonitor-cache-proxy.yaml` scrapes the proxies, because kube-prometheus-stack discovers
targets through CRDs and ignores the chart's `prometheus.io/scrape` annotations. The
hit/miss label is the local-vs-upstream split:

```promql
sum(rate(buildbuddy_proxy_byte_stream_read_bytes{cache_hit_miss_status="hit"}[1h]))
  / sum(rate(buildbuddy_proxy_byte_stream_read_bytes[1h]))
```

A near-zero denominator means nothing is addressing the proxy — recheck the two hops above
before looking anywhere else. Per-proxy summaries are also in the web UI's Cache Proxy tab.
