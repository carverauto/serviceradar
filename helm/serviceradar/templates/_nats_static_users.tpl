{{- /*
serviceradar.natsBuiltinUsers is the one definition of every built-in NATS client
identity and its permissions. It renders a YAML list; each entry names the
certificate subject the broker maps (`user`) and its `publish` and `subscribe`
blocks with `allow` and optional `deny` lists, using static NATS semantics: an
empty allow list permits every subject before deny applies. No block here
relies on that. An identity that may use every subject says `allow: [">"]`, and
an identity whose feature is off denies `>` in both directions;
templates/nats.yaml refuses to render any other empty allow list.

serviceradar.natsStaticUsers (templates/_nats_addon_records.tpl) completes it:
it applies the add-on record publish guard and appends the operator's
add-on record consumer identities.
Two consumers read that complete list, so they cannot drift apart:

  * templates/nats.yaml renders these users into the broker's static
    configuration (verify_and_map).
  * the `serviceradar-nats-static-users` ConfigMap carries the same list to
    core. With certificate authorization enabled the broker sends every one of
    these identities to core's authorization callout, and core grants an
    adopted infrastructure certificate that presents one of these subjects
    exactly this block (ServiceRadar.NATS.StaticIdentityGrants). A stored grant
    copied at adoption time therefore never goes stale when a release adds a
    subject here.

Add or change a built-in identity's subjects only here.
*/ -}}
{{- /* The media worker's NATS inbox prefix (SERVICERADAR_MEDIA_WORKER_NATS_INBOX_PREFIX).
     Its own JetStream API replies, pull deliveries and publish acknowledgements arrive
     under it, so its user subscribes to this prefix instead of the account-wide
     _INBOX.>, which also carries other services' JetStream deliveries. */ -}}
{{- define "serviceradar.mediaWorkerNatsInboxPrefix" -}}
_INBOX.media-worker
{{- end -}}

{{- define "serviceradar.gnmiCollectorNatsInboxPrefix" -}}
_INBOX.gnmi-collector
{{- end -}}

{{- define "serviceradar.natsBuiltinUsers" -}}
{{- $kvBucket := default "serviceradar-datasvc" .Values.kv.bucket -}}
{{- /* ServiceRadar.Observability.Zen.RuleBucket.bucket/0 and the collector's
     default [rules.nats] bucket. */ -}}
{{- $zenRuleBucket := "serviceradar-zen-rules" -}}
{{- $datasvc := default (dict) .Values.datasvc -}}
{{- $objectBucket := default "serviceradar-objects" $datasvc.objectBucket -}}
{{- $k8sInventory := default (dict) .Values.k8sInventory -}}
{{- $k8sInventoryNats := default (dict) $k8sInventory.nats -}}
{{- $k8sInventoryNodes := default (dict) $k8sInventory.nodes -}}
{{- $k8sInventoryNatsEnabled := and (default false $k8sInventory.enabled) (eq (default "nats" $k8sInventory.publishMode) "nats") -}}
{{- $k8sInventoryNodesEnabled := or (not (hasKey $k8sInventoryNodes "enabled")) $k8sInventoryNodes.enabled -}}
{{- $k8sInventorySubject := default "inventory.k8s.public_endpoints" $k8sInventoryNats.subject -}}
{{- $k8sInventoryStream := default "k8s_inventory" $k8sInventoryNats.stream -}}
{{- $flowCollector := default (dict) .Values.flowCollector -}}
{{- $flowCollectorConfig := default (dict) $flowCollector.config -}}
{{- $flowCollectorEnabled := default false $flowCollector.enabled -}}
{{- $flowCollectorStream := default "flows" $flowCollectorConfig.stream_name -}}
{{- $gnmiCollector := default (dict) .Values.gnmiCollector -}}
{{- $gnmiCollectorEnabled := default false $gnmiCollector.enabled -}}
{{- $gnmiPoolId := default "pool-core-01" $gnmiCollector.poolId -}}
{{- $gnmiCollectorInbox := printf "%s.%s" (include "serviceradar.gnmiCollectorNatsInboxPrefix" .) $gnmiPoolId -}}
{{- /* B-5 sub-issue 2: partition_id scopes the agent's config subjects. The
     top-level `.Values.partitionId` is the source of truth; agent.partitionId
     is honored as a fallback for releases that only set it under .agent. It
     MUST match SERVICERADAR_OTX_PARTITION on the core-elx runtime config. */ -}}
{{- $partitionId := coalesce .Values.partitionId (default (dict) .Values.agent).partitionId "default" }}
{{- $trapd := default (dict) .Values.trapd -}}
{{- $mibOperatorKvBucket := default "serviceradar-snmp-mibs" $trapd.mibOperatorKvBucket -}}
{{- $mibOperatorObjBucket := default "serviceradar-snmp-mibs-operator" $trapd.mibOperatorObjectBucket -}}
{{- /* The commercial Vantage addon's identities (serviceradar-vantage and its
     serviceradar-media-worker), both enabled by vantage.enabled. The stream and
     durable consumer names are fixed by the addon's worker; they are part of the
     documented camera media contract. */}}
{{- $vantageEnabled := eq (include "serviceradar.vantageEnabled" .) "true" }}
{{- $collectorEnrollmentEnabled := eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
{{- $telemetryWriterEnabled := eq (include "serviceradar.boolDefaultTrue" (list (default (dict) .Values.telemetryWriter) "enabled")) "true" }}
{{- $anomalyScorer := default (dict) .Values.anomalyScorer -}}
{{- $anomalyScorerEnabled := eq (include "serviceradar.boolDefaultTrue" (list $anomalyScorer "enabled")) "true" -}}
{{- $anomalyScorerMetricsStream := default "metrics" $anomalyScorer.metricsStream -}}
{{- $anomalyScorerLeaseBucket := default "anomaly_scorer_leases" $anomalyScorer.leaseBucket -}}
{{- $anomalyScorerSnapshotBucket := default "SERVICERADAR_WRITER_SNAPSHOTS" $anomalyScorer.snapshotBucket -}}
{{- $mediaJobsStream := "CAMERA_MEDIA_JOBS" }}
{{- $mediaResultsStream := "CAMERA_MEDIA_RESULTS" }}
{{- $mediaLiveConsumer := "camera_visual_index_worker_v1_live" }}
{{- $mediaBackfillConsumer := "camera_visual_index_worker_v1_backfill" }}
{{- $mediaWorkerInbox := include "serviceradar.mediaWorkerNatsInboxPrefix" . }}
{{- /* logs.normalized.> carries log batches the log collector has already
     normalized, which EventWriter stores without running Zen rules. Only the
     log collector may publish there, so every identity whose allow list would
     otherwise cover it, including one whose allow list is empty in some
     rendering, denies it. */}}
- user: "CN=serviceradar-tools,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow: [">"]
    deny: ["logs.normalized.>", "traps.snmp.v1.>"]
  subscribe:
    allow: [">"]
{{ include "serviceradar.natsPlatformUsers" (dict "context" . "zenRuleBucket" $zenRuleBucket) }}
{{- /* Agent gateway is the authenticated edge ingress for agent gRPC
     telemetry: durable edge records (primary, audit and security-quarantine
     routes; the pipeline is always on, so these are unconditional), sysmon/SNMP
     status metrics and relayed OTLP chunks. It is not a
     general NATS producer and cannot publish flow attribution, trap/syslog
     logs, or events. metrics.agent_gateway carries the gateway's own core-call
     latency and status-buffer depth (RuntimeMetrics). It waits for a PubAck,
     so without this entry every sample is denied and times out. */}}
- user: "CN=serviceradar-agent-gateway,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "telemetry.edge-record.v1.bulk.>"
      - "telemetry.edge-record-audit.v1.bulk.>"
      - "telemetry.edge-record-security-quarantine.v1.bulk.>"
      - "metrics.sysmon.>"
      - "metrics.snmp.>"
      - "metrics.icmp.>"
      - "metrics.mtr.>"
      - "metrics.rperf.>"
      - "metrics.sweep.>"
      - "metrics.timeseries.>"
      - "metrics.agent_gateway"
      - "otel.traces.raw"
      - "otel.metrics.raw"
      - "otel.metrics.derived"
      - "logs.otel"
      - "$JS.API.>"
    deny: ["$SYS.>", "flow.attributed.>", "events.>", "logs.syslog", "logs.syslog.>", "logs.snmp", "logs.snmp.>"]
  subscribe:
    allow: [">"]
    deny: ["$SYS.>", "flow.attributed.>", "flow.host-slice.>"]
{{- /* Datasvc query-side service: reads catalog events/config and object/KV
     state. Attributed flows are queried from CNPG, not a flow.attributed.* NATS
     read-back stream. */}}
- user: "CN=serviceradar-datasvc,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "events.>"
      - "config.>"
      - "$KV.{{ $kvBucket }}.>"
      - "$O.{{ $objectBucket }}.>"
      - "$JS.FC.OBJ_{{ $objectBucket }}.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
  subscribe:
    allow:
      - "events.>"
      - "config.>"
      - "$KV.{{ $kvBucket }}.>"
      - "$O.{{ $objectBucket }}.>"
      - "$JS.FC.OBJ_{{ $objectBucket }}.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
{{- /* Agent (B-5 subject-scoping): emits sweep/discovery events and consumes
     config for its partition. Denied from flow.attributed.> (attribution is
     core's responsibility) and $SYS.>. */}}
- user: "CN=serviceradar-agent,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "events.>"
      - "logs.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>", "flow.attributed.>", "logs.normalized.>"]
  subscribe:
    allow:
      - "config.agent.>"
      - "config.{{ $partitionId }}.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>", "flow.attributed.>", "flow.host-slice.>"]
{{- if not $collectorEnrollmentEnabled }}
{{- /* The log collector publishes syslog, OTLP and RUM into the events stream,
     which its syslog and OTLP outputs create, inspect and update, and follows
     its Zen ruleset in the rule bucket. Reading and watching that bucket takes
     its stream info, a direct get of the key, an ordered push consumer the
     client creates (and deletes when it recreates one) on the bucket's stream,
     and replies to that consumer's flow control. Every JetStream API grant
     names the events stream or the rule bucket's, so the collector reaches no
     other stream or key-value data. Replies arrive on _INBOX. */}}
- user: "CN=serviceradar-log-collector,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "logs.normalized.syslog"
      - "otel.>"
      - {{ include "serviceradar.otelLogsSubject" . | quote }}
      - "rum.beacons.>"
      - "metrics.rum.>"
      - "config.rum.policy.snapshot"
      - "$JS.API.STREAM.INFO.events"
      - "$JS.API.STREAM.CREATE.events"
      - "$JS.API.STREAM.UPDATE.events"
      - "$JS.API.STREAM.INFO.KV_{{ $zenRuleBucket }}"
      - "$JS.API.DIRECT.GET.KV_{{ $zenRuleBucket }}.>"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $zenRuleBucket }}"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $zenRuleBucket }}.>"
      - "$JS.API.CONSUMER.DELETE.KV_{{ $zenRuleBucket }}.>"
      - "$JS.FC.KV_{{ $zenRuleBucket }}.>"
  subscribe:
    allow: ["config.rum.policy.updates", "_INBOX.>"]
- user: "CN=serviceradar-otel,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow: ["otel.>", {{ include "serviceradar.otelLogsSubject" . | quote }}, "rum.beacons.>", "metrics.rum.>", "config.rum.policy.snapshot", "$JS.API.>"]
  subscribe:
    allow: ["config.rum.policy.updates", "$JS.API.>", "_INBOX.>"]
- user: "CN=serviceradar-trapd,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "traps.snmp.v1.{{ include "serviceradar.trapPartitionToken" $partitionId }}.*"
      - "metrics.trapd.>"
      - "$JS.API.STREAM.INFO.KV_{{ $mibOperatorKvBucket }}"
      - "$JS.API.DIRECT.GET.KV_{{ $mibOperatorKvBucket }}.>"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $mibOperatorKvBucket }}"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $mibOperatorKvBucket }}.>"
      - "$JS.API.CONSUMER.DELETE.KV_{{ $mibOperatorKvBucket }}.>"
      - "$JS.FC.KV_{{ $mibOperatorKvBucket }}.>"
      - "$JS.API.STREAM.INFO.OBJ_{{ $mibOperatorObjBucket }}"
      - "$JS.API.STREAM.MSG.GET.OBJ_{{ $mibOperatorObjBucket }}"
      - "$JS.API.DIRECT.GET.OBJ_{{ $mibOperatorObjBucket }}.>"
      - "$JS.API.CONSUMER.CREATE.OBJ_{{ $mibOperatorObjBucket }}"
      - "$JS.API.CONSUMER.CREATE.OBJ_{{ $mibOperatorObjBucket }}.>"
      - "$JS.API.CONSUMER.DELETE.OBJ_{{ $mibOperatorObjBucket }}.>"
      - "$JS.FC.OBJ_{{ $mibOperatorObjBucket }}.>"
  subscribe:
    allow: ["_INBOX.>"]
- user: "CN=serviceradar-flow-collector,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $flowCollectorEnabled }}
    allow: ["flows.raw.>", "flow.host-slice.>", "$JS.API.STREAM.INFO.{{ $flowCollectorStream }}", "$JS.API.STREAM.CREATE.{{ $flowCollectorStream }}", "$JS.API.STREAM.UPDATE.{{ $flowCollectorStream }}", "$JS.API.STREAM.INFO.events", "$JS.API.STREAM.UPDATE.events"]
    deny: ["logs.normalized.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $flowCollectorEnabled }}
    allow: ["_INBOX.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
- user: "CN=serviceradar-netflow-collector,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $flowCollectorEnabled }}
    allow: ["flows.raw.>", "$JS.API.STREAM.INFO.{{ $flowCollectorStream }}", "$JS.API.STREAM.CREATE.{{ $flowCollectorStream }}", "$JS.API.STREAM.UPDATE.{{ $flowCollectorStream }}", "$JS.API.STREAM.INFO.events", "$JS.API.STREAM.UPDATE.events"]
    deny: ["logs.normalized.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $flowCollectorEnabled }}
    allow: ["_INBOX.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
- user: "CN=serviceradar-bmp-collector,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "arancini.updates.>"
      - "arancini.peers.>"
      - "arancini.routers.>"
      - "$JS.API.STREAM.INFO.ARANCINI_CAUSAL"
      - "$JS.API.STREAM.CREATE.ARANCINI_CAUSAL"
      - "$JS.API.STREAM.UPDATE.ARANCINI_CAUSAL"
  subscribe:
    allow: ["_INBOX.>"]
{{- end }}
- user: "CN=serviceradar-gnmi-collector,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $gnmiCollectorEnabled }}
    allow:
      - "metrics.v1.*.gnmi.>"
      - "metrics.optical.dom"
      - "events.ocsf.gnmi.v1"
      - "serviceradar.control.gnmi.credentials.redeem"
      - "serviceradar.control.gnmi.probe_replies.{{ $gnmiPoolId }}.*"
      - "$KV.gnmi_block_leases.pool.{{ $gnmiPoolId }}.block.*"
      - "$KV.gnmi_block_leases.pool.{{ $gnmiPoolId }}.presence.*"
      - "$JS.API.STREAM.INFO.KV_gnmi_block_leases"
      - "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.{{ $gnmiPoolId }}.block.*"
      - "$JS.API.DIRECT.GET.KV_gnmi_block_leases.$KV.gnmi_block_leases.pool.{{ $gnmiPoolId }}.presence.*"
      - "$JS.API.STREAM.INFO.KV_serviceradar-gnmi-desired"
      - "$JS.API.DIRECT.GET.KV_serviceradar-gnmi-desired.$KV.serviceradar-gnmi-desired.pool.{{ $gnmiPoolId }}.target.*"
      - "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired"
      - "$JS.API.CONSUMER.CREATE.KV_serviceradar-gnmi-desired.>"
      - "$JS.API.CONSUMER.DELETE.KV_serviceradar-gnmi-desired.>"
      - "$JS.FC.KV_serviceradar-gnmi-desired.>"
    deny:
      - "logs.normalized.>"
      - "$KV.serviceradar-gnmi-desired.>"
      - "$JS.API.STREAM.CREATE.>"
      - "$JS.API.STREAM.UPDATE.>"
      - "$JS.API.STREAM.DELETE.>"
      - "$JS.API.STREAM.PURGE.>"
      - "$SYS.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $gnmiCollectorEnabled }}
    allow:
      - "serviceradar.control.gnmi.probe.{{ $gnmiPoolId }}"
      - "{{ $gnmiCollectorInbox }}.>"
    deny: ["$SYS.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
{{- /* Standalone Rust telemetry writer (openspec add-rust-telemetry-writer):
     bind-only consumption of reconciled durables, acknowledgements, candidates,
     state inputs, dead letters (including edge-record DLQ), add-on records,
     relayed OTLP chunks, Horizon status updates, flush notifications, and
     writer health/metrics. No stream management and no durable consumer
     management. The only writes to KV are block leases in
     telemetry_block_leases; the only consumers it may create are the ephemeral
     ordered consumers that watch the snapshot manifest bucket and read snapshot
     payload objects. */}}
- user: "CN=serviceradar-telemetry-writer,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $telemetryWriterEnabled }}
    allow:
      - "alerts.candidates.v1.>"
      - "state.v1.>"
      - "notify.v1.>"
      - "telemetry.dlq.v1.>"
      - "telemetry.edge-record-dlq.v1.>"
      - "addons.records.*.v1"
      - "serviceradar.horizon.outages.*"
      - "serviceradar.horizon.bgp.*"
      - "metrics.event_writer.>"
      - "metrics.ingestion_lanes"
      - "serviceradar.telemetry_writer.health.>"
      - "serviceradar.telemetry_writer.seasonal"
      - "_INBOX.>"
      - "$KV.telemetry_block_leases.>"
      - "$JS.API.STREAM.INFO.>"
      - "$JS.API.STREAM.MSG.GET.KV_telemetry_block_leases"
      - "$JS.API.STREAM.MSG.GET.KV_serviceradar_cutover"
      - "$JS.API.STREAM.MSG.GET.KV_SERVICERADAR_WRITER_SNAPSHOTS"
      - "$JS.API.STREAM.MSG.GET.OBJ_SERVICERADAR_WRITER_PAYLOADS"
      - "$JS.API.CONSUMER.INFO.>"
      - "$JS.API.CONSUMER.MSG.NEXT.>"
      - "$JS.API.CONSUMER.CREATE.KV_SERVICERADAR_WRITER_SNAPSHOTS"
      - "$JS.API.CONSUMER.CREATE.KV_SERVICERADAR_WRITER_SNAPSHOTS.>"
      - "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS"
      - "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.API.DIRECT.GET.>"
      - "$JS.FC.KV_SERVICERADAR_WRITER_SNAPSHOTS.>"
      - "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.ACK.>"
    deny:
      - "$JS.API.STREAM.CREATE.>"
      - "$JS.API.STREAM.UPDATE.>"
      - "$JS.API.STREAM.DELETE.>"
      - "$JS.API.STREAM.PURGE.>"
      - "$JS.API.CONSUMER.DURABLE.CREATE.>"
      - "$JS.API.CONSUMER.DELETE.>"
      - "$SYS.>"
      - "logs.normalized.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $telemetryWriterEnabled }}
    allow:
      - "telemetry.writer.exposure.load"
      - "_INBOX.>"
    deny:
      - "$SYS.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
{{- /* Standalone Rust gNMI JetStream anomaly scorer (openspec
     add-gnmi-jetstream-anomaly-scoring): bind-only pull consumption of the
     per-block gNMI durables on stream metrics, read-only watch of writer
     snapshots (KV_SERVICERADAR_WRITER_SNAPSHOTS / OBJ_SERVICERADAR_WRITER_PAYLOADS),
     read/write/CAS block leases in KV_anomaly_scorer_leases, and prediction
     publishing onto signals.analytics.predictions.v1.*.edge.>. No stream or
     durable consumer management, and no writes to snapshot buckets. */}}
- user: "CN=serviceradar-anomaly-scorer,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $anomalyScorerEnabled }}
    allow:
      - "signals.analytics.predictions.v1.*.edge.>"
      - "$KV.{{ $anomalyScorerLeaseBucket }}.>"
      - "$JS.API.STREAM.INFO.KV_{{ $anomalyScorerLeaseBucket }}"
      - "$JS.API.STREAM.MSG.GET.KV_{{ $anomalyScorerLeaseBucket }}"
      - "$JS.API.DIRECT.GET.KV_{{ $anomalyScorerLeaseBucket }}.>"
      - "$JS.API.STREAM.INFO.KV_{{ $anomalyScorerSnapshotBucket }}"
      - "$JS.API.STREAM.MSG.GET.KV_{{ $anomalyScorerSnapshotBucket }}"
      - "$JS.API.DIRECT.GET.KV_{{ $anomalyScorerSnapshotBucket }}.>"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $anomalyScorerSnapshotBucket }}"
      - "$JS.API.CONSUMER.CREATE.KV_{{ $anomalyScorerSnapshotBucket }}.>"
      - "$JS.API.CONSUMER.DELETE.KV_{{ $anomalyScorerSnapshotBucket }}.>"
      - "$JS.FC.KV_{{ $anomalyScorerSnapshotBucket }}.>"
      - "$JS.API.STREAM.INFO.OBJ_SERVICERADAR_WRITER_PAYLOADS"
      - "$JS.API.STREAM.MSG.GET.OBJ_SERVICERADAR_WRITER_PAYLOADS"
      - "$JS.API.DIRECT.GET.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS"
      - "$JS.API.CONSUMER.CREATE.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.API.CONSUMER.DELETE.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.API.STREAM.INFO.{{ $anomalyScorerMetricsStream }}"
      - "$JS.API.CONSUMER.INFO.{{ $anomalyScorerMetricsStream }}.*"
      - "$JS.API.CONSUMER.MSG.NEXT.{{ $anomalyScorerMetricsStream }}.*"
      - "$JS.ACK.{{ $anomalyScorerMetricsStream }}.>"
      - "$JS.ACK.*.*.{{ $anomalyScorerMetricsStream }}.>"
    deny:
      - "$KV.{{ $anomalyScorerSnapshotBucket }}.>"
      - "$O.SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.API.STREAM.CREATE.>"
      - "$JS.API.STREAM.UPDATE.>"
      - "$JS.API.STREAM.DELETE.>"
      - "$JS.API.STREAM.PURGE.>"
      - "$JS.API.CONSUMER.DURABLE.CREATE.>"
      - "$JS.API.CONSUMER.DELETE.{{ $anomalyScorerMetricsStream }}.>"
      - "logs.normalized.>"
      - "$SYS.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $anomalyScorerEnabled }}
    allow:
      - "_INBOX.>"
    deny:
      - "$SYS.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
- user: "CN=serviceradar-falcosidekick,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow: ["falco.>", "$JS.API.STREAM.INFO.falco_events", "$JS.API.STREAM.CREATE.falco_events", "$JS.API.>"]
  subscribe:
    allow: ["$JS.API.>", "_INBOX.>"]
{{- if not $collectorEnrollmentEnabled }}
- user: "CN=serviceradar-trivy-sidecar,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow: ["trivy.report.>", "$JS.API.STREAM.INFO.trivy_reports", "$JS.API.STREAM.CREATE.trivy_reports", "$JS.API.STREAM.UPDATE.trivy_reports"]
  subscribe:
    allow: ["_INBOX.>"]
- user: "CN=serviceradar-k8s-inventory,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $k8sInventoryNatsEnabled }}
    allow:
      - {{ $k8sInventorySubject | quote }}
      {{- if $k8sInventoryNodesEnabled }}
      - "inventory.k8s.nodes"
      {{- end }}
      - "$JS.API.STREAM.INFO.{{ $k8sInventoryStream }}"
      - "$JS.API.STREAM.CREATE.{{ $k8sInventoryStream }}"
      - "$JS.API.STREAM.UPDATE.{{ $k8sInventoryStream }}"
    deny: ["logs.normalized.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $k8sInventoryNatsEnabled }}
    allow: ["_INBOX.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
{{- end }}
{{- /* The Vantage addon's media worker creates its jobs and results streams if
     they are missing, creates and pulls its two durable job consumers,
     acknowledges their deliveries, publishes results and its own metrics
     snapshot, and answers text-embedding requests. Every JetStream API grant
     names its own stream or consumer, so it cannot read, purge or delete
     anything else. Everything addressed to the worker arrives under its own
     inbox prefix, the only inbox it may subscribe to. Publishing to _INBOX.>
     remains: an embedding reply goes to the requester's reply subject. */}}
- user: "CN=serviceradar-media-worker,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $vantageEnabled }}
    allow:
      - "media.results.visual_index.v1"
      - "telemetry.media_worker.metrics.v1"
      - "$JS.API.STREAM.INFO.{{ $mediaJobsStream }}"
      - "$JS.API.STREAM.CREATE.{{ $mediaJobsStream }}"
      - "$JS.API.STREAM.INFO.{{ $mediaResultsStream }}"
      - "$JS.API.STREAM.CREATE.{{ $mediaResultsStream }}"
      - "$JS.API.CONSUMER.INFO.{{ $mediaJobsStream }}.{{ $mediaLiveConsumer }}"
      - "$JS.API.CONSUMER.INFO.{{ $mediaJobsStream }}.{{ $mediaBackfillConsumer }}"
      - "$JS.API.CONSUMER.CREATE.{{ $mediaJobsStream }}.{{ $mediaLiveConsumer }}.media.jobs.visual_index.v1"
      - "$JS.API.CONSUMER.CREATE.{{ $mediaJobsStream }}.{{ $mediaBackfillConsumer }}.media.jobs.visual_index.backfill.v1"
      - "$JS.API.CONSUMER.MSG.NEXT.{{ $mediaJobsStream }}.{{ $mediaLiveConsumer }}"
      - "$JS.API.CONSUMER.MSG.NEXT.{{ $mediaJobsStream }}.{{ $mediaBackfillConsumer }}"
      - "$JS.ACK.{{ $mediaJobsStream }}.{{ $mediaLiveConsumer }}.>"
      - "$JS.ACK.{{ $mediaJobsStream }}.{{ $mediaBackfillConsumer }}.>"
      - "_INBOX.>"
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $vantageEnabled }}
    allow: ["media.rpc.visual_text_embed.v1.>", "{{ $mediaWorkerInbox }}.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
{{- /* Vantage provider (serviceradar-vantage): serves web-ng RPC requests on
     vantage.rpc.>, dispatches visual-index jobs and text-embedding requests to
     the media worker, and consumes visual-index results via JetStream. Records
     point-of-sale activity as events on events.vantage.pos.<type>. Active when
     vantage.enabled is true. */}}
- user: "CN=serviceradar-vantage,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    {{- if $vantageEnabled }}
    allow:
      - "_INBOX.>"
      - "media.rpc.visual_text_embed.v1.>"
      - "media.jobs.visual_index.>"
      - "vantage.events.stream_metadata.v1"
      - "events.vantage.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
    deny: ["$SYS.>", "logs.normalized.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
  subscribe:
    {{- if $vantageEnabled }}
    allow:
      - "vantage.rpc.>"
      - "media.results.visual_index.>"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
    {{- else }}
    allow: []
    deny: [">"]
    {{- end }}
- user: "O=ServiceRadar"
  publish:
    allow: [">"]
    deny: ["logs.normalized.>", "traps.snmp.v1.>"]
  subscribe:
    allow: [">"]
{{- end -}}

{{- /*
serviceradar.natsSubjectArray renders a list of subjects as a NATS
configuration array on one line. The server configuration is written by an
unquoted shell heredoc, so `$` is escaped for the shell.
*/ -}}
{{- define "serviceradar.natsSubjectArray" -}}
[{{- range $i, $subject := . -}}{{- if $i }}, {{ end -}}"{{ replace "$" "\\$" $subject }}"{{- end -}}]
{{- end -}}
