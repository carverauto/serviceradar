{{- /* Web-NG and Core have distinct publish grants for control-plane APIs. */ -}}
{{- define "serviceradar.natsPlatformUsers" -}}
{{- $zenRuleBucket := .zenRuleBucket -}}
{{- with .context -}}
{{- $webNg := default (dict) .Values.webNg -}}
{{- $webNgPluginStorage := default (dict) $webNg.pluginStorage -}}
{{- $pluginBucket := default "serviceradar_plugins" $webNgPluginStorage.jetstreamBucket -}}
{{- $fieldSurveyStore := default (dict) $webNg.fieldSurveyArtifactStore -}}
{{- $fieldSurveyBucket := default "serviceradar_fieldsurvey" $fieldSurveyStore.jetstreamBucket -}}
{{- /* Web-NG owns browser/API-facing object-store workflows such as plugin
     WASM/dashboard package imports and FieldSurvey artifacts, and it publishes
     the internal logs, OCSF events, and analytics signals that core code in
     this release emits, plus every subject a durable publish retry it runs may
     carry. It does not publish the notifications.* firehose. Do not reuse the
     core identity for this user. */}}
- user: "CN=serviceradar-web-ng,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "$O.{{ $pluginBucket }}.>"
      - "$JS.FC.OBJ_{{ $pluginBucket }}.>"
      - "$O.{{ $fieldSurveyBucket }}.>"
      - "$JS.FC.OBJ_{{ $fieldSurveyBucket }}.>"
      {{- /* Internal audit/onboarding logs, OCSF events and analytics signals
           that core code running inside the web-ng release publishes
           (AuditWriter from UI actions, inventory events,
           ObanFailureEventReporter, SignalPublisher). Without these the broker
           rejects the publish with a Permissions Violation and
           DurablePublishWorker retries it. */}}
      - "logs.internal.>"
      - "events.internal.>"
      - "signals.analytics.>"
      {{- /* Every other subject ServiceRadar.NATS.DurablePublish carries. A
           failed publish, and every publish made inside a transaction, becomes
           a DurablePublishWorker job on the :events Oban queue, which web-ng
           works as well as core, so whichever release picks the job up
           publishes it under its own identity. These stay on both identities:
           a subject granted only to core is denied each time the job lands
           here, and a job that exhausts its attempts that way is lost.
           - availability.transitions.device: the merged device availability
             history (Inventory.Availability.History), published by the
             Inventory.Availability.Transitions worker, itself on :events.
           - metrics.sweep.>: the per-host gauges core derives for leased
             sweeps (Edge.SweepHostMetrics), whose retries reach this queue. */}}
      - "availability.transitions.device"
      - "metrics.sweep.>"
      {{- /* Vantage provider RPC requests (ServiceRadarWebNG.Vantage.Client):
           capabilities, semantic_search, and frame_overlay request/reply calls.
           Replies arrive on _INBOX.>. */}}
      - "vantage.rpc.>"
      {{- if eq (include "serviceradar.recordingEvidenceEnabled" .) "true" }}
      - "integrity.rpc.evidence.capabilities.v1"
      {{- end }}
      {{- if eq (include "serviceradar.recordingEvidenceExportEnabled" .) "true" }}
      - "integrity.rpc.evidence.bundle.v1"
      {{- end }}
      {{- /* Zen rule bundles (Zen.RuleBucket). Saving a rule in web-ng writes
           its subject's bundle from web-ng, as core's reconcile does. */}}
      - "$KV.{{ $zenRuleBucket }}.>"
      - "$KV.serviceradar-gnmi-desired.>"
      - "serviceradar.control.gnmi.probe.*"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
  subscribe:
    allow:
      - "$O.{{ $pluginBucket }}.>"
      - "$O.{{ $fieldSurveyBucket }}.>"
      {{- /* Notification firehose (design D10): web-ng consumes it with a
           durable cursor so a reconnecting subscriber replays what it missed.
           Subscribe only - web-ng is not a firehose publisher. */}}
      - "notifications.>"
      {{- if eq (include "serviceradar.recordingEvidenceEnabled" .) "true" }}
      - "integrity.replies.coverage.v1.*"
      {{- end }}
      - "serviceradar.control.gnmi.probe_replies.*.*"
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
{{- /* Core platform service: manages JetStream streams/consumers, publishes
     normalized platform subjects, and uses request/reply inboxes. Flow
     attribution observations go out on flows.attribution.observations;
     nothing reads back through flow.attributed.*. */}}
- user: "CN=serviceradar-core,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US"
  publish:
    allow:
      - "flow.raw.>"
      - "flows.raw.>"
      - "flows.*.processed"
      - "logs.>"
      {{- /* Live tail copies of logs.internal.* (health/audit/jobs). web-ng is
           subscribe-only; core is the publisher. */}}
      - "live.logs.>"
      - "pdns.ocsf"
      - "pdns.ocsf.>"
      - "signals.analytics.>"
      - "events.>"
      - "config.>"
      {{- /* Notification firehose (design D10). Core is the only publisher;
           web-ng subscribes. New subject namespaces are denied by default, so
           omitting this does not surface as an error - every notification on
           the firehose is simply dropped. */}}
      - "notifications.>"
      {{- /* Ad-hoc scan results (AdhocScanResultHandler). Core republishes each
           row here and EventWriter persists it from the scan_results stream.
           Without this entry the plain publish is denied by the server and
           every result is dropped with no error on the publisher side. */}}
      - "scans.results.>"
      {{- /* MTR trace results (MtrResultPublisher). Core publishes; EventWriter
           persists them from the mtr_results stream. The publish waits for a
           PubAck, so a missing entry here fails loudly rather than dropping
           traces. */}}
      - "mtr.results.>"
      {{- /* Merged device availability history
           (Inventory.Availability.History). Core publishes one record per state
           change; EventWriter stores them from the events stream. The publish
           waits for a PubAck, so a missing entry retries the transition job.
           web-ng carries the same grant, since it works the same queue. */}}
      - "availability.transitions.device"
      {{- /* Flow process attribution observations
           (FlowAttribution.Observations). Core publishes them on the flows
           stream; EventWriter loads them into the warehouse. The publish waits
           for a PubAck, so a missing entry fails the admitted batch instead of
           dropping it. */}}
      - "flows.attribution.observations"
      {{- /* Flow attribution correlator health (FlowAttribution.PassMetrics), a
           metric envelope that EventWriter persists from the metrics stream. */}}
      - "metrics.flow_attribution"
      {{- /* Bounded ingestion lane envelopes from core. EventWriter owns
           persistence from the METRICS stream. */}}
      - "metrics.ingestion_lanes"
      {{- /* Warehouse load-failure counters (Analytics.StarRocks.LoadHealth).
           The publish waits for a PubAck, so a missing entry denies every
           sample and the broker logs a permissions violation. */}}
      - "metrics.event_writer.warehouse"
      {{- /* Agent metric batches republished from edge records
           (MetricsBatchProjection) onto the same subjects the gateway uses,
           metrics.<family>.<metric type>.<metric name>; a sweep summary is
           therefore metrics.sweep.sweep.<name>. The publish waits for a
           PubAck, so a missing entry redelivers the edge-record batch forever.
           One entry per family the projector accepts; a family that has not
           moved stays off this identity. */}}
      - "metrics.sysmon.>"
      - "metrics.snmp.>"
      {{- /* MetricsBatchProjection separates SNMP hardware and optical samples. */}}
      - "metrics.hardware.sensors"
      - "metrics.hardware.resources"
      - "metrics.optical.dom"
      - "metrics.icmp.>"
      - "metrics.rperf.>"
      - "metrics.mtr.>"
      - "metrics.sweep.>"
      {{- /* Plugin and add-on metric records republished from telemetry batch
           edge records (Projectors.TelemetryBatch) onto the subject the
           gateway's plugin metrics publisher uses. The publish waits for a
           PubAck, so a missing entry redelivers the telemetry batch forever. */}}
      - "metrics.timeseries.>"
      {{- /* OTLP relay chunks republished from edge records
           (Edge.Projectors.OtlpRelay) onto the canonical OTLP subjects.
           logs.otel is already covered by logs.> above. */}}
      - "otel.traces.raw"
      - "otel.metrics.raw"
      - "otel.metrics.derived"
      {{- /* Add-on records republished from edge records
           (Edge.Projectors.AddonRecord) into ADDON_RECORDS, one subject per
           add-on: addons.records.<addon_id>.v1. The publish waits for a
           PubAck. A missing entry is a publish denial, which dead-letters
           the record on its first delivery; a missing stream or a timeout
           redelivers it until the edge-record retry budget is spent, then
           dead-letters it. Either way the record is kept for an operator
           redrive. */}}
      - "addons.records.>"
      {{- if eq (include "serviceradar.cameraRecordingEventsEnabled" .) "true" }}
      - "camera.recording.blocks.v1"
      {{- end }}
      {{- if eq (include "serviceradar.auditEventsEnabled" .) "true" }}
      - "audit.changes.v1.>"
      - "audit.scope.v1"
      - "audit.capture.v1.status"
      {{- end }}
      {{- /* Exposure transitions and CVE/package dimensions, relayed from their
           outboxes into EXPOSURE_TRANSITIONS and EXPOSURE_DIMENSIONS, plus each
           relay's health metrics. Outbox publishes wait for a PubAck, so a
           missing entry leaves that outbox row and fires its age alert. */}}
      - "vulnerability.assessment.transitions.>"
      - "exposure.dimensions.cve"
      - "exposure.dimensions.package"
      {{- /* EXPOSURE_RECOVERY carries unfinished delivery copies and snapshot
           envelopes. Core publishes both. The deny below withholds purge and
           stream deletion; individual message deletion stays on the JetStream
           API allow. */}}
      - "exposure.delivery.recovery.>"
      - "telemetry.writer.exposure.load"
      - "$KV.SERVICERADAR_WRITER_SNAPSHOTS.>"
      - "$KV.SERVICERADAR_WRITER_LEASES.>"
      - "$KV.serviceradar_cutover.>"
      - "$O.SERVICERADAR_WRITER_PAYLOADS.>"
      - "$JS.FC.OBJ_SERVICERADAR_WRITER_PAYLOADS.>"
      - "exposure.snapshots.>"
      - "metrics.exposure_transitions"
      - "metrics.exposure_dimensions"
      {{- /* EventWriter's edge-record dead-letter (EdgeRecordDeadLetter) copies
           a record whose projection kept failing here and ACKs the source only
           after the PubAck, so a missing entry leaves the record retrying.
           Replay republishes it to the edge-record subject it came from. The
           deny below withholds purge and deletion of the dead-letter stream;
           deleting one replayed message stays on the JetStream API allow. */}}
      - "telemetry.edge-record-dlq.v1.bulk.>"
      - "telemetry.edge-record.v1.bulk.>"
      - "telemetry.edge-record-audit.v1.bulk.>"
      {{- /* Horizon WASI plugin topology snapshots (TelemetryBatch) and outage/BGP
           status updates (HorizonProjection) -> JetStream stream horizon_topology,
           consumed by HorizonTopologyConsumer in core. */}}
      - "serviceradar.horizon.>"
      {{- /* Zen rule bundles collectors follow (Zen.RuleBucket). Core creates
           the bucket through the JetStream API and writes each bundle here. */}}
      - "$KV.{{ $zenRuleBucket }}.>"
      - "$KV.serviceradar-gnmi-desired.>"
      - "serviceradar.control.gnmi.probe.*"
      - "$JS.API.>"
      - "$JS.*.API.STREAM.INFO.SNMP_TRAPS"
      - "$JS.*.API.STREAM.CREATE.SNMP_TRAPS"
      - "$JS.*.API.STREAM.INFO.KV_serviceradar-gnmi-desired"
      - "$JS.*.API.STREAM.CREATE.KV_serviceradar-gnmi-desired"
      - "$JS.*.API.STREAM.INFO.KV_gnmi_block_leases"
      - "$JS.*.API.STREAM.CREATE.KV_gnmi_block_leases"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny:
      - "$SYS.>"
      - "logs.normalized.>"
      - "$JS.API.STREAM.PURGE.EXPOSURE_RECOVERY"
      - "$JS.API.STREAM.DELETE.EXPOSURE_RECOVERY"
      - "$JS.API.STREAM.PURGE.TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"
      - "$JS.API.STREAM.DELETE.TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"
  subscribe:
    allow:
      - "flow.raw.>"
      - "flows.raw.>"
      - "flows.*.processed"
      - "logs.>"
      - "metrics.>"
      - "rum.beacons.>"
      - "pdns.ocsf"
      - "pdns.ocsf.>"
      - "signals.analytics.>"
      - "events.>"
      - "mqtt.events.>"
      - "config.>"
      - "inventory.k8s.>"
      - "trivy.report.>"
      - "vulnerability.assessment.transitions.>"
      - "exposure.dimensions.cve"
      - "exposure.dimensions.package"
      - "falco.>"
      - "serviceradar.horizon.>"
      - "notify.v1.>"
      - "serviceradar.telemetry_writer.heartbeat_delivery"
      - "serviceradar.telemetry_writer.seasonal"
      - "serviceradar.control.gnmi.credentials.redeem"
      - "serviceradar.control.gnmi.probe_replies.*.*"
      {{- /* Recording event replay requests
           (Camera.RecordingEventReplay). Core answers on the requester's
           inbox; only the recording-event forwarder may send them. */}}
      {{- if eq (include "serviceradar.cameraRecordingEventsEnabled" .) "true" }}
      - "camera.rpc.recording.replay.v1"
      {{- end }}
      - "$JS.API.>"
      - "$JS.ACK.>"
      - "_INBOX.>"
    deny: ["$SYS.>"]
{{- end -}}
{{- end -}}
