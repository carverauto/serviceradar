# StarRocks operator

This directory is the supported way to install the StarRocks warehouse that
ServiceRadar's optional analytics (`analytics.starrocks.*` in
`helm/serviceradar`) connect to. The ServiceRadar chart does not install
StarRocks; it connects to a cluster you run, and these files are that cluster:

| File | What it installs |
| --- | --- |
| `values.yaml` | the StarRocks operator, chart/operator **1.11.7** |
| `values-cluster.yaml` | a shared-nothing `StarRocksCluster`: 3 frontends (FE) and 3 backends (BE), StarRocks **4.1.8** |
| `values-cluster-shared-data.yaml` | an overlay on `values-cluster.yaml` for shared-data: compute nodes (CN) with a local cache over an object-storage bucket |
| `values-cluster-shared-data-dedicated-cache.yaml` | an opt-in overlay on the shared-data overlay for compute nodes whose cache gets its own fast disk (see [Data cache disk](#data-cache-disk)) |
| `namespace.yaml`, `network-policy.yaml` | the `starrocks` namespace and the ingress policy ServiceRadar needs |

Pick one profile at first install: `run_mode` is fixed when the first FE
starts. Both are sized for nodes with a 10Gi memory limit; to resize, follow
[Memory sizing](#memory-sizing).

Both profiles put every volume on the StorageClass `local-path` (the Rancher
local-path provisioner, which k3s ships). On a cluster without that class,
install the provisioner, or name your own class at first install with
`--set starrocksFESpec.storageSpec.storageClassName=<class>` and the same
flag for `starrocksBeSpec` (shared-nothing) or `starrocksCnSpec`
(shared-data). Pass the same flags on every later upgrade: a volume's class
is part of its StatefulSet claim template, which cannot change on a running
cluster. On a running cluster, the context block in [Install](#install)
reads every volume's class from its claim templates and builds these flags
for you.

ServiceRadar's own development clusters (kube contexts `carverauto` and
`farm01`) run these same files: `carverauto` the shared-data overlay with a
Linode bucket, `farm01` shared-nothing. Where this README names those
contexts, the bucket, or lab node procedures (SSH, `/etc/sysctl.d`, `gitops/VMs/setup-new-VM.sh`), substitute
your own. The hosted (SaaS)
warehouse is provisioned by the control plane with the same memory rule; node
sysctl for it belongs with that cluster, not here.

These pins are for fresh installs and clusters that have completed the upgrade.
For an existing 3.5 cluster, follow [the staged upgrade runbook](../../docs/starrocks-upgrade.md):
3.5.21 -> 4.0.17 -> 4.1.8, compute nodes before frontends, with the leader
frontend last. A cluster already on 4.1 takes the patch roll in the same
runbook. Applying the final values to all components at once skips that
ordering. After reaching 4.1, rollback is supported only to 4.0.6 or later.

Both values files set `enable_online_optimize_table = true` in the frontend
config. StarRocks 4.1.6 made online optimize opt-in, and without it a bucket
rewrite (`ALTER TABLE ... DISTRIBUTED BY ... BUCKETS n`) blocks loads and is
cancelled by one that lands while it runs.

The CNPG JDBC catalog (`cnpg_platform`) is opt-in and off by default. FE/BE
expect the pinned PostgreSQL JDBC driver at
`file:///opt/starrocks/jdbc/postgresql.jar` (checksum in
`third_party/jdbc/postgresql.pin`). `values-cluster.yaml` has a checksummed
curl initContainer that mounts an emptyDir `jdbc` volume (chart 1.11.7
ignores extra storageVolumes; emptyDir is the extra-volume API) so FE/BE
share `file:///opt/starrocks/jdbc/postgresql.jar`. The initContainer
re-fetches the pinned jar when the checksum is missing. It uses curl, not
BusyBox wget: repo1.maven.org resolves to IPv6 first, and BusyBox wget does
not fall back to IPv4, so on a cluster without IPv6 egress every retry fails.
Nodes that cannot reach repo1.maven.org will CrashLoop the init
container; do not roll those until the jar is available in-cluster.
Demo CNPG now has an additive NetworkPolicy allowing namespace
`starrocks` on 5432. Lab FE has `cnpg_platform`, created by the chart's
catalog Job from a generated reader Secret. Helm default catalog stays
off; `values-demo.yaml` enables it. Do not let the Frontend download
Maven at catalog-create time.

The catalog connects to CNPG as `serviceradar_starrocks_reader`. Two things
converge that role, so there is nothing to grant by hand:

| Object | Granted |
| --- | --- |
| schema `platform` | `USAGE` |
| `platform.netflow_local_cidrs_catalog` | `SELECT` |
| `platform.ocsf_devices` | `SELECT (uid, uid_alt, hostname, name, ip)` |
| `platform.device_identifiers` | `SELECT (device_id, identifier_type, identifier_value)` |
| `platform.discovered_interfaces` | `SELECT (device_id, device_ip)` |
| `platform.device_interface_addresses_catalog` | `SELECT (device_id, ip)` |
| `platform.device_inventory_aliases_catalog` | `SELECT (uid, uid_alt, alias)` |
| `platform.exposure_device_catalog` | `SELECT (device_ord, device_uid, hostname, device_type, vendor_name, partition, vlan_uid, owner_name, tag_site, is_available, agent_managed)` |
| `platform.exposure_device_tags_catalog` | `SELECT (device_ord, tag_key, tag_value)` |
| `platform.device_alias_states` | `SELECT (device_id, alias_type, state, alias_value)` |
| `platform.netflow_exporter_cache` | `SELECT (device_uid, sampler_address, exporter_name)` |
| `platform.netflow_interface_cache` | `SELECT (sampler_address, if_index, if_name, if_speed_bps)` |
| `platform.ip_geo_enrichment_cache` | `SELECT (ip, country_iso2, expires_at, location, latitude, longitude)` |
| `platform.ip_threat_intel_cache` | `SELECT (ip, matched, expires_at, sources, max_severity)` |
| `platform.threat_intel_indicators` | `SELECT (indicator, expires_at)` |
| `platform.ip_threat_intel_sources_catalog` | `SELECT (ip, matched, expires_at, source)` |
| `platform.threat_intel_indicator_members_catalog` | `SELECT (ip, matched, expires_at, indicator, indicator_family, first_ip_hex, last_ip_hex, indicator_expires_at)` |

Seven of those are views, not tables. A PostgreSQL `text[]` and a `jsonb` both
reach StarRocks 3.5.21 as `UNKNOWN_TYPE`, and a query that names such a column
is refused at analysis, so CNPG flattens what the device lookups need:
`device_interface_addresses_catalog` is one row per interface address, and
`device_inventory_aliases_catalog` is one row per name the inventory knows a
device by (it exposes five named metadata keys, never the document). Core
migration `20260921130000_grant_starrocks_reader_device_identity` creates both
views and issues the grants the device lookups added -- the two views,
`device_identifiers`, `discovered_interfaces`, and `uid_alt`/`name` on
`ocsf_devices` -- guarded on the role existing, the way the create-role
migration below guards its own. Core migration
`20261022022000_create_exposure_catalog_views` does the same for the two
exposure views: `exposure_device_catalog` is one row per non-deleted device with
a non-tombstoned fleet ordinal (owner name, `site` tag and an agent-managed
flag already extracted), and `exposure_device_tags_catalog` is one row per tag
key/value of those devices. Neither exposes the assessment, package, advisory,
fleet-dictionary, agent or alert tables. Core migration
`20261026190000_create_flow_threat_catalog_views` creates the two flow threat
views for the StarRocks 4.1 JDBC catalog: `ip_threat_intel_sources_catalog`
is one row per cache IP and feed source (the unnested `sources` array), and
`threat_intel_indicator_members_catalog` is one row per cache IP and containing
indicator, joined with PostgreSQL's `<<=`, with the indicator text, family and
fixed-width hex bounds. It also grants `latitude`/`longitude` on
`ip_geo_enrichment_cache` for `near`.

Nothing else is reachable: `CatalogAllowlist` rejects any other table before
the SQL leaves core. The grants match the columns compiled subqueries read,
except `location` on `ip_geo_enrichment_cache`, `sources` on
`ip_threat_intel_cache`, `indicator` on
`threat_intel_indicator_members_catalog`, `threat_intel_indicators`, and
`device_inventory_aliases_catalog`. `indicator` is the members view's
indicator text, granted for readability and not read by SRQL. The cache
columns and `threat_intel_indicators` stay granted and unread;
`threat_intel_indicators` is also off the allowlist, because the StarRocks 4.1
JDBC catalog cannot read geography, `text[]`, or `cidr`. The aliases view stays
granted and allowlisted but SRQL no longer joins it: web-ng resolves a device's
event aliases on CNPG and passes them to SRQL as exact keys. Telemetry
hypertables and `network_credential_secrets` are never granted.

Core migration `20260918120000_create_starrocks_catalog_reader_role` creates the
role and issues the grants, but only where the migrating connection holds
`SUPERUSER` or `CREATEROLE`. On a default CNPG cluster the application user is
the database owner and holds neither, so there it skips the create with a
`NOTICE` and, because every grant is role-existence guarded, issues nothing --
deliberately, since role DDL without the privilege aborts the whole migration
run (see `20260716220000_create_cold_tier_export_role` for the same hazard and
guard).

That alone would never converge on the documented workflow: install with the
catalog off, enable it later. By the time CNPG creates the role the migration is
already recorded in `schema_migrations` and does not replay. So setting
`analytics.starrocks.catalog.enabled` also renders
`serviceradar-starrocks-catalog-reader`, a post-install/post-upgrade Job that
connects as the CNPG superuser and idempotently applies the same create and
grants. Enabling the catalog after install therefore converges on the next
`helm upgrade`, and no operator has to issue a GRANT by hand.

Login and password stay with CNPG `managed.roles`: enabling the catalog renders
the role into the cluster manifest with `login: true` and the password from the
reader Secret (`analytics.starrocks.catalog.readerPasswordSecret`, default
`serviceradar-starrocks-reader`), reconciled continuously so it survives
failover. Neither the migration nor the Job ever sets login or password.

Nobody creates that Secret by hand. The chart's secret generator mints it when
it is missing and never rotates it, and the `serviceradar-starrocks-catalog`
Job reads the same Secret to build `CREATE EXTERNAL CATALOG`, so the two sides
cannot disagree. The Job drops the catalog before creating it: a JDBC catalog
keeps the password it was created with, so `IF NOT EXISTS` could never deliver
a corrected one. A reader role whose Secret is missing has no password at all,
and the symptom is remote from the cause -- the Frontend logs
`password authentication failed for user "serviceradar_starrocks_reader"` and
every catalog-joined flow query (exporter and interface names, per-device
filters, direction) fails while plain flow queries keep working.
`catalog.secretName` (key `createSql`) remains as an override for a statement
the Job does not produce; with `secrets.autoGenerate` off, create the reader
Secret with `username` and `password` keys before enabling the catalog.

`NOLOGIN` rather than a `LOGIN` role with no password is deliberate: an empty
password is an absence of a credential, not of capability, and a `trust`/`peer`
line or a later `ALTER ROLE` reaches straight through it. Compose and developer
databases are not covered by the chart's `pg_hba`.

The Frontend's own credential is separate: the `root` account, protected by a
password that lives in one value held in three places -- the operator's
initPassword Secret, the ServiceRadar chart's
`analytics.starrocks.catalog.fePasswordSecretName` Secret, and the live
account. Both provisioning Jobs and the application (EventWriter Stream Load
and the MyXQL reader) authenticate as that same `root` account. The chart
refuses to render with StarRocks enabled and no Secret named; there is no
passwordless mode. See [Frontend root password](#frontend-root-password).

The upstream `operator.yaml` is not restricted-PSS compatible. On carverauto an
unlabeled namespace enforces `restricted:latest`, so a raw apply creates the
Deployment and then ReplicaSet `FailedCreate` with no pods:

```
unrestricted capabilities (container "manager" must set
  securityContext.capabilities.drop=["ALL"]),
seccompProfile (pod or container "manager" must set
  securityContext.seccompProfile.type to "RuntimeDefault" or "Localhost")
```

`values.yaml` sets those two fields. Do not install from the raw GitHub manifest.

## Memory sizing

StarRocks' memory defaults leave a ServiceRadar warehouse short: Stream Loads
and queries share what is left after the datacache memory tier, the
primary-key index and the lake metadata cache, and a burst of device-page
queries or a table rewrite then fails loads with `Memory of process exceed
limit`.

### The process limit: memory limit minus a fixed reserve

Set `mem_limit` in each BE or CN config to the pod's memory limit minus a
fixed **3 GiB** reserve, written as a percentage of the limit:

```text
mem_limit = (pod memory limit - 3 GiB) / pod memory limit
          = (10 GiB - 3 GiB) / 10 GiB = 70%
```

StarRocks then caps its process at 90% of what `mem_limit` resolves to (6.3
GiB here), so the memory left under the pod limit is the 3 GiB plus that 10%,
3.7 GiB. StarRocks allocates about 1.4 GB outside its memory tracker, and a
pod whose reserve is smaller than that plus a margin is killed by the kernel
before StarRocks refuses a query. Do not size `mem_limit` as a flat
percentage that ignores the limit: 90% of 10Gi leaves 1.9 GiB.

Keep it a percentage. Core derives each node's detected memory from it (see
[What core does](#what-core-does)); an absolute `mem_limit` leaves the reserve
unknown. Change the pod limit and `mem_limit` together.

`mem_limit` takes effect only from the config file on a restart.

### What core does

Core holds every BE and CN to these values at runtime, through
`information_schema.be_configs`, shortly after it starts and every two
minutes after that (a node restart puts runtime values back to the file):

| Key | Value | StarRocks default |
| --- | --- | --- |
| `datacache_mem_size` | `10%` of the node's process limit (on a BE it also caps the page cache) | `20%` |
| `update_memory_limit_percent` | `30` (primary-key index) | `60` |
| `lake_metadata_cache_limit` | shared-data CNs only: 8% of the node's process limit, rounded down to 64 MiB, between 128 MiB and 2 GiB (512 MiB at a 6.3 GiB process limit) | 2 GiB |

It writes a key only when the node's live value differs, and only when
`be_configs` reports the key `MUTABLE` on that node. StarRocks 4.1.8 can
change `update_memory_limit_percent` at runtime. Both profiles set it in the
node config for restarts and for builds before 4.1.8. Core reports a
live value that differs from the desired value and requires a restart.
The warehouse user needs `OPERATE` or `NODE` on `SYSTEM` (for
`SHOW BACKENDS` / `SHOW COMPUTE NODES`) and `UPDATE` on
`information_schema.be_configs`. The default `root` user has both. Without
these privileges, core logs a warning and carries on.

Core's cluster health (`ServiceRadar.ClusterHealth`, field `starrocks_memory`)
reports, per node: `mem_limit`, the process limit, the detected memory, the
reserve between them, and the state of each key above. It warns, and logs
once, when a reserve is below 2.5 GiB, when a key could not be written, or
when a key needs the config file. The web UI shows the same per-node report
in the StarRocks Memory Headroom panel under Settings > Cluster Status.

## Data cache disk

Shared-data only. A compute node keeps no table data of its own: its data
volume holds the data cache (plus spill and temporary files), and every read
the cache misses goes to the object store. Remote reads cost seconds where
cached ones cost milliseconds, so the cache size decides how fast queries
over recent data are once they have gone cold. The cache is filled by every
load and every compaction rewrite as well as by reads, so data that is not
read regularly ages out; a small cache turns over in hours.

### Default: nothing to set

`values-cluster-shared-data.yaml` gives each compute node a 50Gi `local-path`
data volume and leaves the cache size to StarRocks: the default
`datacache_disk_size` with `enable_datacache_disk_auto_adjust` on. StarRocks
then sizes the cache from the free space of the filesystem the volume sits
on and shrinks it as that filesystem fills, so the cache cannot fill a disk
it shares with the rest of the node. The cost is that on a busy shared disk
the cache can end up small, and different nodes can end up with different
caches. These are the claim templates every earlier version of this overlay
created, so an existing shared-data cluster upgrades without a claim change.

### Dedicated cache disk (opt-in)

When the nodes have a fast local disk (NVMe or SSD) to give the cache, layer
`values-cluster-shared-data-dedicated-cache.yaml` after the shared-data
overlay. It gives each compute node a 400Gi data volume, a fixed
`datacache_disk_size = 350G` (a little below the volume, leaving room for
spill, temporary files and the cached primary-key index) and
`enable_datacache_disk_auto_adjust = false`.

The data volume's class is one flag:

```bash
--set starrocksCnSpec.storageSpec.storageClassName=<class>
```

Without it the claim takes the cluster's default StorageClass. Name the
class whose volumes land on the dedicated disk. Do not use this overlay on a
class that carves directories out of the node's root disk: with a fixed size
and auto-adjust off, the cache can fill that disk. Pass the same choice, the
flag with the same class or no flag, on every later upgrade.

The overlay keeps logs and spill on `local-path`, because the flag above now
names the cache disk's class instead of the class every other volume uses. On
a cluster without `local-path`, also pass these two, naming the class the
rest of the cluster uses (the class the base profile's `starrocksCnSpec` flag
named), on install and on every later upgrade:

```bash
--set starrocksCnSpec.storageSpec.logStorageClassName=<class> \
--set starrocksCnSpec.storageSpec.spillStorageClassName=<class>
```

Before installing, check two things about the class:

- **Capacity per filesystem.** A local-path-style class does not enforce the
  claim size, and StarRocks clamps the cache to the filesystem's capacity, so
  each filesystem behind the class must have one full 400Gi free for every
  compute node whose cache volume lands on it. The anti-affinity in the
  profile is only preferred, so two compute nodes can share a node and its
  disk. A claim reporting Bound does not prove the space is there.
- **`volumeBindingMode: WaitForFirstConsumer`** (local-path has it), so the
  claim binds on the node the scheduler picks alongside the compute node's
  log volume, which a local class pins to one node.

A new cluster installs with the overlay directly (see [Install](#install)).

### Clusters already running a 400Gi cache volume

An earlier version of `values-cluster-shared-data.yaml` itself set a 400Gi
data volume on its own class and the fixed 350G cache. A cluster that
applied it keeps that layout by adding the dedicated-cache overlay and
passing, with the flag, the class its claims are on; re-applying then changes
nothing. Read that class from the StatefulSet's claim template:

```bash
kubectl --context "$ctx" -n starrocks get sts lab-cn \
  -o jsonpath='{.spec.volumeClaimTemplates[?(@.metadata.name=="cn-data")].spec.storageClassName}{"\n"}'
```

Without the overlay, an upgrade asks for 50Gi `local-path` claims instead and
the operator cannot apply the StatefulSet.

### Moving an existing cluster onto a dedicated cache disk

Only for a running shared-data cluster on the default layout that opts in;
a new cluster needs none of this. A data volume cannot be resized or moved
to another class in place: the StatefulSet's claim template is immutable.
Because the volume holds only cache, replace it, one compute node at a time,
and keep that apart from the cache settings in `cn.conf`, whose change rolls
the nodes on its own. Name the class explicitly here, even when it is the
cluster default, so the checks below can compare it.

The root password must already be in place: finish
[Existing installation](#existing-installation) first on a cluster whose
`root` has none, because these upgrades enable `initPassword` and a
replacement compute node logs in with the Secret when it starts.

Start by running the context block in [Install](#install), which sets the
context and `storage_flags`, the installed class of every volume, read from
the claim templates. Then set the new volume's class and size, and seven
helpers: `wait_for` waits up to five minutes for an object to exist and
fails on any lookup error other than NotFound; `pw_ok` fails unless the
root-password Secret is non-empty and logs in to the Frontend; `cn_others`
prints every CN claim template but the data one; `check_templates` fails
unless the CN data claim template has the new class and size and the other
CN claim templates are unchanged; `wait_config` waits up to five minutes
until the CN StatefulSet carries the `cn.conf` the cluster resource asks
for, returning at once if it already does; `ordinals` lists the
StatefulSet's ordinals from its replica count; `check_claim` fails unless a
compute node's data claim is Bound on the new class and size.

```bash
: "${ctx:?run the Install context block first}" "${storage_flags?run the Install context block first}"
class='<storageClassName>' size='400Gi'
k() { kubectl --context "$ctx" -n starrocks "$@"; }
wait_for() {
  for _ in $(seq 60); do
    out=$(k get "$1" --ignore-not-found -o name) || return 1
    [ -n "$out" ] && return 0
    sleep 5
  done
  echo "timed out waiting for $1" >&2; return 1
}
pw_ok() {
  pw=$(k get secret starrocks-root-password -o jsonpath='{.data.password}') && [ -n "$pw" ] \
    && printf '%s' "$pw" | base64 -d | k exec -i lab-fe-0 -- sh -c \
      'read -r p; MYSQL_PWD="$p" exec mysql -h 127.0.0.1 -P 9030 -u root -e "SELECT 1"' >/dev/null \
    || { echo "the root-password Secret is missing or does not log in" >&2; return 1; }
}
cn_tpl() {
  k get sts lab-cn -o jsonpath='{range .spec.volumeClaimTemplates[*]}{.metadata.name} {.spec.storageClassName} {.spec.resources.requests.storage}{"\n"}{end}'
}
cn_others() {
  tpl=$(cn_tpl) && [ -n "$tpl" ] && echo "$tpl" | grep -v '^cn-data '
}
check_templates() {
  tpl=$(cn_tpl) || return 1
  echo "$tpl"
  echo "$tpl" | grep -qx "cn-data $class $size" \
    && [ "$(echo "$tpl" | grep -v '^cn-data ')" = "$others" ]
}
wait_config() {
  for _ in $(seq 60); do
    want=$(k get starrockscluster lab -o jsonpath='{.spec.starRocksCnSpec.annotations.app\.starrocks\.io/cn-config-hash}') || return 1
    got=$(k get sts lab-cn -o jsonpath='{.spec.template.metadata.annotations.app\.starrocks\.io/cn-config-hash}') || return 1
    [ -n "$want" ] && [ "$want" = "$got" ] && return 0
    sleep 5
  done
  echo "timed out waiting for lab-cn to take the new cn.conf" >&2; return 1
}
ordinals() {
  r=$(k get sts lab-cn -o jsonpath='{.spec.replicas}') && [ "$r" -gt 0 ] && seq 0 $((r - 1))
}
check_claim() {
  got=$(k get pvc "cn-data-lab-cn-$1" \
    -o jsonpath='{.status.phase} {.spec.storageClassName} {.status.capacity.storage}') || return 1
  echo "cn-data-lab-cn-$1: $got"
  [ "$got" = "Bound $class $size" ]
}
```

Before replacing anything, confirm on every node a compute node can run on
that the class provisions there: each compute node keeps its log volume,
whose node affinity pins it to its current node, so a cache volume the class
can only create elsewhere leaves the replacement Pending. The capacity and
binding-mode checks above apply too.

1. Upgrade with the new data volume and `cn.conf` unchanged: the shared-data
   values plus the dedicated overlay's storage settings as flags, not the
   overlay itself. Then delete the CN StatefulSet without its pods so the
   operator recreates it, and stop unless its claim templates are the
   intended ones. The block first checks the root password and records the
   other CN claim templates, which `storage_flags` keeps as installed:

   ```bash
   pw_ok && others=$(cn_others) \
     && helm upgrade starrocks-lab starrocks/starrocks \
     --kube-context "$ctx" --namespace starrocks --version 1.11.7 \
     -f k8s/starrocks/values-cluster.yaml \
     -f k8s/starrocks/values-cluster-shared-data.yaml \
     $storage_flags \
     --set starrocksCnSpec.storageSpec.storageClassName="$class" \
     --set starrocksCnSpec.storageSpec.storageSize="$size" \
     && k delete sts lab-cn --cascade=orphan \
     && wait_for sts/lab-cn && check_templates \
     || { echo "a check or the upgrade failed, or the claim templates are not as intended; stop here" >&2; false; }
   ```

2. Replace the compute nodes one at a time. For each ordinal, mark its old
   data claim for deletion (PVC protection keeps it until the pod stops) and
   then delete the pod, so the replacement gets a fresh claim from the new
   template. The loop stops at the first failure, before touching the next
   ordinal:

   ```bash
   (
     set -e
     pw_ok
     ords=$(ordinals)
     for i in $ords; do
       k delete pvc --wait=false "cn-data-lab-cn-$i"
       k delete pod "lab-cn-$i"
       wait_for "pod/lab-cn-$i"
       k wait --for=condition=Ready "pod/lab-cn-$i" --timeout=15m
       check_claim "$i"
     done
   )
   ```

   The new caches start empty and refill from the object store.

3. Upgrade with the dedicated-cache overlay and the same class. The claim
   templates are already what it renders, so only `cn.conf` changes, and the
   nodes roll once more. The block waits for the operator to put the new
   `cn.conf` on the StatefulSet before it waits for the roll, so it cannot
   report the old, already-ready revision, and it can be run again after a
   timeout:

   ```bash
   pw_ok \
     && helm upgrade starrocks-lab starrocks/starrocks \
     --kube-context "$ctx" --namespace starrocks --version 1.11.7 \
     -f k8s/starrocks/values-cluster.yaml \
     -f k8s/starrocks/values-cluster-shared-data.yaml \
     -f k8s/starrocks/values-cluster-shared-data-dedicated-cache.yaml \
     $storage_flags \
     --set starrocksCnSpec.storageSpec.storageClassName="$class" \
     && wait_config \
     && k rollout status sts/lab-cn --timeout=60m \
     || { echo "upgrade or rollout failed; stop here" >&2; false; }
   ```

Then check that every compute node's claim is Bound on the new class and
size:

```bash
(ords=$(ordinals) || exit 1; for i in $ords; do check_claim "$i" || exit 1; done) \
  && echo "all claims replaced"
```

and that the cache uses it:

```sql
SELECT BE_ID, DISK_QUOTA_BYTES, DISK_USED_BYTES, DIR_SPACES
FROM information_schema.be_datacache_metrics;
```

Every compute node should report the configured quota. From now on, pass
the dedicated-cache overlay and the flag on every upgrade (see
[Install](#install)).

## Install

Pass `--context` / `--kube-context` explicitly; do not assume the current
context. The release is named `starrocks-lab`, and the `nameOverride: lab` in
`values-cluster.yaml` names the pods `lab-fe-*`, `lab-be-*` and `lab-cn-*`; the
commands below use those names. Keep them on a running cluster: renaming the
release or the override replaces the StatefulSets and their volumes.

CRDs are cluster-scoped and applied once per cluster, from the same operator
tag as the chart. The operator chart does not ship them.

**This block is for a cluster that does not exist yet, or one that already has
a root password.** `values-cluster.yaml` enables `initPassword`, which makes
every FE, BE and CN pod log in as root with the password Secret when it
starts. Upgrading a Frontend that still has NO password with it leaves every
restarted pod unable to rejoin. An existing passwordless installation follows
[Existing installation](#existing-installation) instead, in that order.

Before installing, for each cluster: label the ServiceRadar namespace (see
[Network policy](#network-policy)) and create the root-password Secret in
`starrocks` and its twin in the ServiceRadar namespace
([Fresh install](#fresh-install), steps 1 and 2). The FE, BE and CN pods do not
start until the Secret exists.

Choose the cluster values once and pass them to every upgrade of
`starrocks-lab`, here and in [Existing installation](#existing-installation).
A shared-nothing cluster passes `values-cluster.yaml` alone; adding the
shared-data overlay to it would request a run-mode change. A shared-data
cluster adds the shared-data overlay; its bucket and credentials are set on
the ServiceRadar release (`analytics.starrocks.profile: sharedData` and
`analytics.starrocks.sharedData.*`), not here. A shared-data cluster whose
compute nodes have a dedicated cache disk also adds the dedicated-cache
overlay and its class flag ([Data cache disk](#data-cache-disk)), including
a cluster already running a 400Gi cache volume from an earlier version of the
shared-data overlay.

A shared-data cluster whose CN data claims match neither layout, for example
one installed with its own class or size, keeps its installed values. Export
them fresh immediately before each rollout that uses them, never from an
earlier rollout; for the root-password change in
[Existing installation](#existing-installation), that is before the password
changes. The export writes a temporary file and sets
`cluster_values` only when `helm get values` succeeded and wrote something,
so a failed export leaves `cluster_values` unset and the upgrades refuse to
run instead of dropping the shared-data settings.

Set the context; the block then reads the installed class of every FE, BE
and CN volume from the StatefulSets' claim templates into `storage_flags`,
which every block below passes so that no upgrade asks to move a volume. It
fails, leaving `storage_flags` unset, on a claim template it does not know or
one without a class (other than a CN data volume on the cluster default). On
a cluster not installed yet it reads nothing and `storage_flags` is empty, so
the files' `local-path` applies; on a cluster without `local-path`, set
`storage_flags` afterwards to the class flags at the top of this README.
Then run exactly one of the four blocks after it.

```bash
ctx='<your-kube-context>'
unset storage_flags
tpl=$(for s in fe be cn; do
        kubectl --context "$ctx" -n starrocks get sts "lab-$s" --ignore-not-found \
          -o jsonpath='{range .spec.volumeClaimTemplates[*]}{.metadata.name} {.spec.storageClassName}{"\n"}{end}' || exit 1
      done) \
  && flags=$(printf '%s\n' "$tpl" | awk '
       BEGIN {
         k["fe-meta"] = "starrocksFESpec.storageSpec.storageClassName"
         k["fe-log"] = "starrocksFESpec.storageSpec.logStorageClassName"
         k["be-data"] = "starrocksBeSpec.storageSpec.storageClassName"
         k["be-log"] = "starrocksBeSpec.storageSpec.logStorageClassName"
         k["be-spill"] = "starrocksBeSpec.storageSpec.spillStorageClassName"
         k["cn-data"] = "starrocksCnSpec.storageSpec.storageClassName"
         k["cn-log"] = "starrocksCnSpec.storageSpec.logStorageClassName"
         k["cn-spill"] = "starrocksCnSpec.storageSpec.spillStorageClassName"
       }
       NF == 0 { next }
       !($1 in k) || ($2 == "" && $1 != "cn-data") { print "cannot carry claim template " $1 > "/dev/stderr"; bad = 1; next }
       $2 != "" { printf "--set %s=%s ", k[$1], $2 }
       END { exit bad }') \
  && storage_flags=$flags \
  || echo "cannot read the installed storage classes; storage_flags is unset" >&2
```

Shared-nothing:

```bash
cluster_values="-f k8s/starrocks/values-cluster.yaml ${storage_flags?run the context block first}"
```

Shared-data with the default, auto-sized cache:

```bash
cluster_values="-f k8s/starrocks/values-cluster.yaml -f k8s/starrocks/values-cluster-shared-data.yaml ${storage_flags?run the context block first}"
```

Shared-data with a dedicated cache disk. Set `cache_class` to the disk's
StorageClass; for a cluster already running the 400Gi layout, read it from the
claim template as in
[Clusters already running a 400Gi cache volume](#clusters-already-running-a-400gi-cache-volume).
To use the cluster's default class instead, leave out the `--set` part, and
leave it out on every later upgrade too (`storage_flags` keeps the installed
class of every other volume):

```bash
cache_class='<cache-disk-storage-class>'
cluster_values="-f k8s/starrocks/values-cluster.yaml -f k8s/starrocks/values-cluster-shared-data.yaml -f k8s/starrocks/values-cluster-shared-data-dedicated-cache.yaml ${storage_flags?run the context block first} --set starrocksCnSpec.storageSpec.storageClassName=${cache_class:?set cache_class first}"
```

Shared-data whose CN data claims match neither layout:

```bash
unset cluster_values
rm -f installed-values.yaml installed-values.yaml.tmp
helm get values starrocks-lab --kube-context "$ctx" -n starrocks -o yaml > installed-values.yaml.tmp \
  && [ -s installed-values.yaml.tmp ] \
  && mv installed-values.yaml.tmp installed-values.yaml \
  && cluster_values="-f k8s/starrocks/values-cluster.yaml -f installed-values.yaml" \
  || echo "export failed; cluster_values is unset" >&2
```

```bash
helm repo add starrocks https://starrocks.github.io/starrocks-kubernetes-operator
helm repo update starrocks

kubectl --context "$ctx" apply -f \
  https://raw.githubusercontent.com/StarRocks/starrocks-kubernetes-operator/v1.11.7/deploy/starrocks.com_starrocksclusters.yaml
kubectl --context "$ctx" apply -f k8s/starrocks/namespace.yaml
kubectl --context "$ctx" apply -f k8s/starrocks/network-policy.yaml
kubectl --context "$ctx" -n starrocks get secret starrocks-root-password >/dev/null
helm upgrade --install kube-starrocks-operator starrocks/operator \
  --kube-context "$ctx" --namespace starrocks --version 1.11.7 \
  -f k8s/starrocks/values.yaml
helm upgrade --install starrocks-lab starrocks/starrocks \
  --kube-context "$ctx" --namespace starrocks --version 1.11.7 \
  ${cluster_values:?set cluster_values first}
```

ServiceRadar's development clusters run the same commands in a loop:
farm01 is shared-nothing, and carverauto is shared-data with a dedicated
cache disk, whose class the loop reads from the live claim template.

```bash
for ctx in carverauto farm01; do
  kubectl --context "$ctx" apply -f \
    https://raw.githubusercontent.com/StarRocks/starrocks-kubernetes-operator/v1.11.7/deploy/starrocks.com_starrocksclusters.yaml
  kubectl --context "$ctx" apply -f k8s/starrocks/namespace.yaml
  kubectl --context "$ctx" apply -f k8s/starrocks/network-policy.yaml
  kubectl --context "$ctx" -n starrocks get secret starrocks-root-password >/dev/null
  helm upgrade --install kube-starrocks-operator starrocks/operator \
    --kube-context "$ctx" \
    --namespace starrocks \
    --version 1.11.7 \
    -f k8s/starrocks/values.yaml
  helm_files="-f k8s/starrocks/values-cluster.yaml"
  if [ "$ctx" = carverauto ]; then
    cache_class=$(kubectl --context "$ctx" -n starrocks get sts lab-cn \
      -o jsonpath='{.spec.volumeClaimTemplates[?(@.metadata.name=="cn-data")].spec.storageClassName}') \
      && [ -n "$cache_class" ] \
      || { echo "$ctx: cannot read the CN data claim class; stopping" >&2; break; }
    helm_files="$helm_files -f k8s/starrocks/values-cluster-shared-data.yaml"
    helm_files="$helm_files -f k8s/starrocks/values-cluster-shared-data-dedicated-cache.yaml"
    helm_files="$helm_files --set starrocksCnSpec.storageSpec.storageClassName=$cache_class"
  fi
  helm upgrade --install starrocks-lab starrocks/starrocks \
    --kube-context "$ctx" \
    --namespace starrocks \
    --version 1.11.7 \
    $helm_files
done
```

`run_mode` is fixed at first FE start. Switching carverauto from shared-nothing
to shared-data requires uninstalling `starrocks-lab` and deleting FE/BE PVCs
before the overlay install. Warehouse rows are rebuilt from JetStream/EventWriter;
do not point this overlay at the CNPG Barman bucket.

If the operator was already created with `kubectl apply -f .../operator.yaml`,
the first Helm install has to steal server-side field ownership from kubectl
as well as the Helm release annotations:

```bash
helm upgrade --install kube-starrocks-operator starrocks/operator \
  --kube-context "$ctx" \
  --namespace starrocks \
  --version 1.11.7 \
  -f k8s/starrocks/values.yaml \
  --take-ownership --force-conflicts --server-side=true
```

## Frontend root password

The chart `starrocks/starrocks` creates the Frontend's `root` account with no
password unless `initPassword` is enabled, and a passwordless `root` is
administrative access to the whole warehouse for anything that reaches port
9030. `values-cluster.yaml` therefore enables it, reading the password from a
Secret the chart does not create:

```yaml
initPassword:
  enabled: true
  isInstall: true
  passwordSecret: starrocks-root-password   # namespace starrocks, key `password`
```

One value, held in three places that must stay byte-identical:

| Where | What | Read by |
| --- | --- | --- |
| Secret `starrocks-root-password` in `starrocks` | key `password` | the operator: injected as `MYSQL_PWD` into every FE, BE and CN pod; the chart's init Job |
| Secret named by `analytics.starrocks.catalog.fePasswordSecretName` in the ServiceRadar namespace (for example `serviceradar-starrocks-fe`) | key `fePasswordSecretKey`, default `password` | core, web-ng, the catalog and storage-volume Jobs |
| the live `root` account | its password | the Frontend |

The operator's `MYSQL_PWD` is not decoration. The FE, BE and CN start-up
scripts use it to log in as `root` and register with the leader FE every time
a pod starts. If the Secret and the live password differ -- including a Secret
that holds a password while the account still has none -- a restarted FE, BE or
CN cannot rejoin, and the cluster degrades one pod restart at a time. The same
holds on the ServiceRadar side: a password sent to an account that has none is
refused just like a wrong one.

Two rules follow. Never change one of the three without the other two, in the
order below. And never write the value with a trailing newline: create the
Secrets with `--from-file` from a file written by `tr -d '\n'`, as below, not
from `echo` output or an editor.

The ServiceRadar chart fails to render when `analytics.starrocks.enabled` is
true and `analytics.starrocks.catalog.fePasswordSecretName` is empty. There is
no setting that turns that off, deliberately.

### Fresh install

Set `ctx` first, with the context block in [Install](#install); every command
below passes it.

1. Generate the password into a local file only you can read. It never goes on
   a command line, into shell history, or into a values file:

   ```bash
   ( umask 077; openssl rand -hex 32 | tr -d '\n' > starrocks-root-password )
   ls -l starrocks-root-password   # -rw------- ; 64 bytes
   ```

2. Create both Secrets from that one file, then prove they match it without
   printing the value:

   ```bash
   kubectl --context "$ctx" -n starrocks create secret generic starrocks-root-password \
     --from-file=password=starrocks-root-password
   kubectl --context "$ctx" -n <serviceradar-namespace> create secret generic serviceradar-starrocks-fe \
     --from-file=password=starrocks-root-password

   sha256sum < starrocks-root-password
   kubectl --context "$ctx" -n starrocks get secret starrocks-root-password \
     -o jsonpath='{.data.password}' | base64 -d | sha256sum
   kubectl --context "$ctx" -n <serviceradar-namespace> get secret serviceradar-starrocks-fe \
     -o jsonpath='{.data.password}' | base64 -d | sha256sum
   ```

   All three digests must be the same. If the Secrets come from a secret
   manager rather than `kubectl create`, they must still hold exactly these
   bytes.

3. Install the operator and the cluster as in [Install](#install). A first
   `helm install` of `starrocks-lab` renders the one-shot Job `lab-initpwd`,
   which sets the password once the leader FE answers:

   ```bash
   kubectl --context "$ctx" -n starrocks logs job/lab-initpwd   # "Successfully modified password"
   ```

   `isInstall: true` only has effect on a first `helm install`. A renderer that
   reports every run as an install -- `helm template | kubectl apply`, Argo CD
   -- must pass `initPassword.isInstall=false` after the first install.

4. Set `analytics.starrocks.catalog.fePasswordSecretName:
   serviceradar-starrocks-fe` in the ServiceRadar values and install
   ServiceRadar. Then delete the local file, or move it into your password
   store.

### Existing installation

For a cluster that has been running with a passwordless `root`. The order is
the point: every step that changes one of the three places is followed at once
by the steps that bring the other two into line. Between steps 4 and 6
ServiceRadar cannot authenticate; failed Stream Loads are logged as
`StarRocks warehouse load failed; batch quarantined for replay` and replayed
after step 6, and warehouse-backed reads fail until then. Run steps 4, 5 and 6
back to back.

Placeholders: `<serviceradar-namespace>` is the ServiceRadar release's
namespace; the FE pods are `lab-fe-0..2` and the release `starrocks-lab`, as
installed from this directory.

Before step 1, run the context block in [Install](#install) once, in the shell
you will use for every step. Every command below passes that `ctx`, so the
Secrets, the password change and the upgrade all reach the same cluster.

1. **Generate the password into a local file** (mode 600, no trailing newline):

   ```bash
   ( umask 077; openssl rand -hex 32 | tr -d '\n' > starrocks-root-password )
   ls -l starrocks-root-password
   ```

2. **Create both Secrets from that file**, and compare the digests, exactly as
   in [Fresh install](#fresh-install) step 2. Creating them changes nothing
   yet: nothing reads either Secret until steps 5 and 6.

3. **Make the ServiceRadar release name the Secret, and check what will
   actually be deployed.** Set
   `analytics.starrocks.catalog.fePasswordSecretName: serviceradar-starrocks-fe`
   in the values or overlay the release is deployed from. Do not let it roll
   yet (step 6): if the release syncs automatically, pause that first. A
   GitOps-managed release must deploy to the cluster `ctx` names; check its
   destination before going on.

   Verify the RENDERED Deployment, not the values file and not a GitOps
   Application spec. Parameter overrides are applied after the values files and
   silently win: for Argo CD that includes `spec.source.helm.parameters` and a
   `.argocd-source-<app>.yaml` file inside the chart directory, which Argo CD
   reads from the chart source. Render the way the deployer does:

   ```bash
   # Helm CLI release: the same chart, values files and --set flags as the release.
   helm template serviceradar ./helm/serviceradar -n <serviceradar-namespace> \
     -f <values files the release uses> \
     | grep -A4 'name: SERVICERADAR_STARROCKS_PASSWORD'

   # Argo CD: the desired manifests Argo CD itself rendered.
   argocd app manifests <app> \
     | grep -A4 'name: SERVICERADAR_STARROCKS_PASSWORD'
   ```

   Expect two matches (serviceradar-core and serviceradar-web-ng), each with
   `secretKeyRef` name `serviceradar-starrocks-fe`. No match, or a render that
   fails with `fePasswordSecretName is required`, means the value is not
   reaching the chart.

   Finally, prepare the cluster values for step 5 now, while the old login
   still works: run exactly one selection block from [Install](#install),
   in the same shell, without running the context block again. For a shared-data cluster whose CN data claims match
   neither layout, run the export now rather than reusing an earlier
   `installed-values.yaml`. Do not go on to step 4 unless this prints them:

   ```bash
   echo "${cluster_values:?set cluster_values first}"
   ```

4. **Set the Frontend password by SQL, fed on stdin.** `printf` is a shell
   builtin, so the value appears in no process argument list. `env -u
   MYSQL_PWD` guarantees a passwordless login even if a pod already has
   `MYSQL_PWD` injected. Run it against the leader FE:

   ```bash
   kubectl --context "$ctx" -n starrocks exec lab-fe-0 -- env -u MYSQL_PWD \
     mysql -h 127.0.0.1 -P 9030 -u root -e 'SHOW FRONTENDS\G' \
     | grep -E '^ *(Name|Role):'          # pick the pod whose Role is LEADER

   printf "SET PASSWORD = PASSWORD('%s');\n" "$(cat starrocks-root-password)" \
     | kubectl --context "$ctx" -n starrocks exec -i <leader-fe-pod> -- env -u MYSQL_PWD \
         mysql -h 127.0.0.1 -P 9030 -u root
   ```

   Confirm at once that the old login is gone and the new one works:

   ```bash
   kubectl --context "$ctx" -n starrocks exec lab-fe-0 -- env -u MYSQL_PWD \
     mysql -h 127.0.0.1 -P 9030 -u root -e 'SELECT 1'
   # expect: ERROR 1045 (28000): Access denied for user 'root' ...
   kubectl --context "$ctx" -n starrocks exec -i lab-fe-0 -- sh -c \
     'read -r p; MYSQL_PWD="$p" exec mysql -h 127.0.0.1 -P 9030 -u root -e "SELECT 1"' \
     < starrocks-root-password
   # expect: 1
   ```

   From here until step 5 finishes, a StarRocks pod that restarts cannot
   rejoin, because it still starts without `MYSQL_PWD`. Go straight on.

5. **Upgrade the cluster release with initPassword enabled and `isInstall`
   false.** Pass the cluster values prepared at the end of step 3: the base
   file alone for shared-nothing; the base plus the shared-data overlay, and
   the dedicated-cache overlay with its class flag where the compute nodes
   have one, for shared-data; or the base plus its installed values, exported
   in step 3, for a shared-data cluster whose CN data claims match neither
   layout. Moving onto a dedicated cache disk
   ([Data cache disk](#data-cache-disk)) is a separate change; do it after
   this step, not with it.

   ```bash
   helm upgrade starrocks-lab starrocks/starrocks \
     --kube-context "$ctx" --namespace starrocks --version 1.11.7 \
     ${cluster_values:?set cluster_values first} \
     --set initPassword.enabled=true --set initPassword.isInstall=false
   ```

   This adds `MYSQL_PWD` to the FE, BE and CN specs, so the operator rolls
   every StarRocks pod; each one now registers with the password. Confirm the
   wiring and wait for the roll:

   ```bash
   kubectl --context "$ctx" -n starrocks get sts lab-fe \
     -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="MYSQL_PWD")].valueFrom.secretKeyRef.name}{"\n"}'
   # expect: starrocks-root-password   (same for lab-be, or lab-cn on shared-data)
   kubectl --context "$ctx" -n starrocks get pods -w
   ```

6. **Roll ServiceRadar** with the change from step 3: `helm upgrade
   --kube-context "$ctx"` with the release's chart and values, or resume the
   sync of the GitOps application whose destination you checked in step 3. It depends only on step 4, so it need not wait for the
   StarRocks roll to finish. Then check the LIVE Deployments:

   ```bash
   for d in serviceradar-core serviceradar-web-ng; do
     kubectl --context "$ctx" -n <serviceradar-namespace> get deploy "$d" \
       -o jsonpath='{.metadata.name}{" "}{.spec.template.spec.containers[0].env[?(@.name=="SERVICERADAR_STARROCKS_PASSWORD")].valueFrom.secretKeyRef.name}{"\n"}'
   done
   kubectl --context "$ctx" -n <serviceradar-namespace> rollout status deploy/serviceradar-core
   kubectl --context "$ctx" -n <serviceradar-namespace> rollout status deploy/serviceradar-web-ng
   ```

   Each line must end in `serviceradar-starrocks-fe`.

7. **Verify, against the state after both rolls finished.** Each check has a
   failure answer; read what it printed.

   ```bash
   # Passwordless login is refused (on every FE, not just one).
   for i in 0 1 2; do
     kubectl --context "$ctx" -n starrocks exec lab-fe-$i -- env -u MYSQL_PWD \
       mysql -h 127.0.0.1 -P 9030 -u root -e 'SELECT 1' 2>&1 | head -1
   done
   # expect three times: ERROR 1045 (28000) ...  -- a "1" means it still logs in

   # The cluster re-formed with the password (the pods' own MYSQL_PWD).
   kubectl --context "$ctx" -n starrocks exec lab-fe-0 -- mysql -h 127.0.0.1 -P 9030 -u root \
     -e 'SHOW FRONTENDS\G SHOW BACKENDS\G SHOW COMPUTE NODES\G' | grep -c 'Alive: true'
   # expect: FE replicas + BE (or CN) replicas

   # The application has no authentication errors since its rollout finished.
   # Pick --since so the window starts AFTER step 6 completed.
   for app in serviceradar-core serviceradar-web-ng; do
     kubectl --context "$ctx" -n <serviceradar-namespace> logs -l app=$app --since=10m --prefix \
       | grep -ciE 'access denied|1045|StarRocks warehouse load failed'
   done
   # expect: 0 and 0 -- on anything else, print the lines (drop -c) and read them

   # Rows are still landing: run twice a few minutes apart; the value must
   # advance and be later than the step 6 rollout.
   kubectl --context "$ctx" -n starrocks exec lab-fe-0 -- mysql -h 127.0.0.1 -P 9030 -u root \
     -e 'SELECT MAX(`timestamp`) FROM serviceradar.timeseries_metrics; SELECT MAX(`time`) FROM serviceradar.ocsf_network_activity'
   ```

   Then delete the local password file or move it into your password store.

### Rollback

The three places move back together, in the same order. If ServiceRadar or the
cluster misbehaves after the change, the usual fix is to bring the lagging
place into line (a Secret with the wrong bytes, a render that lost the
parameter), not to remove the password. If you must return to a passwordless
Frontend -- which reopens the hole -- clear the password and roll the cluster
release back together, then roll ServiceRadar back to its previous revision
(the current chart refuses to render a passwordless Frontend):

```bash
# 1. Clear the password. The first stdin line is the current password, read
#    into MYSQL_PWD inside the pod; the rest of stdin is the SQL.
{ cat starrocks-root-password; printf '\n%s\n' "SET PASSWORD = PASSWORD('');"; } \
  | kubectl --context "$ctx" -n starrocks exec -i lab-fe-0 -- sh -c \
      'read -r p; MYSQL_PWD="$p" exec mysql -h 127.0.0.1 -P 9030 -u root'
# 2. Roll the cluster release back to before step 5 (removes MYSQL_PWD; the
#    operator rolls every StarRocks pod).
helm --kube-context "$ctx" -n starrocks history starrocks-lab
helm --kube-context "$ctx" -n starrocks rollback starrocks-lab <revision-before-step-5>
# 3. Roll ServiceRadar back to before step 6.
helm --kube-context "$ctx" -n <serviceradar-namespace> rollback serviceradar <revision-before-step-6>
```

Until step 2 has rolled every pod, a StarRocks pod that restarts carries a
`MYSQL_PWD` the account no longer has and cannot rejoin; run 1 and 2 back to
back. A GitOps-managed release is rolled back by reverting the change in its
source, with the same ordering.

### Changing the password later

Same lockstep: write the new value to a file (step 1), set it by SQL logging
in with the OLD one, update BOTH Secrets from the new file (`kubectl create
secret ... --dry-run=client -o yaml | kubectl apply -f -`), then restart the
StarRocks pods (`kubectl --context "$ctx" -n starrocks rollout restart sts/lab-fe sts/lab-be`,
or `sts/lab-cn`) and ServiceRadar. A Secret change reaches a running pod's
`MYSQL_PWD` only when the pod restarts, so a pod that restarts on its own
before the Secret is updated cannot rejoin.

## Network policy

`network-policy.yaml` fences ingress to the `starrocks` namespace. It selects
every pod there, so everything not admitted is dropped:

- any traffic between pods inside `starrocks` (FE, BE, CN, the operator, the
  init Job), on any port;
- from a namespace labelled `serviceradar.carverauto.dev/starrocks-client:
  "true"`, TCP 9030 (FE MySQL protocol), 8030 (FE HTTP, the Stream Load entry
  point) and 8040 (BE/CN HTTP: Stream Load redirects the client to a backend's
  own address on this port, so without it every EventWriter write fails while
  reads keep working).

Label the ServiceRadar namespace FIRST. Applying the policy before the label
cuts the application off the warehouse, and the symptom is connection
timeouts, not an authentication error:

```bash
kubectl label namespace <serviceradar-namespace> \
  serviceradar.carverauto.dev/starrocks-client=true
kubectl apply -f k8s/starrocks/network-policy.yaml
```

The ports are the ones `values-cluster.yaml` sets (`query_port`, `http_port`,
`webserver_port`); change both files together. Anything else that must reach
the warehouse -- a Prometheus scraping FE `:8030/metrics` or BE `:8040/metrics`
from its own namespace, say -- needs the label on its namespace too, which also
grants it 9030. Egress is not restricted: the FE and BE reach CNPG for the JDBC
catalog, and CN reaches object storage on shared-data. Kubelet probes come from
the node, which most CNIs admit regardless of NetworkPolicy; after applying,
confirm the StarRocks pods stay Ready on yours.

On both clusters (`carverauto` and `farm01`) the `buildbuddy` namespace carries
the label too, for the `SrqlParity` BuildBuddy action (`//buildbuddy.yaml`),
which runs the SRQL parity harness against the warehouse of whichever cluster
runs it. Both clusters run
BuildBuddy executors in the same `workflows` pool, so a dispatch can land on
either, and `lab-fe-service.starrocks.svc` resolves to that cluster's own
warehouse; the CNPG fixture is reached from both (on farm01 through the
selectorless `srql-fixtures/srql-fixture-rw` Service). Both warehouses must be
provisioned identically for parity, with the same user, password and grants
described below. The action prints the runner and the FE addresses it can reach
before the test, which says which
cluster ran it. It logs in as `srql_parity` and works only in the database
`srql_parity_ci`, which it empties before and after each run. StarRocks grants a
creator nothing on what it creates, and the grant that
would cover `srql_parity_*` databases covers every database, so the user may not
create databases; an administrator creates this one once on each cluster:

```sql
CREATE DATABASE IF NOT EXISTS srql_parity_ci;
GRANT ALL ON DATABASE srql_parity_ci TO USER 'srql_parity'@'%';
GRANT ALL ON ALL TABLES IN DATABASE srql_parity_ci TO USER 'srql_parity'@'%';
GRANT ALL ON ALL MATERIALIZED VIEWS IN DATABASE srql_parity_ci TO USER 'srql_parity'@'%';
```

The password lives in the BuildBuddy secret `SRQL_PARITY_STARROCKS_PASSWORD`,
with a recovery copy in the Secret `starrocks/srql-parity-starrocks` on each
cluster, and nowhere in this repository. If a dispatch lands on an unprovisioned
cluster, missing warehouse reachability (including the namespace label) causes
StarRocks connect timeouts. Check provisioning on the cluster named by the
runner diagnostics. The label admits every BuildBuddy executor to ports
9030/8030/8040; the password is what gates the warehouse, as it does for every
other admitted namespace.

## Verify

```bash
for ctx in carverauto farm01; do
  echo "== $ctx =="
  kubectl --context "$ctx" -n starrocks get deploy,pods
  kubectl --context "$ctx" -n starrocks rollout status deploy/kube-starrocks-operator
done
```

Expect `kube-starrocks-operator` `1/1 Running`. Shared-nothing (farm01):
`lab-fe-0..2`, `lab-be-0..2` Ready. Shared-data (carverauto overlay):
`lab-fe-0..2`, `lab-cn-0..2` Ready. An empty operator pod list with a
Deployment present is the restricted-PSS failure above; check ReplicaSet events.

```bash
kubectl --context "$ctx" -n starrocks get svc lab-fe-service
# in-cluster: mysql -h lab-fe-service.starrocks.svc -P 9030 -uroot -p
# (inside an FE/BE/CN pod MYSQL_PWD is already set; `env -u MYSQL_PWD` to test
# that a passwordless login is refused)
```

## Schema

Nothing here is applied by hand. When `analytics.starrocks.enabled` is true,
core creates and upgrades the warehouse schema at startup
(`ServiceRadar.Analytics.StarRocks.SchemaMigrator`), on every Helm install,
Helm upgrade and Compose `up`:

- It waits for a live backend or compute node, then applies each file under
  `elixir/serviceradar_core/priv/starrocks/` whose version is not yet recorded
  in `<database>.schema_migrations`, in order.
- The files pin the database `serviceradar` and `replication_num` 3. The
  migrator retargets them to `analytics.starrocks.database`, and lowers
  replication to the number of live backends on a shared-nothing warehouse
  with fewer than three.
- Replicas that start together are serialised by a PostgreSQL advisory lock.
- A warehouse created before the ledger existed is adopted: CREATEs are
  `IF NOT EXISTS`, the rollup rebuild drops before it creates, and an
  `ADD COLUMN` whose column already exists is skipped.
- A failure is logged as `StarRocks schema not migrated, retrying in ...` and
  retried with backoff; the failed version is not recorded, so the next
  attempt resumes at it.

To see what a warehouse has:

```sql
SELECT version, name, applied_at FROM serviceradar.schema_migrations ORDER BY version;
```

A warehouse created before daily partitioning is rebuilt by core itself.
StarRocks cannot add partitioning or change a primary key with `ALTER`, so at
startup core copies each unpartitioned table onto a partitioned one beside it,
swaps the two, and drops the old one, while the warehouse keeps serving and
taking writes. Nothing is run by hand. Migration `0017`, which creates the
day-partitioned hourly rollups, waits for the rebuild; earlier migrations do
not. Every table is copied before any old table is dropped, so peak storage is
about twice the in-retention warehouse. A failure is logged as
`StarRocks partition rebuild of <table> failed` and retried on the migrator's
backoff, continuing from the hours already copied; retention logs
`is not range partitioned` for a table until its rebuild completes. A fresh
warehouse is partitioned from `0001` and is not affected.

`0019` creates `mtr_traces` and `mtr_hops`, with the column names of the CNPG
tables of the same name, partitioned by day from the start, so the rebuild
never touches them. MTR is not shadowed: while `analytics.starrocks.enabled`
is true, EventWriter writes MTR traces and hops to these two tables only, and
a failed load is redelivered from JetStream rather than written to CNPG. Their
retention is `analytics.starrocks.retentionDays.mtr` (default 365), applied to
both tables.

`0020` deletes the extra Trivy rows in `events`, keeping each report id's latest
row. A Trivy report's event used to keep its id across rescans while its time
moved forward, so the `(id, time)` key kept every rescan; `0020` clears what
accumulated. EventWriter no longer rewrites Trivy events: it appends one event
per change of a report's promoted state, each with its own id (see
`ServiceRadar.EventWriter.Processors.TrivyReports`). Only
`log_provider = 'trivy'` rows are touched, and a rerun is a no-op.

`0021` creates `otel_metrics` and `otel_metric_points`, with the column names
of the CNPG tables of the same name, partitioned by day from the start. Each
table's key is `(id, timestamp)`, where `id` is derived from the rest of the
CNPG primary key, so a redelivered message upserts the rows it already loaded.
OTel metrics are not shadowed: while `analytics.starrocks.enabled` is true,
EventWriter writes samples and points to these two tables only, and a failed
load is redelivered from JetStream rather than written to CNPG. Their
retention is `analytics.starrocks.retentionDays.otel` (default 365), applied
to both tables.

`0022` creates `otel_traces` and `otel_trace_summaries`, with the column names
of the CNPG tables of the same name, plus the `traces_stats_5m` and
`spans_red_1h` async materialized views that `rollup_stats` reads.
`otel_traces` is keyed by the CNPG primary key `(trace_id, span_id, timestamp)`,
partitioned by day from the start, and hash-bucketed and sorted by `trace_id`,
so the trace detail page's unbounded trace-by-id lookup reads one tablet per
day by short key. `otel_trace_summaries` is keyed by `trace_id` alone and not
partitioned: a summary's timestamp is its newest span's and moves as late spans
arrive, so a day partition would split one trace across two rows. OTel traces
are not shadowed: while `analytics.starrocks.enabled` is true, EventWriter
writes spans and summaries to these two tables only, and a failed load is
redelivered from JetStream rather than written to CNPG. Their retention is
`analytics.starrocks.retentionDays.traces` (default 365); it is applied to
`otel_traces` via daily partitions, and the summary worker prunes
`otel_trace_summaries` to the same window.

`0024` creates `bmp_routing_events`, with the column names of the CNPG table
of the same name, partitioned by day from the start. The key is `(id, time)`,
where `id` is the stable event identity the BMP processor derives from each
message, so a redelivered message upserts the rows it already loaded. BMP
routing events are not shadowed: while `analytics.starrocks.enabled` is true,
EventWriter writes BMP routing events to this table only, and a failed load is
redelivered from JetStream rather than written to CNPG. Their retention is
`analytics.starrocks.retentionDays.bmp` (default 365), applied to this table.

`0025` creates the day-partitioned async views `mtr_hops_hourly` and
`mtr_destination_hourly`. `mtr_hops_hourly` stores, per hour, target, device,
address and hop position, the probe totals and received-weighted sums that
`in:mtr_hops` loss and latency stats re-aggregate. `asn` and `asn_org` are not
carried, so an ASN-shaped query stays on `mtr_hops`. `mtr_destination_hourly`
pre-evaluates the dashboard card and whole-hour sparklines, one row per trace
hour. Readers use either view only while `RollupFreshness` says it has caught
up with its source (`mtr_hops`, or `mtr_traces` for the destination view);
otherwise they read the raw tables. A bucket shorter than an hour stays on
the raw tables and keeps its cutoff. Retention of `mtr_traces` and `mtr_hops`
stays `analytics.starrocks.retentionDays.mtr`, as `0019` describes.

## Retention

Each `analytics.starrocks.retentionDays.<dataset>` value is a seed, not an
override. The first time core starts with the warehouse enabled it stores
every dataset's retention in CNPG (`platform.warehouse_retention_settings`),
seeded from these values; from then on the value saved in
Settings -> System -> Data retention wins, and changing Helm alone changes
nothing. Saving on that page applies `partition_live_number` to the dataset's
tables without a restart (core retries with backoff while the Frontend does
not answer) and the page shows the last applied value, status and time, plus
the pending age per dataset with a warning once a change stays pending over
5 minutes, and the retention applier health (running node and last reconcile).
Core logs each successful apply at info. Saving is unavailable while the
warehouse is disabled. Core still re-applies every stored value at startup,
so a warehouse rebuilt from DDL defaults converges again. Datasets: `flows`, `metrics`, `logs`, `events`,
`mtr`, `otel`, `traces` and `bmp` default to 365 days; `attribution` (process
attribution observations) defaults to 30 and always keeps at least two daily
partitions, because the correlator's skew window straddles midnight.

To see what core stored and applied:

```sql
SELECT dataset, days, seed_days, last_applied_days, last_applied_status, last_applied_at
FROM platform.warehouse_retention_settings ORDER BY dataset;
```

Metric, log and event panels stay on CNPG until explicitly cut over. For the
flow-specific defaults and delivery contract, see
[NetFlow: Flow cutover and delivery](../../docs/docs/netflow.md#flow-cutover-and-delivery).

## Host sysctl

`vm.max_map_count` and `vm.overcommit_memory` are not namespaced. They cannot
be set in a pod `securityContext.sysctls`; they have to be set on the node.
CPU `limits` and StarRocks `mem_limit` are the opposite: those belong in the
`StarRocksCluster` spec, not on the host.

Applied on every untainted worker (carverauto `k8s-cp{2,3}-worker{1,2,3}`,
farm01 `k8s-cp{2,3,4}-worker{1,2,3}`) as `/etc/sysctl.d/99-starrocks.conf`:

```
vm.max_map_count = 2000000
vm.overcommit_memory = 1
```

That file sorts after Ubuntu `10-map-count.conf` (1048576) and
`99-kubernetes.conf` (1048575). `overcommit_memory` was already 1 on these
nodes (kubelet drop-in); the file keeps it. Root SSH is disabled; apply as
`mfreeman` with passwordless sudo.

Skipped: control-plane (NoSchedule), CNPG-dedicated, GPU (`nvidia.com/gpu`).
StarRocks cannot schedule there. New VMs from `gitops/VMs/setup-new-VM.sh`
still ship `vm.max_map_count=1048575` until that template is bumped or this
drop-in is copied.

### SaaS on Akamai LKE (not this directory)

Hosted ServiceRadar is LKE. Those workers are recycled Linodes (autoscale,
Kubernetes upgrades, "Recycle pool nodes"): an `/etc/sysctl.d` drop-in does
not survive. The LKE node-pool API only sets plan, count, labels, taints, and
autoscaler -- there is no GKE `linuxNodeConfig.sysctl` / AKS `vmMaxMapCount`.

`vm.max_map_count` is not namespaced, so the StarRocks chart `sysctls: []`
field cannot set it. On LKE the setting is a privileged DaemonSet in
`kube-system` (not the `restricted` `starrocks` namespace) that runs
`sysctl -w` against the host PID namespace on every new node. That manifest
is SaaS-cluster work; it is not applied to carverauto or farm01.

## Cluster CRs

Lab shared-nothing cluster lives in `starrocks` with `enforce: baseline`.
Do not apply the upstream `starrocks-fe-and-be.yaml` (`:latest`, 4 CPU / 8Gi,
1Ti BE disks). Do not put the CR in carverauto `demo` (Kyverno copyfail
seccomp) or farm01 `serviceradar`.

## Pins

| Item | Value |
| --- | --- |
| Helm repo | `https://starrocks.github.io/starrocks-kubernetes-operator` |
| Operator chart | `starrocks/operator` `1.11.7` |
| Cluster chart | `starrocks/starrocks` `1.11.7` |
| Operator image | `starrocks/operator:v1.11.7` |
| FE/BE/CN image | `starrocks/fe-ubuntu:4.1.8`, `starrocks/be-ubuntu:4.1.8`, `starrocks/cn-ubuntu:4.1.8` |
| CRD | `starrocksclusters.starrocks.com` from operator tag `v1.11.7` |
| Namespace | `starrocks`, PSS `baseline` (audit/warn `restricted`) |
| Profile | farm01: 3 FE + 3 BE shared-nothing; carverauto: 3 FE + 3 CN shared-data |

## Logs and events parity check

The logs and events dialect was checked against a real StarRocks 3.5.21 and a
PostgreSQL holding the same synthetic rows (`host01.example.com`,
`192.0.2.0/24`), with the catalog reader holding exactly the grants above. The
SQL on each side was the SRQL compiler's own output for the same query.

- All 38 statements executed on StarRocks, including the anomaly rollup's
  boolean-valued derived columns, every catalog subquery, and the event device
  filter's non-equality join against the device's alias set. StarRocks refuses
  that test as a correlated subquery, which is how CNPG writes it; as a join
  inside an uncorrelated `id IN (...)` the planner accepts it.
- `rollup_stats:severity` (with and without a `service_name` LIKE),
  `rollup_stats:anomaly_findings`, the three `finding_rollup` drill-downs,
  `event_type`, `source`, `hostname`, `severity_match:any`, the log
  `device_id` filter in both polarities, and the text filters (mixed-case
  LIKE, and `!=` / `NOT IN` / `NOT LIKE` over NULL rows) returned the same
  rows or counters on both engines.
- `!device_id:` on events returned the same rows on both engines for a
  canonical uid, a raw id and a device with no events. CNPG's canonical
  equality is NULL, not FALSE, for an event that carries neither canonical
  path, so both engines return only the events known to be about another
  device; that arm is deliberately left three-valued here, and the alias and
  scan arms are two-valued as CNPG's are.
- `device_id:` on events found, on both engines, an event that names the
  device only inside an observable, one whose hostname differs from the
  inventory's in case, and one whose only mention is `HOSTNAME=<alias>`
  inside a label string. The same alias under a key CNPG does not accept
  (`owner=`) matched on neither. An alias containing `_` matched only itself.
- `other:true` on flow stats (one group key, the three-key Sankey shape, and
  two aggregates with a limit above the group count) returned the same rows
  in the same order on both engines, including which of two tied groups falls
  on each side of the cut. The top rows plus the tail summed to the ungrouped
  total, and no tail row was emitted when nothing was left over. CNPG answers
  the one-key form from its hourly talkers aggregate, which the comparison
  stood in for with a view over the same rows.
- `device_id:` on events differs from CNPG in two ways, both rows the
  warehouse returns and CNPG does not:
  - Inside CNPG's alias `EXISTS`, the unqualified `metadata` resolves to the
    device row's own `metadata` column rather than the event's, so CNPG does
    not find an event that names the device only in its metadata -- a
    hostname, a `uid_alt`, or a dotted key such as `host.name`. The warehouse
    reads the event's metadata and does find it.
  - CNPG requires one of its identity or host keys somewhere ahead of the
    alias in the document text. For a quoted JSON string the warehouse
    requires only that the alias appear as one, so an alias held under a key
    outside that list (`device.name`, for one) matches here and not on CNPG.
    The `key=value` form is held to CNPG's key list on both.

### Event row shape

An event row read from the warehouse reaches its caller in CNPG's shape:
`metadata`, `unmapped`, `device`, `observables`, `actor`, `src_endpoint` and
`dst_endpoint` are stored as JSON text and decoded back to maps and lists
where warehouse rows are built (`ServiceRadar.Analytics.StarRocks.EventDocuments`,
used by the web API's JSON and Arrow paths and by `SRQLRunner`). A NULL document stays nil, and one that
does not decode is left as text rather than failing the row.

`0036` adds the rest of the CNPG `ocsf_events` row (the `actor` and endpoint
documents, `status_code`, `status_detail`, `log_version`, `raw_data` and
`created_at`), so a cut-over event loses no field; a row loaded before `0036`
reads NULL in each. `0037` widens the free-text columns of `events` and `logs`
to `VARCHAR(1048576)` (the shipped NATS `max_payload`), so free text is stored
whole. An identifier past its protocol width (`trace_id`, `span_id`,
`src_endpoint_ip`, `source_ip`) is stored as NULL and counted on
`[:serviceradar, :starrocks, dataset, :scalar_invalid]` rather than cut.
