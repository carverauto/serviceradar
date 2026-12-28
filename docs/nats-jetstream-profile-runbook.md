# NATS JetStream Sizing Profile Runbook

Operator procedure for the Helm chart's JetStream sizing profiles
(`nats.jetstream.profile`): what the render-time budget checks, how to move a
live install to a larger profile, and how to hand a collector-owned stream back
to EventWriter. This page is not part of the published Docusaurus site under
`docs/docs/`.

Background: openspec change `update-jetstream-storage-budget` (design D5, D6,
D8).

## What the chart enforces

NATS reserves a stream's full `max_bytes` on every server that holds one of its
replicas, and it cannot place a new stream once no server has that much of
`max_file_store` left (err 10005, "insufficient storage"). The chart owns every
reservation ServiceRadar creates and checks them at render time:

| Profile | `max_file_store` | Target PVC (`nats.persistence.size`) |
| --- | --- | --- |
| `compact` | 9G (8.38 GiB) | 10Gi |
| `small` (default) | 36G (33.53 GiB) | 36Gi |
| `medium` | 100G (93.13 GiB) | 100Gi |
| `large` | 500G (465.66 GiB) | 500Gi |

**Compact support boundary:** `compact` is supported only for new deployments,
pilots and other low-data installs. It is not a supported downgrade target from
`small` or a larger profile. Existing streams and buckets can retain larger
limits when their stored data exceeds a compact cap, so the desired profile
budget does not prove that a downgrade will fit. Use `small` or larger for any
install that has accumulated data beyond compact's stream caps.

`TELEMETRY_EDGE_RECORD_V1_BULK` is reserved in every profile (R3, 496 MiB on
`compact`, 880 MiB on `small`, 944 MiB on `medium`, 960 MiB on `large`, and
23 MiB on `tenant-2g`), and so are its audit and security-quarantine streams
`TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK` and
`TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK` (R3, 64 MiB each except
8 MiB each on `tenant-2g`), and EventWriter's dead-letter stream
`TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` (R3, 64 MiB except 32 MiB on `compact` and
`small`, and 4 MiB on `tenant-2g`; see
`docs/edge-record-dead-letter-runbook.md`), and the
recovery work queue `TELEMETRY_EDGE_RECORD_RECOVERY_V1` (R3, 64 MiB except
4 MiB on `tenant-2g`), and core's `ADDON_RECORDS` stream of relayed add-on
records (R3, 64 MiB on `small` and `medium`, 1 GiB on `large`, 128 MiB on
`compact` and 4 MiB on `tenant-2g`; `small`, `medium` and `tenant-2g` take it
from their primary bulk reservation, so their totals are unchanged once that
smaller bulk cap applies).

Every profile reserves R3 space for `ADDON_RETURNS` from primary bulk storage.
The cap is 16 MiB on compact, small and medium, 64 MiB on large and 1 MiB on
tenant-2g. Allow that much extra headroom per replica during upgrades until
the lower bulk cap takes effect. The stream is a work queue: a reply leaves it
once its add-on acknowledges it, or after 24 hours. A full stream refuses new
replies, so their publisher sees the error, and never evicts a waiting one.
Check `nats consumer info ADDON_RETURNS addon-returns-v1` for pending deliveries
and redeliveries. Core recreates that consumer on reconnect. Packaged single-node
installs should set `SERVICERADAR_JS_ADDON_RETURNS_REPLICAS=1` and budget
`SERVICERADAR_JS_ADDON_RETURNS_MAX_BYTES` alongside the records stream.

Clusters that ran an unreleased build with limits retention must delete the
old `ADDON_RETURNS` stream once before core can create the work queue.
JetStream cannot change the stream's retention policy in place. Deleting the
stream also deletes any returns it still holds.

Upgrading `small`, `medium` or `tenant-2g` to the release that adds
`ADDON_RECORDS`: core lowers a discard-new stream's `max_bytes` only when it
stores strictly less than the new cap, so the primary bulk stream can keep its
old cap for a while. Until it drops, the new `ADDON_RECORDS` reservation is additional
and the most loaded server can need more than the table below. Before the
rollout, compare `TELEMETRY_EDGE_RECORD_V1_BULK`'s stored bytes
(`nats stream info TELEMETRY_EDGE_RECORD_V1_BULK`, State: Bytes) with its new
cap, and let EventWriter drain the backlog until it is below that cap (equal is
not enough). After core reconciles the stream, check that its Maximum Bytes is
the new cap. Packaged (deb/rpm) installs have further steps: see
[Packaged upgrades that add ADDON_RECORDS](#packaged-upgrades-that-add-addon_records).

Per-server need with the camera semantic search worker disabled, using the
chart's full/spread formula:

| Profile | Servers | Need | Limit |
| --- | --- | --- | --- |
| `compact` | 3 | 4.61 GiB (4954871126 bytes) | 7.12 GiB |
| `compact` | 1 | 5.16 GiB (5536481280 bytes) | 7.12 GiB |
| `small` | 3 | 23.74 GiB (25490183510 bytes) | 28.50 GiB |
| `small` | 1 | 25.53 GiB (27413970944 bytes) | 28.50 GiB |
| `medium` | 3 | 79.16 GiB (84993376256 bytes) | 79.16 GiB |
| `medium` | 1 | 77.84 GiB (83584090112 bytes) | 79.16 GiB |
| `large` | 3 | 387.00 GiB (415538085888 bytes) | 395.81 GiB |
| `large` | 1 | 376.38 GiB (404129579008 bytes) | 395.81 GiB |
| `tenant-2g` | 3 | 1.58 GiB (1699741696 bytes) | 1.58 GiB |

These figures include the [recording stream reservation](#recording-stream-reservation)
and assume [native MQTT](./docs/helm-configuration.md#native-nats-mqtt) is disabled.
For example, three small servers with a 30G store leave 9816490 bytes before
the 85% limit of 25500000000 bytes.

With `nats.replicas` of 1 or 2, `small`, `medium` and `large` use their
single-server size table, the same sizes the Docker Compose presets ship (for
example `flows` is 3 GiB instead of 8 GiB in `small`). Profiles without
`singleServerSizes`, including `compact` and `tenant-2g`, reuse `sizes` for
every server count. On one server every stream reserves its full size, and on
two the R3 streams still land on both servers; both tables now fit the `small`
budget, but the single-server table is used for Compose compatibility. The
`tenant-2g` profile is a hosted-tenant plan (see "Hosted tenant plans" below).

When the chart deploys NATS itself, every stream replica count it renders is
capped at `nats.replicas`: a standalone nats-server rejects any stream with
more than one replica, so on one server the R3 values in `values.yaml` render
as 1. The budget marks each capped stream in its output. For `ADDON_RECORDS`,
see the replica floor under `core.eventWriter.streams.addon_records` in
[`helm-configuration.md`](docs/helm-configuration.md). Against an external NATS
the configured replica counts are kept.

The per-stream sizes of each profile are chart data in
`helm/serviceradar/files/jetstream-profiles.yaml`. Per-stream chart values
override the corresponding profile sizes. The Vantage addon's media worker
creates its two streams at fixed sizes, which the budget counts while
`vantage.enabled` is set; see
[Vantage addon hooks](../helm/serviceradar/README.md#serviceradar-vantage-addon-hooks).
`nats.jetstream.maxFileStore` overrides the profile's `max_file_store`.
NATS reads `G` as 10^9 bytes and `Gi` as 2^30 bytes. The chart renders the
exact byte count.

The NATS template enforces two limits for every profile:

1. **Reservation budget.** With `n = nats.replicas`, a stream with at least
   `n` replicas reserves its `max_bytes` on every server ("full"); the others
   are "spread". The chart computes

   ```
   need = sum(max_bytes of full)
        + ceil(sum(max_bytes * replicas of spread) / n)
        + max(max_bytes of spread)
   ```

   and fails when `need` is above 85% of `max_file_store`, listing every
   stream with its size, replicas, bucket and the value it came from. The 15%
   margin is room for streams a later release adds. `flows` and
   `ARANCINI_CAUSAL` are always counted at the collector size, even when the
   collector is disabled, because a collector that claimed its stream keeps
   that size. `nats.jetstream.allowOvercommit: true` skips this check and
   also emits `allow_overcommit: true` in the rendered NATS server JetStream
   config block, so the NATS server itself will not enforce reservation
   accounting. Without `allow_overcommit` in the server config, NATS can
   reject stream and object-store placement (err 10005, "insufficient
   storage") even after the Helm budget check passes or is bypassed.

2. **Disk ceiling.** The chart fails when `max_file_store` is above 94% of
   `nats.persistence.size`. A reservation ceiling larger than the volume lets
   NATS fill the disk, which is worse than an unplaceable stream, so
   `allowOvercommit` does NOT skip this check.

When the reservation budget check fails, lower a configurable reservation,
move to a larger profile (next section), or set `allowOvercommit` after
deciding the risk is acceptable. If a fixed worker stream exceeds the file
store itself, increase the file store before enabling the worker.

## Moving a live install to a larger profile

A profile never resizes the NATS PVCs. `nats.persistence.size` feeds the
StatefulSet `volumeClaimTemplates`, which Kubernetes refuses to change on a
live StatefulSet, so selecting `medium` on a 30Gi install fails to render with
the disk-ceiling message until the volumes have been expanded. The supported
path is the standard volume-expansion procedure below. The chart does not
automate any of it.

The example moves `small` (30Gi) to `medium` (100Gi). Substitute your
namespace for `<ns>`, your Helm release for `<release>`, and `500Gi` / `large`
for the large profile.

### 1. Confirm the StorageClass can expand volumes

```
kubectl -n <ns> get pvc -o custom-columns=NAME:.metadata.name,CLASS:.spec.storageClassName,SIZE:.status.capacity.storage | grep nats-data-serviceradar-nats
kubectl get storageclass <class> -o jsonpath='{.allowVolumeExpansion}{"\n"}'
```

The second command must print `true`. If it prints `false` or nothing, stop:
see "StorageClass without volume expansion" below.

Record the PVC UIDs so you can confirm later that the same claims survived:

```
kubectl -n <ns> get pvc -o custom-columns=NAME:.metadata.name,UID:.metadata.uid | grep nats-data-serviceradar-nats
```

### 2. Pause anything that would re-apply the old StatefulSet

If Argo CD manages the release, disable automated sync for the Application
before step 4, or it recreates the StatefulSet from the old values as soon as
it is deleted:

```
kubectl -n argocd patch application <app> --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
```

### 3. Expand every NATS PVC and wait for the resize

The claims are `nats-data-serviceradar-nats-<ordinal>`, one per NATS replica.
Patch each one:

```
kubectl -n <ns> patch pvc nats-data-serviceradar-nats-0 -p '{"spec":{"resources":{"requests":{"storage":"100Gi"}}}}'
kubectl -n <ns> patch pvc nats-data-serviceradar-nats-1 -p '{"spec":{"resources":{"requests":{"storage":"100Gi"}}}}'
kubectl -n <ns> patch pvc nats-data-serviceradar-nats-2 -p '{"spec":{"resources":{"requests":{"storage":"100Gi"}}}}'
```

Wait until every claim reports the new capacity:

```
kubectl -n <ns> get pvc -o custom-columns=NAME:.metadata.name,CAPACITY:.status.capacity.storage,CONDITIONS:.status.conditions[*].type | grep nats-data-serviceradar-nats
```

`CAPACITY` must read `100Gi` for every claim. A `FileSystemResizePending`
condition means the volume grew but the filesystem is resized when the pod
restarts; the pod roll in step 5 does that. Any other condition, or a capacity
that never changes, is a storage-driver problem to resolve before continuing.

### 4. Delete the StatefulSet, keeping its pods and PVCs

```
kubectl -n <ns> delete statefulset serviceradar-nats --cascade=orphan
```

`--cascade=orphan` removes only the StatefulSet object. The NATS pods keep
running and serving, and the PVCs are untouched.

### 5. Upgrade with the new size and profile

Set both values together in the values files your install uses (Git for an
Argo CD install), or pass them on the command line alongside the complete
deployment overrides. Values files that still set `mediaWorker` keys must move
them to the Vantage addon chart, see
[Vantage addon hooks](../helm/serviceradar/README.md#serviceradar-vantage-addon-hooks).

```
helm upgrade <release> <chart> -n <ns> --reset-values -f my-values.yaml \
  --set nats.persistence.size=100Gi \
  --set nats.jetstream.profile=medium
```

For Argo CD, commit the same two values, re-enable automated sync (or sync
once by hand), and let it apply. Helm recreates the StatefulSet with the new
`volumeClaimTemplates`; it adopts the orphaned pods and the existing PVCs and
rolls the pods one at a time onto the new `max_file_store`.

### 6. Verify

```
kubectl -n <ns> rollout status statefulset/serviceradar-nats
kubectl -n <ns> get pvc -o custom-columns=NAME:.metadata.name,UID:.metadata.uid,CAPACITY:.status.capacity.storage | grep nats-data-serviceradar-nats
kubectl -n <ns> exec deploy/serviceradar-tools -- nats server report jetstream
```

- Every NATS pod is ready and the rollout completed.
- The PVC UIDs match the ones recorded in step 1 and read `100Gi`.
- `nats server report jetstream` shows each server's reserved storage below
  85% of its new limit, and every stream is placed.

### StorageClass without volume expansion

A StorageClass without `allowVolumeExpansion: true` cannot move up a profile in
place. It needs a new install (or a new NATS StatefulSet on larger volumes)
followed by a data migration of the streams you need to keep. The chart does
not automate this. Until then, stay on the current profile and keep sizes
within its budget.

## Packaged upgrades that add ADDON_RECORDS

A deb/rpm upgrade keeps an edited `/etc/nats/nats-server.conf` and
`/etc/serviceradar/jetstream-sizes.env`. The NATS postinstall renders the
partition into `nats-server.conf`, so that file is normally preserved and keeps
the old core publish allowlist. Until the steps below are done, core can create
`ADDON_RECORDS` but the broker denies every add-on record publish, and core
may size the stream from its 1 GiB default.

1. Add `"addons.records.>"` to the publish `allow` list of the core user
   (`CN=core.serviceradar,O=ServiceRadar`) in the active NATS configuration,
   next to `"config.>"`. The packaged templates show the result:
   `build/packaging/nats/config/nats-server.conf`, or
   `build/packaging/nats/config/nats-cloud.conf` for deployments using the cloud
   template. Reload the broker (`systemctl reload serviceradar-nats`, or restart
   it if reload is not available).
2. In `/etc/serviceradar/jetstream-sizes.env`, add
   `SERVICERADAR_JS_ADDON_RECORDS_MAX_BYTES` and
   `SERVICERADAR_JS_ADDON_RECORDS_REPLICAS=1`, and set
   `SERVICERADAR_JS_TELEMETRY_EDGE_RECORD_V1_BULK_MAX_BYTES`, using the values of
   the profile the file was built from (`docker/compose/profiles/small.env`,
   `medium.env` or `large.env`; the shipped file is the small profile).
3. Drain the primary bulk stream below its new cap as described under
   "What the chart enforces", then restart core-elx
   (`systemctl restart serviceradar-core-elx`).
4. Verify the effective limits: `nats stream info ADDON_RECORDS` reports the
   configured Maximum Bytes and one replica, and
   `nats stream info TELEMETRY_EDGE_RECORD_V1_BULK` reports its new Maximum
   Bytes.
5. Before enabling record relay on any agent, check that core's identity gets
   an acknowledgement from `ADDON_RECORDS`: with core's credentials,
   `nats request addons.records.ref-addon.v1 test` must return a PubAck naming
   stream `ADDON_RECORDS`, not a permissions violation or a timeout. To remove
   the probe, delete only the sequence that PubAck returned
   (`nats stream rmm ADDON_RECORDS <seq>`); never purge the subject, which
   would also delete relayed records that core will not publish again.

## Hosted tenant plans

A hosted tenant runtime (`helm/serviceradar/values-tenant.yaml`) is sized by its
plan, not by a PVC. The plan entitlement `nats_limits.js_disk_storage` is the
tenant's per-server JetStream file store, and the hosted control plane turns it
into a profile name when it renders the tenant's values:

| Plan `js_disk_storage` | `nats.jetstream.profile` |
| --- | --- |
| `2G` | `tenant-2g` |
| `36G` | `small` |
| `100G` | `medium` |
| `500G` | `large` |

Rules for the mapping (the control-plane change itself lives in the
serviceradar-control repository):

- Map by exact value. The profile's `max_file_store` must equal the plan's
  `js_disk_storage`; do not pick the nearest profile, and do not pass the plan
  value as `nats.jetstream.maxFileStore` next to a profile sized for a different
  store.
- A plan value with no profile needs a new profile in
  `helm/serviceradar/files/jetstream-profiles.yaml`, sized so the chart's budget
  passes with the tenant's replica counts, rather than per-stream overrides in
  the control plane. The chart rejects an unknown profile name at render time.
- Keep `nats.persistence.size` at or above `max_file_store / 0.94` (the chart's
  disk ceiling). The tenant overlay leaves it at the chart default, 36Gi, which
  covers `tenant-2g`.
- Per-stream overrides remain allowed on top of a profile and are checked by
  the same budget.

`tenant-2g` is sized for three NATS servers and the replica counts
`values-tenant.yaml` sets (KV, objects, `events`, plugins, `ARANCINI_CAUSAL`,
`metrics`, `scan_results`, `NOTIFICATIONS`, `TELEMETRY_EDGE_RECORD_V1_BULK` at
23 MiB, its audit and security-quarantine streams at 8 MiB each, its
dead-letter stream at 4 MiB, the separate recovery stream at 4 MiB,
`ADDON_RECORDS` at 4 MiB, `ADDON_RETURNS` at 1 MiB, and the fixed 64 MiB `EXPOSURE_RECOVERY`
reservation at R3; `flows` and the remaining EventWriter and exposure streams
at R1). Full reservations are 1172 MiB. Spread totals 579 MiB, including the
recording stream, and the most loaded server needs 1172 + ceil(579 / 3) + 256 = 1621 MiB (1699741696 bytes, 1.58 GiB)
against the 1700000000-byte (1.58 GiB) limit. Profile settings are in
`helm/serviceradar/files/jetstream-profiles.yaml`.

The chart checks the per-server limit only. If the control plane also enforces
`js_disk_storage` as a JetStream account limit, NATS counts a stream with more
than one replica at `max_bytes * replicas` against an un-tiered account limit,
so the same streams need 1172 MiB * 3 + 579 MiB = 4095 MiB (3.9990234375 GiB) of
account storage, not 2G. That sum includes `TELEMETRY_EDGE_RECORD_V1_BULK` and
its audit, security-quarantine and dead-letter streams.
An account limit for these plans must be at least that sum, or tiered per
replica count.

## Recording stream reservation

The chart budgets one replica of `CAMERA_RECORDING_EVENTS` by default, even
with capture disabled and when rendered by GitOps. The default
`cameraRecordingEvents.maxBytes` is 3 MiB on `tenant-2g`, 32 MiB on `medium`
and 64 MiB elsewhere. Events older than `cameraRecordingEvents.maxAge` (30 days
unless set) are discarded too; at these sizes the byte cap is normally reached
first. The [recording runtime guide](nvr-runtime.md#recording-block-events)
explains how to size the stream and how a consumer replays discarded events.
Keep the existing size and replica count while paused.
After removing the stream from NATS, set
`cameraRecordingEvents.decommissioned: true` with capture disabled to release
the reservation.

## Reclaiming a stream after disabling a collector

`events`, `flows` and `ARANCINI_CAUSAL` each have two possible owners: a
collector (otel log-collector, flow-collector, bmp-collector) and EventWriter,
which creates them with a small fallback size when no collector has. The owner
is recorded on the stream in the metadata key `serviceradar.owner`.

Disabling a collector does not release its stream: the claim and the
collector's size stay, and nothing reconciles them. The render-time budget
already counts `flows` and `ARANCINI_CAUSAL` at the collector size, so this is
safe, but the stream keeps its larger reservation until it is reclaimed. To
hand it back to EventWriter, set the claim to `event-writer`:

```
kubectl -n <ns> exec deploy/serviceradar-tools -- nats stream edit ARANCINI_CAUSAL --metadata serviceradar.owner=event-writer -f
```

(`flows` works the same way.) EventWriter's ownership reconcile timer picks
this up at its next tick, within 5 minutes by default, with no grace period and
no core restart, and reconciles the stream to its fallback size, evicting the
oldest messages if the stream holds more than that. Check the result with
`nats stream info ARANCINI_CAUSAL`.

`--metadata` replaces the stream's whole user metadata map; ServiceRadar sets
only `serviceradar.owner`, so that is the only key to carry over.

Removing the claim instead of setting it makes the stream unclaimed:
EventWriter then waits for its grace period (15 minutes by default) before it
claims and reconciles the stream, so a dedicated owner that starts in that
window claims it first. Syslog and legacy JSON trap collectors can
[resize an unclaimed `events` stream](docs/edge-outage-sizing.md#before-upgrading-or-restarting-collectors)
without claiming it. To remove the key, write the stream's current config without
it (with `jq` on your workstation) and apply that config:

```
kubectl -n <ns> exec deploy/serviceradar-tools -- nats stream info ARANCINI_CAUSAL --json \
  | jq '.config | del(.metadata["serviceradar.owner"])' > stream.json
kubectl -n <ns> exec -i deploy/serviceradar-tools -- nats stream edit ARANCINI_CAUSAL --config /dev/stdin -f < stream.json
```

Until either change takes effect, `ARANCINI_CAUSAL` keeps the BMP collector's reservation.
