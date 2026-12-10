# Dgraph

Two deployments of the official [Dgraph chart](https://charts.dgraph.io), both pinned to
**v25.4.0** and pulled from the Harbor mirror.

| | `ci/` | `demo/` |
|---|---|---|
| Pattern | Basic Cluster | HA Cluster |
| Namespace | `dgraph-ci` | `demo` |
| Zeros | 1 | 3 |
| Alphas | 1 | 3 |
| Replication (`shardReplicaCount`) | 1 | 3 |
| Groups | 1 | 1 |
| Tolerates | nothing | 1 node loss |
| TLS | on, verified against the CI CA | on, verified against an in-cluster CA |

```
./deploy-dgraph.sh ci        # disposable fixture
./deploy-dgraph.sh demo      # HA, in the ServiceRadar `demo` namespace
./deploy-dgraph.sh mirror    # re-copy pinned images into Harbor
```

## Architecture

Dgraph splits into two node types:

- **Zero** — control plane. Tracks membership, assigns predicates to groups, coordinates
  transactions, and rebalances tablets every 8-10 minutes. Zeros form Raft **group 0**.
- **Alpha** — data plane. Stores the graph, holds indexes, serves DQL/GraphQL. Alphas form
  Raft **groups 1..n**.

Sharding is **by predicate**, not by node. Each predicate lives in exactly one group, and every
Alpha in that group serves an identical copy. `shardReplicaCount` is how many Alphas serve a
group; it is Zero's `--replicas`, and the chart's most misread key — it does not set the
number of Zeros.

## Scaling

**This is the part that decides the shape of the cluster.**

Writes get faster with **cores**, and slower with **nodes**. Every mutation must reach Raft
consensus inside its group: a majority acknowledgement plus a WAL fsync on each replica. Adding
replicas therefore adds network round trips and disk syncs *per proposal* — it buys durability,
never write throughput. Mutations that span groups add distributed-transaction coordination on
top of that. This is the real cost of strong consistenc. See ([dgraph-io#9685](https://github.com/orgs/dgraph-io/discussions/9685)).

The reference design that follows:

- **Fewer, fatter nodes.** 3 Alphas with 8 cores beats 6 Alphas with 4. `demo` requests 4 cores
  and limits at 8 per Alpha for exactly this reason.
- **Replication 3, and odd.** Tolerates one loss. 5 tolerates two and costs a further round
  trip per write; 2 tolerates *none*, because a majority of two is two.
- **Grow in whole groups of 3.** A 4th Alpha adds no capacity — group size is fixed by
  `shardReplicaCount`. Capacity arrives with the 6th, as a second group. Do that only when the
  dataset demands it, because cross-group transactions are the expensive kind.
- **Reach for tuning before nodes.** In the thread above, a 12-node/4-group cluster degrading
  from ~20k to ~5k objects/sec was answered with posting-list cache and compactor settings, not
  more nodes. See the Dgraph Alpha memory guidance in the
  [Helm configuration guide](../../docs/docs/helm-configuration.md)
  for posting-list cache tuning. For sustained writes, consider raising
  `--badger.numCompactors` from 4 to 8 before scaling out.

Sizing from the [deployment patterns
guide](https://docs.dgraph.io/installation/deployment-patterns): dev 2 cores/4GB/50GB, small
production 8 cores/16GB/250GB SSD, large production 16 cores/32GB/1TB NVMe. Keep inter-node
latency under 5ms — it lands directly in the Raft path.

## TLS

Server TLS on both. Internal ports (5080, 7080) negotiate **mTLS** between Zero and Alpha and
enforce `REQUIREANDVERIFY` automatically; external ports (9080, 8080, 6080) default to
`VERIFYIFGIVEN`. Dgraph reads exactly `ca.crt`, `node.crt` and `node.key`.

**The client is the constraint, and it dictates the certificate choice.**
[`dgraph-client`](https://github.com/marvin-hansen/dgraph-rs) supports three modes — `disable`, `require`
(encrypted, unverified) and `verify-ca`. `verify-ca` verifies against a CA the caller supplies
(`sslrootcert` in the DSN, or `ClientConfigBuilder::ca_certificate`) and falls back to the
system roots when none is given. There is still **no client-certificate path at all**, so
`client-auth-type=REQUIREANDVERIFY` on the external port would lock this client out
permanently; it is left at the default.

Because the CA is ours to supply, both environments issue privately and stay inside the
cluster — no ingress, no public DNS. `demo` runs in the ServiceRadar `demo` namespace, beside
core and web-ng:

```
dgraph://dgraph-dgraph-alpha.demo.svc.cluster.local:9080?sslmode=verify-ca
```

Verification is against **the name dialed**, so that host must match the SAN in
`demo/certificate.yaml` and `dgraph.host` in `config/environments/demo.textproto`. All three
move together.

### How the certificate reaches Dgraph

The chart mounts `dgraph-dgraph-alpha-tls-secret` into `/dgraph/tls` **unconditionally**, but
only *creates* that secret when `alpha.tls.files` is non-empty
(`templates/alpha/secret-tls.yaml`). Both environments leave it `{}`, so cert-manager owns the
secret and writes it under exactly that name — renewal lands in the running pod with no copy
job and no replicator operator, neither of which is installed here.

Dgraph wants `ca.crt`/`node.crt`/`node.key`; cert-manager writes `ca.crt`/`tls.crt`/`tls.key`
and its key names are not configurable. Rather than rename them on a schedule, both values
files point Dgraph at the paths it actually has:

```
--tls "ca-cert=/dgraph/tls/ca.crt; server-cert=/dgraph/tls/tls.crt;
       server-key=/dgraph/tls/tls.key; internal-port=true"
```

`internal-port=true` is what turns on mTLS between Zero and Alpha on 5080/7080. Filling in
`alpha.tls.files` instead would put the private key in a values file and freeze it at whatever
was pasted.

`ci` is the same arrangement in its own namespace, with the CA published so callers outside
the cluster can fetch it (next section):

```
dgraph://dgraph-dgraph-alpha.dgraph-ci.svc.cluster.local:9080?sslmode=verify-ca
```

### Trusting the CI CA

`ci/certificate.yaml` builds a self-signed CA (`dgraph-ci-ca`) and issues the Alpha
certificate from it, so there *is* a root to trust — a bare self-signed leaf could only be
pinned. CI callers fetch that CA live:

```
https://dgraph-ci-ca.carverauto.dev/ca.crt
```

Envoy on `lan-shared-gateway` terminates TLS with the Let's Encrypt wildcard already in
scratch images. The custom CA is the document being served. `config/environments/ci.textproto`
names that URL as `dgraph.ca_bundle_url`; `dgraph-client` verifies Alpha against the fetched
PEM (`sslmode=verify-ca`), not against the system roots.

Workstation copy if you are not going through ConfigManager:

```bash
curl -fsS https://dgraph-ci-ca.carverauto.dev/ca.crt > dgraph-ci.crt
# or:
kubectl get secret dgraph-ci-ca -n dgraph-ci -o jsonpath='{.data.ca\.crt}' | base64 -d \
  > dgraph-ci.crt
```

## ACL and namespaces

ACL is ENABLED on both environments, and the reason is isolation rather than authentication.

Dgraph namespaces are how concurrent test runs stay out of each other's way, and **without ACL
they do not isolate anything**. Verified against `dgraph-ci` before ACL was turned on:
`create_namespace` returned a fresh id, a connection carrying `?namespace=<id>` was accepted,
a write inside it succeeded -- and the same value was then readable from namespace 0. The
parameter is accepted and ignored. Nothing errors, so a suite relying on it for isolation would
have been silently sharing one graph.

`--acl "secret-file=..."` is what turns that on. `docs.dgraph.io` still states that ACL
"requires a Dgraph Enterprise license"; that text predates the Hypermode acquisition and is
wrong for v25. The alpha says so itself at startup:

```
ACL secret key loaded successfully.
Licensed under the Apache Public License 2.0.
... AclEnabled:true AclJwtAlg:HS256 ...
```

### The HMAC secret

Dgraph signs ACL tokens with an HMAC key read from a file, and the chart mounts
`<release>-dgraph-alpha-acl-secret` at `/dgraph/acl` whenever `alpha.acl.enabled` is true.

`deploy-dgraph.sh` creates that secret if it is missing and otherwise leaves it alone, because
rotating it invalidates every issued token and would log every client out mid-run. To create it
by hand:

```bash
kubectl create secret generic dgraph-dgraph-alpha-acl-secret -n dgraph-ci \
  --from-literal=hmac_secret_file="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 48)"
```

`alpha.acl.file` stays `{}` in both values files for the same reason `alpha.tls.files` does:
the chart templates the secret only when that field is non-empty while mounting it either way,
so leaving it empty keeps the key out of the repository. **Do not paste an HMAC key into a
values file.** At least 256 bits; 48 alphanumerics is comfortably past that.

### Consequence for clients

ACL means clients authenticate. A newly created namespace gets its own `groot` user, and access
is scoped to the namespace that user belongs to. Credentials resolve through SecretManager like
every other credential here -- they are not in these manifests.

## Chart 24.1.4, image v25.4.0

The newest **stable** chart is 24.1.4; the only v25 chart is `25.0.0-preview6`, a preview whose
appVersion is a preview build. The Dgraph version is set by the **image**, not the chart, so
both environments run the stable chart with the v25.4.0 image pinned, and `deploy-dgraph.sh`
pins `--version 24.1.4` so a new chart publication cannot turn a values-only change into a
chart upgrade.

That pairing is checked, not assumed. Chart 24.1.4 gates exactly four decisions on the image
version, and all four resolve correctly for v25.4.0 — notably `>= 21.03.0`, which selects the
superflag form `--raft idx=` over the legacy `--idx`. The chart's `preUpgradeHook` exists only
on the chart's main branch, not in 24.1.4, so there is nothing to configure and no kubectl
image to mirror. Revisit when a stable v25 chart ships.

## Image mirror

Both environments pull `registry.carverauto.dev/mirror/dgraph/dgraph:v25.4.0`. Mirroring keeps
the Docker Hub rate limit off the critical path and keeps pulls working when egress does not.
`./deploy-dgraph.sh mirror` copies the index plus both per-arch tags:

```
registry.carverauto.dev/mirror/dgraph/dgraph:v25.4.0
registry.carverauto.dev/mirror/dgraph/dgraph:v25.4.0-amd64
registry.carverauto.dev/mirror/dgraph/dgraph:v25.4.0-arm64
```

Bumping the version means changing `DGRAPH_TAG` in `deploy-dgraph.sh` **and** `image.tag` in
both values files, then re-running `mirror`. Nothing enforces that they agree.

## Verifying

`demo` deploys into the `demo` namespace and `ci` into `dgraph-ci`; substitute the one you
are looking at.

```bash
kubectl get pods -n demo -l app.kubernetes.io/name=dgraph
kubectl exec -n demo dgraph-dgraph-alpha-0 -- dgraph version

# Raft membership and group assignment -- the authoritative view of replication.
kubectl exec -n demo dgraph-dgraph-zero-0 -- curl -s localhost:6080/state | jq '.groups'

# Certificate actually in use (demo).
kubectl get certificate -n demo dgraph-alpha-tls
kubectl get secret dgraph-dgraph-alpha-tls-secret -n demo -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates
```

Health is `/state` on Zero, not pod readiness: a group short of quorum has Running pods and
serves nothing.

## Recovery: wedged Alpha follower (`opSnapshot is already running`)

If a follower's incoming Raft snapshot stream from the leader is canceled mid-stream (for
example, because the leader truncated its Raft log past the follower's index before the
stream completed), Dgraph v25 can wedge the follower in a local `opSnapshot is already
running` loop logged once per second. The pod stays Running but fails `/probe/graphql`
readiness indefinitely, and `DgraphAlphaPodNotReady` fires after 30 minutes.

1. Confirm the other two Alphas in the group are Ready and healthy in Zero `/state`, and
   check the unready pod's logs for repeated `opSnapshot is already running` lines:
   ```bash
   kubectl get pods -n demo -l app=dgraph
   kubectl logs -n demo dgraph-dgraph-alpha-<N> --tail=50 | grep opSnapshot
   ```
2. **Do not wipe the PVC first.** Delete only the stuck pod so the StatefulSet recreates it
   against its existing PVC:
   ```bash
   kubectl delete pod -n demo dgraph-dgraph-alpha-<N>
   ```
3. Expect `kubectl delete pod` to wait out the full `600s` `terminationGracePeriodSeconds`
   because the wedged snapshot loop ignores `SIGTERM` until `SIGKILL`.
4. Once the recreated pod starts, watch it catch up through incremental (`since_ts`)
   snapshot rounds from the leader. Under sustained write load, catching up can take several
   consecutive rounds (~15-20 minutes each) before `/probe/graphql` turns Ready.
5. Verify the replica returns to Ready and Zero `/state` reports all three Alphas healthy in
   group 1. Only consider wiping a PVC if the follower cannot recover on its existing disk
   after a clean pod restart and the other two replicas remain healthy.

To reduce recurrence, `demo/values.yaml` raises Alpha's `--raft` snapshot thresholds above
v25.4.0 defaults (`snapshot-after-entries=50000; snapshot-after-duration=2h` vs the defaults
`10000` / `30m`). Either threshold triggers a snapshot and truncates the Raft log, so
`snapshot-after-entries` must cover writes across a full ~15-20 minute follower snapshot
round while `snapshot-after-duration` outlives it with margin.

## Not covered here

Backups (`backups.*` in both files, off), encryption-at-rest (enterprise), and Ratel. ACL is
on in both environments and is covered above.

Sources: [architecture](https://docs.dgraph.io/installation/dgraph-architecture) ·
[deployment patterns](https://docs.dgraph.io/installation/deployment-patterns) ·
[TLS configuration](https://docs.dgraph.io/admin/security/tls-configuration/) ·
[write scaling](https://github.com/orgs/dgraph-io/discussions/9685)

## Monitoring (demo)

| File | What |
|---|---|
| `demo/servicemonitor.yaml` | scrapes alpha and zero |
| `demo/prometheusrule.yaml` | alerts when an Alpha pod or StatefulSet stays unready for >30m |
| `demo/gen_dashboard.py` | generates `demo/dashboard.json` |
| `demo/render_configmap.py` | wraps that JSON into `demo/dashboard-configmap.yaml` |

`deploy-dgraph.sh` applies all three manifests after the Helm upgrade. Grafana: **Dgraph ->
Dgraph (demo)**, uid `dgraph-demo`.

To change the dashboard, edit the generator and re-render:

```bash
python3 k8s/dgraph/demo/gen_dashboard.py
python3 k8s/dgraph/demo/render_configmap.py
```

Three things about scraping Dgraph here that are easy to get wrong:

- **The endpoints are HTTPS.** TLS is on everywhere in this deployment (alpha
  and zero both terminate it, and alpha dials zero with `internal-port=true`),
  so a plain http scrape returns 400 and the target just looks broken.
- **The paths are Dgraph's own**, `/debug/prometheus_metrics` on alpha `:8080`
  and zero `:6080`, not `/metrics`.
- **`job` is pinned with `metricRelabelings`, not `relabelings`.** The operator
  sets `job` from the Service name *after* user relabelings run, so a relabeling
  is silently overwritten — the dashboard would come up empty with no error.
  The two "up" panels match on `endpoint` instead, because `up` is synthesised
  by Prometheus and keeps the original job label either way.

`tlsConfig.insecureSkipVerify` is deliberate: a ServiceMonitor can only
reference a CA Secret in Prometheus's own namespace, so pinning the in-cluster
CA would mean replicating it into `monitoring`. This is ClusterIP traffic and
the scrape carries no credentials.

Every panel query was run against Prometheus before committing (27/27 returning
data). An empty panel looks like idle infrastructure rather than a mistake,
which is how two wrong label matchers were caught here.
