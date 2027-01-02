---
title: BGP Routing Visibility
---

# BGP Routing Visibility

Use the [routing control plane](#routing-control-plane) to check BGP peer
state. Use NetFlow/IPFIX exports to analyze traffic by AS path and community.

## Overview

When devices export BGP (Border Gateway Protocol) fields in NetFlow v9 or IPFIX, ServiceRadar uses them for:

- **AS Path Analysis**: Visualize the autonomous systems that traffic traverses
- **Community Tracking**: Monitor BGP communities for traffic engineering and policy enforcement
- **Topology Mapping**: Understand AS-level network topology and interconnections
- **Traffic Analytics**: Aggregate traffic statistics by AS number and routing policy

## Routing control plane

Open `/routing` for BGP peers or select `/routing/igp`, `/routing/bfd` or
`/routing/l2vpn` for IS-IS and OSPF adjacencies, BFD sessions or L2VPN services.
For one device, open its **Routing** tab.

`in:bgp_peers` reads one row per device, VRF and peer IP from
`platform.routing_bgp_peers`. BMP takes precedence over gNMI, then SNMP.
Within a source, the latest observation wins. Check `source` and `observed_at`
to see which report supplied the state. For example, use
`in:bgp_peers remote_asn:64496` to find peers in that AS. For BMP connection
confidence and session identifiers, use [BMP sessions](./srql-language-reference.md#bmp_peer_sessions).

The BGP monitor and `GET /api/v1/routing/bgp` also look up gNMI measurements
from the last 24 hours for the same device, VRF and peer IP. They can show
additional address families and supplement missing or zero received and
advertised prefix counts and inbound and outbound UPDATE counters. SRQL
returns the stored peer row without this lookup.

## Architecture

```
Network Devices     Flow Collector         NATS JetStream       EventWriter        StarRocks + CNPG
    (BGP-enabled    →  (flow collector) →  (flows.raw.netflow) → (Elixir)     →   ├─ ocsf_network_activity (StarRocks)
     v9/IPFIX)                                                                       └─ bgp_routing_info (CNPG)
```

Flow records can carry BGP attributes in NetFlow v9, IPFIX and sFlow.
For peer state sources and selection, see [Routing control plane](#routing-control-plane).
For the BMP collector's delivery path, see [BMP Ingest](#bmp-ingest).

## BMP Ingest

In addition to flow-derived AS data, ServiceRadar deploys a dedicated **BMP collector** for direct routing telemetry. The Helm chart ships a `bmp-collector` deployment (`bmpCollector.enabled`) built from the in-repo `rust/bmp-collector` crate — see its README for the authoritative admission, decoding, publish, retention, and metrics limits.

The BMP collector:
- Listens for BMP sessions over **TCP 11019** (`listen_addr`, default `0.0.0.0:11019`).
- Publishes BMP telemetry to a JetStream stream named **`ARANCINI_CAUSAL`** (`stream_name`).
- Uses the subject prefixes **`arancini.updates`** (route updates, including synthetic withdrawals on Peer Down), **`arancini.peers`** (Peer Up/Down notifications), and **`arancini.routers`** (router connection lifecycle and heartbeats), so `ARANCINI_CAUSAL` covers `arancini.updates.>`, `arancini.peers.>`, and `arancini.routers.>` (see `rust/bmp-collector/README.md` for payload schemas, per-session state, and config keys).
- Connects to NATS with mTLS by default.

Point a router's BMP station configuration at the collector's TCP 11019 endpoint to stream routing updates.

For upgrades from JSON publishers, follow the [BMP collector upgrade guidance](https://github.com/carverauto/serviceradar/blob/staging/rust/bmp-collector/README.md) before switching to binary ingestion.

The Rust telemetry writer consumes all three subject families from `ARANCINI_CAUSAL`.
- Route updates (`arancini.updates.>`) and Peer Up/Down notifications (`arancini.peers.>`) are written to `bmp_routing_events` (queried as `in:bmp_events`, stored in StarRocks when enabled and in CNPG otherwise; see `k8s/starrocks/README.md`) and promoted to OCSF (`ocsf_events`).
- Core projects typed router and peer events into CNPG (`platform.bmp_router_connections` and `platform.bmp_peer_sessions`, queried as `in:bmp_peer_sessions`; see [SRQL Reference](./srql-language-reference.md#bmp_peer_sessions)).
- Whether and how BMP route updates are joined into `bgp_routing_info` is not covered here; the BGP dashboard and `bgp_routing_info` queries below are populated from NetFlow/IPFIX exports.

### Peer session state

`platform.bmp_peer_sessions` stores the current state of each BGP peer session reported over BMP, keyed by `(router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn)` so identical peer addresses in different VRFs remain distinct sessions. Each row records:

- Last reported `state` (`up` or `down`), last transition timestamp, and last Peer Down reason code/text.
- The collector `connection_id` that produced the state and `confidence` (`live` or `unknown`).
- Joined internal `device_uid` and `interface_uid` (or ambiguity status when a join cannot be resolved uniquely).

Replayed Peer Up messages on an existing session are idempotent. Events from stale connections are discarded using `stream_seq`-bounded cross-consumer ordering (allowing a peer event from a newer connection to apply even if it arrives ahead of the router consumer's `connected` event) and a per-session `last_stream_seq` redelivery guard.

### Connection-based confidence and liveness

Session confidence follows the router's BMP TCP connection (`platform.bmp_router_connections`), not a timer on peer transitions, so quiet established BGP sessions stay `live` as long as their router's BMP connection stays healthy:

- **`connected` with a new `connection_id`** (BMP Initiation): invalidates all prior session evidence for that router to `confidence = "unknown"` (preserving last reported `state` for display) until the router replays Peer Up or reports a fresh transition on the new connection.
- **`connected` or `heartbeat` repeating the current `connection_id` while `connected`**: refreshes router liveness without changing session rows.
- **`disconnected`** (BMP Termination or connection loss): transitions the router to `disconnected` and marks all sessions for that router `unknown`, preserving their last reported `state`.
- **Lapsed liveness**: if no router event or heartbeat arrives within `BMP_ROUTER_LIVENESS_TIMEOUT_SECONDS` (default `120` seconds, configurable via env or `:serviceradar_core, :bmp_router_liveness_timeout_seconds`), the router transitions to `lapsed` and its sessions become `unknown`. When non-stale liveness resumes on that same `connection_id`, the router returns to `connected` and matching sessions return to `live`.

Set `BMP_ROUTER_LIVENESS_TIMEOUT_SECONDS >= 4 * router_heartbeat_interval_secs` (default `120 >= 4 * 30`) so transient collector or JetStream delivery jitter does not flap session confidence to `unknown`.

### Session retirement

A `bmp_peer_sessions` row is retired when:

- It has remained continuously `down` or `unknown` for 7 days.
- Its router device is deleted (non-merge deletion). Merge tombstones re-join existing sessions to the surviving device instead of retiring them.

A BMP egress edge stays in the topology graph while its underlying sessions are `down` so Network Topology renders the upstream as `down` rather than hiding it. After commit, any session change that adds the first session behind a `(device_uid, interface_uid, peer_asn)` pair or retires the last one calls `EgressStitch.reconcile_device/1` for that device, keeping egress edges current even without Horizon snapshots.

### Interface subnet join rule

To attach a peer session to an egress interface:

1. `router_ip` is matched to the owning device in CNPG inventory. If multiple candidate devices match `router_ip`, the projector records `router_ambiguous` candidates instead of guessing.
2. `peer_ip` is matched against the subnets configured on that device's interfaces. If multiple interfaces match `peer_ip` (for example overlapping subnets across VRFs), the projector records `ambiguous` candidates instead of guessing.

Multihop and loopback eBGP sessions do not fall within a local interface subnet; configure `egress_upstream_asn` on the egress interface to model those upstreams explicitly (see [Internet egress layer](./network-topology.md#internet-egress-layer)).

## BGP Data Model

### AS Path

Ordered array of autonomous system numbers representing the routing path:

**Example**: `[64512, 64513, 15169]`
- Traffic originated from AS 64512
- Transited through AS 64513
- Reached destination AS 15169 (Google)

**Construction**:
1. Source AS (`bgpSourceAsNumber`, IPFIX IE 16)
2. Next-hop AS (`bgpNextAdjacentAsNumber`, IPFIX IE 128)
3. Destination AS (`bgpDestinationAsNumber`, IPFIX IE 17)

**Storage**: PostgreSQL `INTEGER[]` with GIN index for fast containment queries

### BGP Communities

32-bit values encoding routing policies (RFC 1997 format):

**Format**: `(AS_NUMBER << 16) | VALUE`

**Example**: `4259840100` = `0xFDE80064` = `65000:100`
- AS 65000 applied community value 100
- Typically used for traffic engineering, route filtering, or policy tagging

**Well-Known Communities**:
| Value | Name | Meaning |
|-------|------|---------|
| `0xFFFFFF01` | NO_EXPORT | Do not advertise to EBGP peers |
| `0xFFFFFF02` | NO_ADVERTISE | Do not advertise to any peer |
| `0xFFFFFF03` | NO_EXPORT_SUBCONFED | Do not advertise outside sub-confederation |
| `0xFFFFFF04` | NOPEER | Do not advertise to peers |

## Using the BGP Routing Dashboard

### Accessing the Dashboard

Navigate to: **Observability → BGP Routing**

Or directly: `http://your-serviceradar-instance/bgp-routing`

### Dashboard Features

#### 1. Traffic by AS Number
- Bar chart showing top ASes by traffic volume
- Click AS number to filter all views
- Click "View Flows →" to see NetFlow details

#### 2. Top BGP Communities
- Most common communities with traffic breakdown
- Displays both raw values and decoded AS:value format
- Links to NetFlow flows with specific communities

#### 3. AS Path Diversity
- Unique path count and statistics
- Average/maximum path length metrics
- Path length distribution

#### 4. AS Topology Graph
- Visual representation of AS-to-AS connections
- Edge thickness indicates traffic volume
- Interactive graph showing routing relationships

#### 5. AS Path Details Table
- All unique AS paths with traffic statistics
- Path visualization: `AS1 → AS2 → AS3`
- Sortable by traffic volume, packet count, or flow count

#### 6. Prefix Analysis
- Destination IP prefixes grouped by /24
- Shows which AS serves each prefix
- Traffic statistics per prefix

#### 7. Data Sources Panel
- Lists NetFlow exporters reporting BGP data
- Shows contribution by sampler
- Validates data collection pipeline

#### Horizon PathSense Plausibility

With StarRocks enabled and permission to view events, the panel summarizes up
to ten recent Horizon BGP events in the selected time range. It shows their
plausibility bands, scores, and model dates when available. Event details show
the PathSense facts for individual Horizon BGP events.

**Horizon BGP Events** opens the Dashboard with a 24-hour query. Use the
Dashboard to adjust the query and view the PathSense columns. See the
[PathSense query recipe](./srql-cookbook.md#rank-recent-horizon-bgp-events-by-pathsense-score).

### Filtering and Time Ranges

**Time Range Selector**:
- Last 1 Hour (default)
- Last 6 Hours
- Last 24 Hours
- Last 7 Days

**Source Protocol Filter**:
- NetFlow / IPFIX
- sFlow
- BMP (BGP peering telemetry)

BMP routing telemetry is ingested into the `ARANCINI_CAUSAL` JetStream stream
(see [BMP Ingest](#bmp-ingest)).

**AS and Community Filters**:
- Click any AS number to filter entire dashboard
- Click any community to filter by that community
- Filters are preserved in URL for bookmarking/sharing
- "Clear Filters" button to reset

### Exporting Data

Click **"Export CSV"** to download:
- Traffic by AS statistics
- AS path details
- Prefix analysis
- Formatted for spreadsheet analysis or reporting

## Querying BGP Data

BGP routing enrichment — AS paths and communities — is explored through the
**NetFlow → BGP Analysis** view in the UI. For custom analytics, query the
`bgp_routing_info` table directly with SQL.

### Analytics Queries

Query the `bgp_routing_info` table directly for custom analytics:

```sql
-- Top ASes by traffic
SELECT
  unnest(as_path) as as_number,
  SUM(total_bytes) as bytes
FROM platform.bgp_routing_info
WHERE timestamp >= NOW() - INTERVAL '1 hour'
GROUP BY as_number
ORDER BY bytes DESC
LIMIT 10;

-- Community usage
SELECT
  unnest(bgp_communities) as community,
  COUNT(*) as flow_count
FROM platform.bgp_routing_info
WHERE timestamp >= NOW() - INTERVAL '24 hours'
GROUP BY community
ORDER BY flow_count DESC;

-- AS path length distribution
SELECT
  array_length(as_path, 1) as path_length,
  COUNT(*) as count
FROM platform.bgp_routing_info
WHERE timestamp >= NOW() - INTERVAL '1 hour'
GROUP BY path_length
ORDER BY path_length;
```

## Configuring NetFlow Exporters

To collect BGP information, your network devices must export NetFlow/IPFIX with BGP information elements enabled.

### Cisco IOS/IOS-XE

```cisco
flow exporter SERVICERADAR
  destination <serviceradar-collector-ip>
  transport udp 2055

flow record BGP_ENABLED
  match ipv4 tos
  match ipv4 protocol
  match ipv4 source address
  match ipv4 destination address
  match transport source-port
  match transport destination-port
  match flow direction

  ! BGP fields
  match routing source as
  match routing destination as
  match routing next-hop address ipv4
  match bgp source community-list
  match bgp destination community-list

  collect counter bytes
  collect counter packets
  collect timestamp sys-uptime first
  collect timestamp sys-uptime last

flow monitor SERVICERADAR_MONITOR
  exporter SERVICERADAR
  record BGP_ENABLED
  cache timeout active 60

interface GigabitEthernet0/0
  ip flow monitor SERVICERADAR_MONITOR input
  ip flow monitor SERVICERADAR_MONITOR output
```

### Juniper Junos

```juniper
set services flow-monitoring version9 template BGP_TEMPLATE
set services flow-monitoring version9 template BGP_TEMPLATE flow-active-timeout 60
set services flow-monitoring version9 template BGP_TEMPLATE flow-inactive-timeout 30
set services flow-monitoring version9 template BGP_TEMPLATE template-refresh-rate packets 1000
set services flow-monitoring version9 template BGP_TEMPLATE option-refresh-rate packets 1000

set services flow-monitoring version9 template BGP_TEMPLATE ipv4-template
set services flow-monitoring version9 template BGP_TEMPLATE source-as
set services flow-monitoring version9 template BGP_TEMPLATE destination-as
set services flow-monitoring version9 template BGP_TEMPLATE peer-as
set services flow-monitoring version9 template BGP_TEMPLATE bgp-community

set forwarding-options sampling instance SERVICERADAR
set forwarding-options sampling instance SERVICERADAR input rate 100
set forwarding-options sampling instance SERVICERADAR family inet output flow-server <serviceradar-collector-ip> port 2055
set forwarding-options sampling instance SERVICERADAR family inet output flow-server <serviceradar-collector-ip> version9 template BGP_TEMPLATE

set interfaces ge-0/0/0 unit 0 family inet sampling input
set interfaces ge-0/0/0 unit 0 family inet sampling output
```

## Troubleshooting

### No BGP Data Visible

**Check NetFlow exports include BGP fields**:
```bash
# On ServiceRadar host, capture NetFlow packets
tcpdump -i any -n 'udp port 2055' -w /tmp/netflow.pcap

# Analyze with nfdump or similar tool to verify BGP IEs present
```

**Verify collector is processing BGP fields**:
```bash
# Check collector logs
docker logs serviceradar-flow-collector-mtls 2>&1 | grep -i bgp

# Should see: "Parsed BGP fields: as_path=[...], communities=[...]"
```

**Check database has BGP data**:
```sql
SELECT COUNT(*)
FROM platform.bgp_routing_info
WHERE timestamp >= NOW() - INTERVAL '1 hour';

-- Should return > 0 if data is flowing
```

### Missing AS Organization Names

AS organization names are resolved via Team Cymru DNS whois service:

**Test DNS resolution**:
```bash
dig +short TXT AS15169.asn.cymru.com
# Should return: "15169 | US | arin | 2000-03-30 | GOOGLE, US"
```

### Performance Issues

BGP queries use GIN indexes for fast array operations. If queries are slow:

**Check index usage**:
```sql
EXPLAIN ANALYZE
SELECT * FROM platform.bgp_routing_info
WHERE as_path @> ARRAY[64512]
  AND timestamp >= NOW() - INTERVAL '1 hour';

-- Should show "Index Scan using idx_bgp_routing_as_path"
```

**Vacuum and analyze**:
```sql
VACUUM ANALYZE platform.bgp_routing_info;
```

## Integration Examples

### Alert on Unexpected AS Path

Create a Zen rule to alert when traffic traverses unexpected ASes:

```yaml
name: "Unexpected Transit AS Detected"
stream: flows.raw.netflow
filter: |
  as_path contains [SUSPICIOUS_AS_NUMBER]
actions:
  - type: alert
    severity: warning
    message: "Traffic routing through unexpected AS: {{ as_path }}"
```

### Export to External SIEM

Query BGP data and forward to Splunk/Elastic:

```bash
# Hourly export of BGP topology
*/60 * * * * psql -h localhost -U postgres -d serviceradar -c \
  "COPY (SELECT * FROM platform.bgp_routing_info WHERE timestamp >= NOW() - INTERVAL '1 hour') TO STDOUT CSV HEADER" \
  | curl -X POST https://splunk.example.com/services/collector/event \
       -H "Authorization: Splunk YOUR-HEC-TOKEN" \
       --data-binary @-
```

### Grafana Dashboard

Query BGP metrics from Postgres datasource:

```sql
-- AS traffic over time
SELECT
  time_bucket('5 minutes', timestamp) as time,
  unnest(as_path) as as_number,
  SUM(total_bytes) as bytes
FROM platform.bgp_routing_info
WHERE timestamp >= NOW() - INTERVAL '$__interval'
GROUP BY time, as_number
ORDER BY time;
```

## Database Schema

**bgp_routing_info table**:
```sql
CREATE TABLE platform.bgp_routing_info (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  timestamp TIMESTAMPTZ NOT NULL,
  source_protocol TEXT NOT NULL,
  as_path INTEGER[] NOT NULL,
  bgp_communities INTEGER[],
  src_ip INET,
  dst_ip INET,
  total_bytes BIGINT DEFAULT 0,
  total_packets BIGINT DEFAULT 0,
  flow_count INTEGER DEFAULT 0,
  metadata JSONB,
  created_at TIMESTAMPTZ DEFAULT NOW()
);

-- TimescaleDB hypertable
SELECT create_hypertable('platform.bgp_routing_info', 'timestamp');

-- GIN indexes for array queries
CREATE INDEX idx_bgp_routing_as_path ON platform.bgp_routing_info USING GIN (as_path);
CREATE INDEX idx_bgp_routing_communities ON platform.bgp_routing_info USING GIN (bgp_communities);
```

## Further Reading

- [NetFlow Ingest Guide](./netflow.md) - Complete NetFlow/IPFIX documentation
- [SRQL Language Reference](./srql-language-reference.md) - Query syntax and operators
- [RFC 7012](https://www.rfc-editor.org/rfc/rfc7012.html) - IPFIX Protocol Specification
- [RFC 1997](https://www.rfc-editor.org/rfc/rfc1997.html) - BGP Communities Attribute
- [Team Cymru IP to ASN](https://www.team-cymru.com/ip-asn-mapping) - AS number lookup service
