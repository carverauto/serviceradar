# serviceradar-bmp-collector

The Rust adapter backs the Bazel BMP collector image used by Helm and Docker
Compose. It accepts BMP v3 and publishes route-monitoring updates, Peer Up/Down
notifications, and router connection lifecycle events to the `ARANCINI_CAUSAL`
NATS JetStream stream.

Cargo and Bazel pin the same reviewed revision of
[arancini-lib](https://github.com/carverauto/arancini/pull/23). This keeps
the collector and the standalone project on one implementation of BMP
timestamps, withdrawals and per-family next hops. Return to a registry
version once it includes those changes. Keep the decoder schema in sync
with the upstream `Update` and regenerate `update_capnp.rs` with `cargo run -p serviceradar-telemetry-proto --example generate_bmp_schema` when it changes.

The default admission limits are 16 simultaneous sessions, an effective
256 KiB frame ceiling, and a 30-second absolute read deadline per frame.
The hard decoder ceiling bounds control-message TLV and statistics collections;
`max_frame_size_bytes` can lower this ceiling. Silent sessions allocate only
a stack header. A validated frame allocates its declared size once; additional
bytes stay in the socket until the next frame. The deadline includes both header
and body and cannot be renewed by trickling bytes. Listener accept errors retry
with a bounded backoff. `read_buffer_bytes` is retained for configuration
compatibility and no longer controls a per-session allocation.

A route-monitoring message may contain at most 8,192 combined announced,
withdrawn, and multiprotocol prefixes, including Add-Path inputs. Repeated
MP_REACH or MP_UNREACH attributes are invalid. The decoder counts all
prefixes before dispatch, including withdrawals superseded by announcements
for the same route. Each IPv4 or IPv6 announcement or withdrawal carries one
unpacked Cap'n Proto [Update](../telemetry-proto/schemas/update.capnp)
frame. Use the schema's presence flags to distinguish absent attributes from
explicit zeros. The Rust telemetry writer reads the frame directly from the
JetStream payload and writes the routing row and OCSF event. Metadata preserves both
timestamps, including a zero BMP header time represented as the Unix epoch.
The row time uses the BMP header time, then the collector receipt time if the
header time is zero, then the writer receipt time if both are zero.

Peer and router [protobuf events](../../proto/writer/telemetry_writer.proto)
use Unix timestamps in nanoseconds. The writer forwards typed events and the
source stream sequence to Core for state projection.

Before starting the new Core, pause BMP publishers and let the existing
consumers finish pending JSON messages and state inputs. During JetStream
reconciliation, Core deletes the retired `serviceradar-event-writer-bmp-causal`
consumer and its `-bNNN` variants on the `events` stream. The `bmp.events.>`
namespace remains reserved. Upgrade Core and the writer together before
resuming with the binary collector. The writer dead-letters JSON on all
three Arancini subject families, including replays of retained messages.

On startup and stream reconciliation, the collector ensures `ARANCINI_CAUSAL`
covers three subject families (preserving any additional configured or existing
stream subjects).

- Route updates under `subject_prefix` (default `arancini.updates`, wildcard
  `arancini.updates.>`): `<subject_prefix>.<router_ip>.<peer_asn>.<afi>_<safi>`.
- Peer Up and Peer Down notifications (`BmpPeerEvent` protobuf) under
  `peers_subject_prefix` (default
  `arancini.peers`, wildcard `arancini.peers.>`):
  `<peers_subject_prefix>.<router_ip>.<peer_asn>`. Peer Up includes the local
  ASN when available from the sent OPEN. Peer Down can include a reason
  code and text.
- Router connection lifecycle events (`BmpRouterEvent` protobuf) under
  `routers_subject_prefix` (default `arancini.routers`, wildcard
  `arancini.routers.>`) use `<routers_subject_prefix>.<router_ip>`.
  Each accepted TCP connection gets a UUID v4 shared by its router and peer
  events. A session emits `connected` on BMP Initiation, periodic
  liveness heartbeats (`state: "connected"`, `event: "heartbeat"`) every
  `router_heartbeat_interval_secs` (default `30`, integer `1..=3600`), and
  `disconnected` on BMP Termination or connection loss after Initiation. Keep
  core's `BMP_ROUTER_LIVENESS_TIMEOUT_SECONDS >= 4 * router_heartbeat_interval_secs`
  (default `120 >= 4 * 30`) so transient delivery jitter does not mark router
  sessions `unknown`.

Subject `<router_ip>` tokens encode IPv4 as `v4_<a>_<b>_<c>_<d>` (including
IPv4-mapped IPv6 addresses) and IPv6 as `v6_<hex_segments>`.

Each accepted TCP session owns an Arancini `RouteSession` and an in-memory
`AsyncState<MemoryStore>` route table. Peer Up supplies the two BGP OPENs
used to negotiate Add-Path per direction and address family. Families
without negotiation use ordinary NLRI. Peer Down clears that peer's
negotiation. Disconnect clears the whole session.

The peer key includes type, distinguisher, address, ASN and BGP ID. The
route key also distinguishes a missing path ID from zero. Re-announcements
pass through. Withdrawals apply to tracked paths, and an announcement takes
precedence over a withdrawal of the same path in a single UPDATE.
On Peer Down, the collector publishes the Peer Down event to
`arancini.peers.>` first and then emits synthetic withdrawals (`synthetic: true`)
to `arancini.updates.>` for each tracked `(prefix, path_id)` of that peer.

All publisher clones share limits of 1,000 messages and 4 MiB of serialized
payload per one-second window. Retries consume the same limits. Bursts wait
for shared capacity instead of partially publishing and closing the router session. A single serialized update larger than the byte allowance
is rejected. Defaults are configurable with `publish_messages_per_second` and
`publish_bytes_per_second`. These controls bound resource use, and do not
authenticate a BMP peer: restrict TCP ingress to trusted routers.

`stream_discard_policy` defaults to `"new"` on creation and reconciliation.
A full stream rejects incoming telemetry instead of evicting older sources'
records. New legitimate events also fail while full, until retention expiry
or operator removal frees capacity. Limits-retained records remain after consumer
acknowledgement; a healthy consumer alone cannot drain this storage, so age
expiry is the only automatic recovery. `stream_max_age_secs` (default 86400,
24 hours; zero is rejected) sets the age on creation and is a ceiling on
reconciliation: an existing stream with no age limit or a longer one is lowered
to it, and a shorter age that an operator set is kept. The collector refuses to
create or update a discard-new, limits-retained stream without an age limit.
An explicit `"old"` override restores rolling retention and accepts the risk of flood-driven eviction. Reconciliation retains
other metadata and existing subjects. Review stored usage before lowering the
byte cap, which can affect existing data independently of ingress policy. If
the broker refuses a stream update, the collector logs a warning and uses the
existing stream as it is, provided it covers the configured subjects.

`read_timeout_secs` (default 30) bounds one message: it runs from the first
byte of a BMP message to its last, so a stalled or trickling frame cannot hold a
session slot. A new session must also deliver its first complete message (the
RFC 7854 Initiation message) within `read_timeout_secs` of connecting, so a
connection that never speaks BMP cannot hold a slot. After that,
`read_timeout_secs` does not bound the wait between messages. BMP has no keepalive,
and a router sends nothing between route changes except optional statistics
reports, which are often ten minutes or more apart, so an idle session is
healthy. Idle sessions stay open by default. Every accepted session enables TCP
keepalive instead (probes after 60 s of silence, every 15 s, failing after 4
unanswered probes), so a vanished immediate TCP peer is detected within about
two minutes. Keepalive probes only that peer: when routers connect through the
Gateway API TCPRoute, the peer is Envoy, and a router that vanishes without a
FIN or RST is detected only when Envoy closes its side.

`idle_timeout_secs` closes an established session that starts no message for
the configured interval and logs the closure at info level. In JSON, omit the
setting or use `null` to disable it. A configured value must be an integer from
1 to 604800 seconds (7 days). In Helm, set
`bmpCollector.config.idleTimeoutSecs`; both an unset value and zero render as
`null`. Set the timeout above the longest expected silence across all peers,
including their statistics intervals where enabled, to avoid reconnects and
full RIB replays.

The collector reads its config only at startup; the Helm chart stamps the
collector pod with a `checksum/config` annotation of the rendered config, so
changing any setting through the chart rolls the collector. When the collector
mounts a PVC (the default data claim or `existingClaim`), the chart uses the
`Recreate` strategy so the old pod releases the single-node volume before its
replacement starts. A config change or upgrade therefore stops the collector
briefly: routers reconnect and replay their RIB once the new pod is ready.

Set `max_connections`, `max_frame_size_bytes`, and `read_timeout_secs` for the
available memory and router workload. Default frame storage is bounded by
16 * 256 KiB = 4 MiB, leaving headroom under the chart's 512 MiB limit for
prefix decoding, published updates, NATS, runtime overhead, and each session's
in-memory prefix table. A session tracks routes by peer, policy, prefix
and path ID to emit synthetic withdrawals on Peer Down. Memory use grows
with the total number of active paths. Size pod memory limits for
full-table peers or higher `max_connections`. Configuring frames above 256 KiB
does not raise the hard decoder ceiling.

Prometheus counters are served at `/metrics` on `metrics_addr` (default
`0.0.0.0:9092`): `bmp_collector_rejected_sessions_total`,
`bmp_collector_accept_errors_total`, `bmp_collector_read_timeouts_total`,
`bmp_collector_rejected_frames_total`, `bmp_collector_rejected_prefixes_total`,
`bmp_collector_rejected_publishes_total`, and
`bmp_collector_throttled_publishes_total`. Alert on sustained counter
increases and JetStream storage nearing its configured cap.
