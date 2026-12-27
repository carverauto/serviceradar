# SRQL cookbook (for MCP agents)

Copy-paste recipes. Replace hostnames, IPs, uids, and time windows. Grammar:
`serviceradar://srql/grammar`. Entity fields: `get_srql_catalog` with `entity`.

There is no cross-field `OR`. Do not write `(src_ip:x OR dst_ip:x)`.

## Anomaly episodes and evidence

```
in:anomaly_episodes status:open detector:drift time:last_7d sort:last_seen_at:desc limit:25
in:anomaly_transitions episode_uid:"example-episode" sort:observed_at:asc limit:50
in:events episode_uid:"example-episode" time:last_7d limit:50
in:events source_event_id:"00000000-0000-4000-8000-000000000001" time:last_7d limit:50
in:alerts event_id:"00000000-0000-4000-8000-000000000002" time:last_7d limit:50
```

Use the same episode UID for transitions and events. Compare opening and
clearing evidence. A heartbeat reports continuing state. Missing transition
history means the original trigger is unknown. Episode, transition and event
queries require `observability.events.view`.

An alert does not reference the anomaly event directly. The alert rule records
a separate fired event, and the alert's `event_id` is that fired event's `id`.
To reach the alert, pass each episode event's `id` as `source_event_id` to find
the fired events it triggered, then pass each fired event's `id` as the alert
`event_id` with alert read access. Allow for alert delivery delay in the time
windows. This finds direct triggers. A grouped alert may reference only one
contributing event, so an empty result cannot rule out related alerts.

## Devices

```
in:devices sort:last_seen:desc limit:25
in:devices first_seen:last_30d sort:first_seen:desc limit:200
in:devices hostname:%edge%
in:devices ip:10.20.0.0/16
in:devices vendor_name:Cisco sort:hostname:asc
in:devices vendor_name:"Axis Communications"
in:devices availability:unavailable sort:last_seen:desc
in:devices availability:unknown
in:devices agent_reachability:partial
in:devices availability_policy:violation
in:devices stats:count() as total by availability
in:devices discovery_sources:(armis)
in:devices metadata.integration_type:armis metadata.query_label:managed
in:devices stats:count() as total by type
in:devices stats:count() as total by vendor_name sort:total:desc
in:devices stats:count() as total by tags.gate limit:100
```

`time:` on devices still means last-seen. Newly added devices use `first_seen:`.

`availability:` (`available`, `unavailable`, `unknown`) is the canonical state the
device list sorts, counts and badges by, and the only field that can be `unknown`.
`is_available` keeps the device's last decided boolean, so an `unknown` device still
matches `is_available:true` or `is_available:false`. `agent_reachability:partial`
finds devices that some probing agents cannot reach; `availability_policy:violation`
finds devices reached by an agent that a composite check expects to be blocked.

## Identity reconciliation diagnostics

Explaining an inventory change: which devices are tombstoned, what merged into
what, whether an identifier is still real, and what a scheduled reconciliation
run actually did.

Prefer the task tools `trace_device_identity` and `explain_identity_reconciliation`
over composing these by hand; the recipes below are for the cases they do not
cover.

```
in:devices deleted:true sort:last_seen:desc limit:50
in:devices deleted:true hostname:%farm% limit:25
in:devices source_retired:true sort:last_seen:desc limit:50
in:merge_audit device_id:sr:<uuid> sort:created_at:desc limit:25
in:merge_audit chain:sr:<uuid> limit:50
in:merge_audit reason:duplicate_mac time:last_7d limit:50
in:device_revival_audit device_uid:sr:<uuid> limit:25
in:revivals time:last_24h sort:revived_at:desc limit:50
in:deleted_device_sightings acknowledged:false sort:last_seen_at:desc limit:50
in:deleted_device_sightings device_uid:sr:<uuid> limit:25
in:device_identifiers device_id:sr:<uuid> limit:100
in:device_identifiers identifier_type:mac value:001122334455 limit:25
in:device_identifiers device_id:sr:<uuid> matches_current_facts:false limit:50
in:identity_evidence_edges device:sr:<uuid> limit:100
in:identity_reconciliation_runs time:last_24h limit:25
in:identity_reconciliation_runs merge_cap_reached:true time:last_7d limit:25
in:dire_runs status:failed time:last_7d limit:25
in:dire_runs blocked_unchanged:>0 time:last_24h limit:25
in:identity_decisions device:sr:<uuid> limit:50
in:identity_decisions decision_kind:policy_block time:last_7d limit:50
in:deduplication_tasks status:open sort:last_decided_at:desc limit:50
in:deduplication_tasks device:sr:<uuid> limit:25
```

`in:devices deleted:true` returns tombstoned devices with `deleted_at`,
`deleted_by`, and `deleted_reason`. Plain `in:devices` hides them.

`in:deleted_device_sightings` lists what still finds a device an operator deleted:
one row per device and observer (`observer_kind` is `sweep`, `mapper`, `sync`,
`camera` or `agent`; `observer_ref` names which). The device stays deleted until an
operator restores it. `acknowledged:true` means an operator chose to keep the device deleted or added a new device at its address.

Plain `in:devices` also hides live devices marked `source_retired`: their source
retired every id they held and nothing else identifies them. The cleanup pass
soft-deletes them after a grace period, with `deleted_reason` `source_retired`.
`source_retired:true` lists them, and `include_retired:true` includes them.

`chain:` walks the merge graph in BOTH directions from one uid: `direction` is
`merged_into` (where this device went) or `merged_from` (what came into it), and
`depth` is hops from the seed. If `truncated` is true the chain hit its depth cap
and there is more; raise it with `depth:64`.

`matches_current_facts` on `in:device_identifiers` is the difference between an
identifier the owning device still reports and one that is only history. A merge
justified by a MAC whose `matches_current_facts` is false was justified by an old
fact.

`in:identity_evidence_edges` requires a `device:` seed and will refuse an
unseeded query -- it is a self-join across millions of identifier rows. `direct`
means the edge touches the seed; `direct:false` at `depth` 2 or more is
transitive connectivity, which is why the scheduled sweep refuses to merge
components larger than a pair. `cross_partition` flags an edge whose two devices
disagree on partition.

On a run that reports `merge_cap_reached:true`, the sweep stopped at its
configured `max_merges_configured` and more mergeable duplicates may remain for
the next run. `blocked_component_devices` lists the device uids of each component
it declined to merge; seed `in:identity_evidence_edges device:` with one of them
to see why.

`blocked_merges` counts the merges a merge guard refused, which are not errors.
A blocked component or refused pair whose evidence is unchanged since it was last
blocked is skipped rather than retried, and counted in `blocked_unchanged`; the
sweep evaluates it again once its evidence changes, or a day after it was last
evaluated.

`succession_merges` and `succession_reviews` count the records the run merged
into the record holding their source's new id, and the candidates it sent to
review instead. `successions_skipped` counts the candidates whose merge was
refused, had gone stale or failed, and `successions_deferred` those left for the
next run by `max_successions_configured`.

`in:identity_decisions` records every merge identity reconciliation refused,
declined or overrode instead of merging (`decision_kind` is `policy_block`,
`guard_block`, `source_block`, `alias_invalidated`, `ip_conflict`,
`source_override`, `component_block`, `source_id_reissued` or
`succession_review`; `reason` says which rule applied), and every source id it
retired or brought back (`source_id_retired`, `source_id_reactivated`). One row
per distinct decision; `occurrence_count` counts repeats. A block the sweep skips
while its evidence is unchanged is not counted again: a blocked component or pair
counts again when its evidence changes, or a day after it was last counted, not
on every run.

Each decision naming two or more devices opens or counts on one
`in:deduplication_tasks` row for that device set. `status` is `open` until an
operator merges the devices (`merged`, with `merged_into`), marks them distinct
(`distinct`; automatic merges of the pair are refused from then on) or dismisses
the task (`dismissed`). `device:` matches any task or decision naming that
device. Both entities are read-only.

## Sweep diagnostics

Declared sweep configuration plus its execution/result history. Requires
`networks.sweeps.view`. `in:sweep_results` is pruned at a 7-day retention
default -- an empty result on an older window means "outside the retention
window", not "no sweep activity"; query `in:sweep_coverage` for the daily
rollup, which survives much longer.

```
in:sweep_groups partition:default enabled:true
in:sweep_profiles name:%lab%
in:sweep_results device_id:<device-uid> time:last_24h sort:inserted_at:desc
in:sweep_results time:last_7d
in:sweep_results time:last_7d stats:count() as n by agent_id
in:sweep_coverage device_uid:<device-uid> time:last_90d sort:day:desc
in:sweep_executions sweep_group_id:<uuid> sort:started_at:desc
in:device_sweep_overlap device_uid:<device-uid>
in:device_sweep_overlap relationship:declared_not_observed
in:device_sweep_overlap device_uid:<device-uid> relationship:declared_and_observed
```

- `in:sweep_groups partition:default enabled:true` -- which sweep groups are
  enabled in a given partition, and what they are configured to scan.
- `in:sweep_profiles name:%lab%` -- find a scan profile (ports, timing,
  banner-grab settings) by name. Profiles flagged `admin_only` are excluded
  from this entity for every role, and `admin_only` is not an accepted filter
  field -- a profile absent here may still exist and be in use, so treat it as
  "restricted", not "no such profile".
- `in:sweep_results device_id:<device-uid> time:last_24h sort:inserted_at:desc`
  -- what did the last 24h of sweeps find for one device (open ports,
  reachability, per-host errors)?
- `in:sweep_results time:last_7d` -- every per-host sweep result within the
  retention window, across all devices.
- `in:sweep_results time:last_7d stats:count() as n by agent_id` -- count sweep
  host results per vantage-point agent across the 7-day retention window (`by`
  supports `agent_id`, `sweep_group_id`, `status`, and `device_id`; `sweep_coverage`
  also supports `stats:count() as n by agent_id,day` across `agent_id`,
  `sweep_group_id`, `device_uid`, and `day`).
- `in:sweep_coverage device_uid:<device-uid> time:last_90d sort:day:desc` --
  the daily coverage rollup for one device beyond the 7-day result window: how
  often it was scanned and available, day by day.
- `in:sweep_executions sweep_group_id:<uuid> sort:started_at:desc` -- the run
  history of one sweep group: status, duration, and host counts per run.
- `in:device_sweep_overlap device_uid:<device-uid>` -- where do sweep groups
  overlap on one device, and which of them are only claiming to sweep it? One
  row per (sweep group, agent) pairing, each labelled by `relationship`:
  `declared_and_observed` (the group targets the device and has produced
  coverage), `declared_not_observed` (the group's compiled target set names the
  device but no coverage row has ever come back for it) and
  `observed_not_declared` (coverage exists from a group whose current
  declaration no longer covers the device). More than one
  `declared_and_observed` row means several groups are sweeping the same
  device, which is how one group's result comes to overwrite another's.
- `in:device_sweep_overlap relationship:declared_not_observed` -- the fleet-wide
  alert list: every declaration that has produced nothing. This is the query
  that proves or kills "the group is configured for TCP but the device only
  reports ICMP". Results already lead with these rows without a `sort:` token,
  so add one only when you want a different order -- an explicit `sort:`
  replaces the alert-first default.
- Two things this entity deliberately refuses rather than silently mishandles: a
  time window (`time:last_24h`) is rejected, because the alert rows have no
  `last_seen_at` to bind a window to and applying one would delete exactly the
  rows you came for; and `admin_only` scanner profile identity is masked in the
  projection, so a NULL `scanner_profile_name`/`profile_id` means "restricted",
  not "the group has no profile" -- the row itself is never dropped, because the
  alert is the operator's business either way.

## Events and logs

```
in:events time:last_24h sort:time:desc limit:50
in:events time:last_24h severity_id:>3 sort:time:desc
in:events device_id:<device-uid> time:last_7d sort:time:desc
in:events message:%authentication% time:last_24h
in:logs service_name:serviceradar-core severity_text:error time:last_1h
in:logs severity_text:(error,warn) time:last_6h sort:timestamp:desc
in:logs body:%timeout% time:last_24h
in:logs trace_id:<trace-id> sort:timestamp:asc
in:logs time:last_24h stats:count() as total by severity_text
```

## NetFlow

```
in:flows time:last_1h stats:sum(bytes_total) as bytes by src_ip sort:bytes:desc limit:10
in:flows ip:8.8.8.8 time:last_24h sort:bytes_total:desc
in:flows cidr:203.0.113.0/24 time:last_24h stats:sum(bytes_total) as bytes by app
in:flows dst_ip:8.8.8.8 time:last_24h sort:bytes_total:desc
in:flows bytes_total:>10000000 time:last_1h sort:bytes_total:desc
in:flows dst_port:(443,8443) time:last_1h
in:flows time:last_24h port:22 sort:time:desc limit:50
in:flows src_cidr:10.0.0.0/8 time:last_1h sort:bytes_total:desc
in:flows tag:site:austin time:last_1h
in:flows time:last_1h stats:sum(bytes_total) as bytes by app sort:bytes:desc
in:flows time:last_6h bucket:5m agg:sum value_field:bytes_total
```

## Threat intel

```
in:threat_intel_matches source:alienvault_otx sort:evaluated_at:desc limit:100
in:threat_intel_matches observed_ip:198.51.100.10
in:flows threat_matched:true time:last_24h sort:time:desc limit:100
in:flows threat_indicator:"198.51.100.0/24" time:last_24h sort:time:desc limit:100
in:attributed_flows threat_source:alienvault_otx time:last_24h sort:time:desc limit:100
```

Current matches are cache memberships, not flow counts. Threat-aware `in:flows`
defaults to `time:last_24h` when `time:` is omitted. `threat_matched:`,
`threat_observed_ip:`, and `threat_severity:` read scalar columns through the
plain `cnpg_platform` catalog. `threat_indicator:`, `threat_source:`, and
`near:`/`src_near:`/`dst_near:` execute through `cnpg_platform.native_query(...)`
(exact PostGIS `ST_DWithin` spheroid semantics for proximity, PostgreSQL `cidr`
and `text[]` semantics for threat filters) and require StarRocks 4.2 or newer.

`ip:` / `port:` / `cidr:` / `tag:` match **either** endpoint. Directional forms
are `src_*` / `dst_*`. `port:22` is “SSH either direction”.

## Cameras

Returns only cameras the caller may view (`devices.cameras.view`, fleet-wide or by device group). Rows never include `source_url`, per-profile
`source_url_override`, or `metadata`. Field list:
[SRQL reference](https://docs.serviceradar.cloud/docs/srql-language-reference#camera_sources).

```
in:camera_sources viewable:true sort:display_name:asc
in:camera_sources availability:available vendor:ubiquiti
in:cameras group:"Gate B12" stats:"count() as total by availability_status"
```

## Latest value per asset

`agg:last` (alias `agg:latest`) keeps the newest raw sample in each bucket per
series, for gauges such as a position or a battery level. It is never read from
hourly rollups.

```
in:timeseries_metrics metric_name:drone.position.lat time:last_2m bucket:2m agg:last series:tags.asset_id
```

## Attributed flows and public endpoints

```
in:public_endpoints port:22 limit:50
in:public_endpoints ip:198.51.100.10
in:public_endpoints exposure_class:Gateway sort:ip:asc limit:50
in:attributed_flows time:last_24h ip:198.51.100.10 sort:time:desc limit:50
in:attributed_flows time:last_24h service_name:gitsrv-http sort:time:desc limit:50
in:attributed_flows time:last_24h port:22 sort:time:desc limit:50
in:attributed_flows time:last_1h process:gitea sort:time:desc limit:50
```

`in:attributed_flows port:22` can be empty while `in:flows port:22` is busy —
that means netflow saw SSH but process join did not. Not a broken `port:`.

## Composite checks

```
in:composite_results stats:count() as n by check,verdict
in:composite_results check:pci-isolation stats:count() as n by verdict
in:composite_results check:pci-isolation stats:"count() as n by input_key, input_value, input_stale"
```

Only `count()` is supported on composite_results. Do not group on `hostname`.

## BGP (BMP)

```
in:bmp_events time:last_24h sort:time:desc limit:50
in:bmp_events router_ip:10.42.68.85 time:last_24h sort:time:desc
in:bmp_events peer_ip:10.42.68.1 time:last_7d
in:bmp_events peer_asn:64512 time:last_24h
in:bmp_events prefix:%203.0.113.0% time:last_7d sort:time:desc
```

## Horizon Internet Weather, BGP, Zombies, and Multipath Paths

StarRocks-backed global internet weather, BGP anomaly, zombie route, multipath
ECMP/PMTUD hop trace, and ISP accountability entities. `in:horizon_outages`,
`in:horizon_bgp`, `in:horizon_zombies`, and `in:horizon_isp_accountability`
require `observability.events.view`; `in:horizon_paths` requires
`observability.traces.view`.

These entities are row-query tables and do **not** support `stats:` or
`bucket:`. For live IP, prefix, or ASN enrichment (CAIDA AS-org, MMDB geo/ASN,
cloud CIDR attribution, PeeringDB IXP, prefix tags, and RPKI ROA validation),
call the `horizon_intel_lookup` tool instead of SRQL.

### Corroborated Outages (`in:horizon_outages`)

```
in:horizon_outages status:active time:last_24h sort:time:desc limit:50
in:horizon_outages status:active severity:(critical,major) time:last_24h sort:avg_forwarding_loss_pct:desc limit:25
in:horizon_outages entity_type:asn origin_asn:13335 time:last_7d sort:time:desc limit:50
in:horizon_outages region:us-east corroborating_pop_count:>=3 time:last_24h limit:25
in:horizon_outages covering_prefix:198.51.100.0/24 time:last_7d limit:25
in:horizon_outages avg_synthetic_failure_pct:>=50 time:last_24h sort:corroborating_pop_count:desc limit:25
```

- Filter fields: `outage_id`, `status` (`active`, `resolved`, `cleared`),
  `severity` (`critical`, `major`, `minor`, `warning`), `entity_type` (`asn`,
  `prefix`, `region`, `provider`, `unknown`), `entity_key`, `region`,
  `covering_prefix`, `origin_asn`, `corroborating_pop_count`,
  `avg_forwarding_loss_pct`, `avg_synthetic_failure_pct`. Use
  `covering_prefix:` (not `prefix:`).
- Sort fields: `time`, `severity`, `status`, `corroborating_pop_count`,
  `avg_forwarding_loss_pct`.
- Returned rows also include `window_start_ms`, `window_end_ms`,
  `correlated_bgp_event_ids`, and `raw_data`.

### BGP Anomalies (`in:horizon_bgp`)

```
in:horizon_bgp time:last_24h sort:time:desc limit:50
in:horizon_bgp kind:(hijack,anomaly,watchlist) level:critical time:last_24h sort:time:desc limit:50
in:horizon_bgp kind:%leak% time:last_24h sort:time:desc limit:50
in:horizon_bgp rpki_status:%invalid% time:last_24h sort:time:desc limit:50
in:horizon_bgp prefix:198.51.100.0/24 time:last_7d sort:time:desc limit:50
in:horizon_bgp origin_asn:64512 time:last_24h sort:time:desc limit:50
in:horizon_bgp pathsense_band:unusual pathsense_score:>=0.75 time:last_24h sort:pathsense_score:desc limit:50
in:horizon_bgp kind:watchlist watchlist_id:<watchlist-id> time:last_24h limit:50
```

- Filter fields: `event_id`, `kind` (e.g. `hijack`, `route_leak`, `flap`,
  `anomaly`, `watchlist`; use `kind:%leak%` to match leak variants),
  `level` (`critical`, `warning`, `info`), `prefix`, `origin_asn`,
  `rpki_status` (e.g. `valid`, `invalid`, `invalid_asn`, `invalid_length`,
  `not_found`; use `rpki_status:%invalid%` to match all RPKI-invalid variants),
  `caida_leak_inference`, `watchlist_id`, `client_label`,
  `pathsense_score` (numeric, e.g. `>=0.75`; list syntax is rejected),
  `pathsense_band` (e.g. `unusual`, `typical`, `reference`, `uncalibrated`,
  `unscored`), `pathsense_model_date`.
- Sort fields: `time`, `kind`, `level`, `origin_asn`, `pathsense_score`.
- Returned rows also include `as_path` and `raw_data`.

### Stuck & Zombie Routes (`in:horizon_zombies`)

```
in:horizon_zombies status:active time:last_24h sort:divergence_pct:desc limit:50
in:horizon_zombies status:active is_beacon:false divergence_pct:>=25 time:last_24h sort:time:desc limit:50
in:horizon_zombies is_beacon:true time:last_7d sort:first_seen_at:desc limit:50
in:horizon_zombies prefix:203.0.113.0/24 time:last_7d limit:25
in:horizon_zombies origin_asn:64513 time:last_7d limit:25
```

- Filter fields: `episode_id`, `status` (`active`, `resolved`, `cleared`),
  `prefix`, `origin_asn`, `divergence_pct`, `is_beacon` (`true`/`false`,
  equality only — list syntax is rejected).
- Sort fields: `time`, `status`, `divergence_pct`, `first_seen_at`.
- Returned rows also include `withdrawn_peers`, `total_peers`,
  `stuck_peer_asns`, `first_seen_at`, `resolved_at`, and `raw_data`.

### Multipath Path DAG & Hop-by-Hop Traces (`in:horizon_paths`)

```
in:horizon_paths target_id:<target-id> time:last_1h sort:hop_ttl:asc limit:100
in:horizon_paths target_id:<target-id> pop_id:iad-1 round_id:<round-id> sort:hop_ttl:asc limit:64
in:horizon_paths mtu_blackhole_detected:true time:last_24h sort:time:desc limit:50
in:horizon_paths forwarding_loss_pct:>=5 time:last_6h sort:forwarding_loss_pct:desc limit:50
in:horizon_paths is_cloud:true cloud_provider:gcp time:last_6h sort:avg_rtt_ms:desc limit:50
in:horizon_paths asn:15169 avg_rtt_ms:>=50 time:last_6h sort:avg_rtt_ms:desc limit:50
```

- Filter fields: `round_id`, `target_id`, `pop_id`, `hop_ttl`, `hop_ip`,
  `router_alias_id`, `asn`, `as_org`, `is_cloud`, `cloud_provider`,
  `cloud_region`, `forwarding_loss_pct`, `avg_rtt_ms`, `mtu_blackhole_detected`.
- Sort fields: `time`, `hop_ttl`, `forwarding_loss_pct`, `avg_rtt_ms`.
- Returned rows also include `alias_confidence`, `effective_path_mtu`,
  `blackhole_hop_ttl`, and `raw_data`.

### Hourly ISP Accountability (`in:horizon_isp_accountability`)

```
in:horizon_isp_accountability time:last_24h sort:forwarding_loss_pct:desc limit:50
in:horizon_isp_accountability target_id:<target-id> time:last_24h sort:bucket_hour:desc limit:50
in:horizon_isp_accountability !first_blame_tier:healthy time:last_24h sort:bucket_hour:desc limit:50
in:horizon_isp_accountability asn:13335 time:last_7d sort:bucket_hour:desc limit:50
```

- Filter fields: `asn`, `as_org`, `target_id`, `forwarding_loss_pct`,
  `avg_rtt_ms`, `max_rtt_ms`, `mtu_blackhole_count`, `min_effective_mtu`,
  `active_outage_count`, `bgp_anomaly_count`, `bgp_zombie_count`,
  `first_blame_tier` (`bgp_hijack`, `bgp_route_leak`, `bgp_anomaly`,
  `bgp_zombie`, `active_outage`, `pmtud_blackhole`, `customer_lan`,
  `isp_transit`, `healthy`), `sample_count`.
- `time:` bounds `bucket_hour` (and prunes by `day`). Sort defaults to
  `bucket_hour:desc`.

## Metrics and alerts

```
in:devices availability:unavailable time:last_15m
in:timeseries_metrics metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" time:last_15m value:>90 sort:timestamp:desc
in:timeseries_metrics metric_type:"sysmon.disk" metric_name:"disk.used_percent" time:last_30m value:>85 sort:timestamp:desc
in:timeseries_metrics metric_type:"sysmon.memory" metric_name:"memory.used_percent" time:last_15m value:>90
in:logs severity_text:error time:last_5m stats:count() as errors
in:events severity_id:>3 time:last_5m stats:count() as critical_events
in:services available:false time:last_10m
in:interfaces device_ip:10.0.0.5 latest:true
in:interfaces oper_status:down latest:true
in:gateways is_healthy:false
in:snmp_metrics device_id:<device-uid> time:last_1h sort:timestamp:desc
in:alerts status:open sort:triggered_at:desc
in:otel_metrics is_slow:true time:last_1h sort:timestamp:desc
in:traces status_code:2 time:last_1h sort:timestamp:desc
```

## Vulnerability assessments

Assessment tables, not OCSF occurrence rows. When the answer has a `notice`,
vulnerabilities are not checked or the rows are old: tell the user, and do not
read missing rows as "no vulnerabilities".

```
in:cve_matches status:active assessment:confirmed disposition:affected kev:true sort:cvss_score:desc
in:cve_matches cve:CVE-2024-1234
in:cve_matches assessment:candidate
in:cve_matches status:resolved
in:cve_matches stats:count() as audit_rows
in:cve_matches status:active assessment:confirmed disposition:affected stats:count() as exposed
in:devices kev:true
in:endpoint_packages cve:CVE-2024-1234 current:true
```

`in:cve_matches` is an alias for stable device/package/CVE assessments. Row browsing includes confirmed, candidate, and
resolved states unless filtered; no active-only predicate is implicit. An
unqualified `stats:count()` counts persisted audit/state rows, not exposures.
Only `status:active assessment:confirmed disposition:affected` rows or counts
are actionable. `in:security_findings cve:` is the OCSF event stream
(occurrences), not the assessments. Installed software CPEs stay on
`in:endpoint_packages cpe:` / `rollup_stats:current_cpe_counts`. Do not use
`in:cpes`. Version-range evaluation is not done in SRQL; query matches for
exposure.

## Placeholders

Replace `<device-uid>`, `<trace-id>`, `<name>` with real values from a previous
`execute_srql` or `get_device` result. Do not leave the angle brackets in the query.

## Native add-on and WASM fleet health

Use `in:addon_fleet` for native assignments and health, `in:addon_statuses`
for native reports, and `in:plugin_fleet` for WASM assignments and runtime evidence.
See the [fleet recipes](https://docs.serviceradar.cloud/srql-cookbook#native-add-on-and-wasm-fleet-health)
and [fleet reference](https://docs.serviceradar.cloud/srql-language-reference#agent-extension-fleet-queries)
for queries, permissions, safe fields, freshness, and drift semantics.

## Unified Inside-to-Outside Graph Reasoning

Use the `topology_blast_radius` MCP tool (requires `observability.events.view`)
for bounded topology reasoning, split between Dgraph and Horizon:

- Dgraph (`blast_radius`, `multi_hop_trace`): bounded multi-hop traversal across
  internal devices, interfaces, and projected egress prefixes and upstream ASNs:
  - `mode: "blast_radius"`, `seed: "asn:64512"` (or `"198.51.100.0/24"`, `"sr:edge-01"`)
  - `mode: "multi_hop_trace"`, `seed: "sr:edge-01"`, `target: "asn:64512"`, `max_hops: 6`
- Horizon via `HorizonProxy` (`shared_fate_spofs`, `customer_cone`): scoped to
  the deployment's server-assembled egress scope, mapping returned ASNs back to
  internal devices. Returns `horizon_not_configured` when Horizon is
  unconfigured or `horizon_endpoint_unavailable` when the egress endpoints are
  unavailable; `customer_cone` requires `seed` to belong to the deployment's
  egress ASNs (otherwise `seed_outside_egress_scope`):
  - `mode: "shared_fate_spofs"`, `min_targets: 2`, `limit: 20`
  - `mode: "customer_cone"`, `seed: "64512"`, `max_hops: 4`

## Optional case and recommendation reads

Check the scoped catalog for each entity, field and mode before using these
examples. A cases grant alone does not make recommendations available.

- Latest case by identifier `in:cases case_id:example-42`
- Retained revisions `in:cases case_id:example-42 history:true time:last_7d`
- One recommendation revision `in:recommendations case_id:example-42 id:example-9 history:true revision:2 time:last_7d`
- Latest recommendations `in:recommendations confidence:>=0.8 limit:10`
- Latest counts `in:cases stats:"count() as n by status"`

An empty page does not establish why a record is absent.
