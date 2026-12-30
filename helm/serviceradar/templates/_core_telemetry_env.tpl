{{/* Core coordinates the JetStream streams that feed the Rust telemetry writer. */}}
{{- define "serviceradar.core.streamsEnv" -}}
{{- $coreVals := default (dict) .Values.core }}
        - name: OTEL_LOGS_SUBJECT
          value: {{ include "serviceradar.otelLogsSubject" . | quote }}
        - name: AGENT_GATEWAY_OTLP_RELAY_LOGS_SUBJECT
          value: {{ include "serviceradar.otelLogsSubject" . | quote }}
        # Divide the Core Stream Load limit across Core replicas.
        - name: SERVICERADAR_CORE_REPLICAS
          value: {{ default 1 $coreVals.replicas | quote }}
        {{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) .Values.telemetryWriter) "enabled")) "true" }}
        - name: TELEMETRY_WRITER_ENABLED
          value: "true"
        - name: SERVICERADAR_NATS_JETSTREAM_PROFILE
          value: {{ default "small" (default (dict) (default (dict) .Values.nats).jetstream).profile | quote }}
        - name: SERVICERADAR_NATS_REPLICAS
          value: {{ default 3 (default (dict) .Values.nats).replicas | quote }}
        {{- end }}
        {{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) .Values.anomalyScorer) "enabled")) "true" }}
        - name: ANOMALY_SCORER_ENABLED
          value: "true"
        {{- end }}
        {{- /* JetStream reservations the chart budget counted (serviceradar.jetstreamBudget):
             every stream Core creates, the initial limits for the
             collector-owned events, flows and ARANCINI_CAUSAL streams (used until a
             collector claims the stream), and core's threat-intel object store. */}}
        {{- $coreJs := (include "serviceradar.jetstreamBudget" . | fromJson).sizes }}
        - name: SERVICERADAR_CAMERA_RECORDING_EVENTS_ENABLED
          value: {{ include "serviceradar.cameraRecordingEventsEnabled" . | quote }}
        {{- with $coreJs.cameraRecordingEvents }}
        - name: SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_BYTES
          value: {{ .maxBytes | quote }}
        - name: SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_REPLICAS
          value: {{ .replicas | quote }}
        {{- $maxAgeValue := $.Values.cameraRecordingEvents.maxAge }}
        {{- if not (kindIs "invalid" $maxAgeValue) }}
        {{- /* Core reads whole seconds, or days with a d suffix. A number from a
             values file arrives as a float, so render a whole one as an integer
             and leave a fractional one for the format check to refuse. */}}
        {{- $wholeFloat := and (kindIs "float64" $maxAgeValue) (eq $maxAgeValue (float64 (int64 $maxAgeValue))) }}
        {{- $maxAge := ternary (int64 $maxAgeValue) $maxAgeValue $wholeFloat | toString }}
        {{- if not (regexMatch "^[1-9][0-9]{0,9}d?$" $maxAge) }}
        {{- fail "cameraRecordingEvents.maxAge must be whole seconds or days with a d suffix, such as 45d" }}
        {{- end }}
        {{- $maxAgeSeconds := ternary (mul (int64 (trimSuffix "d" $maxAge)) 86400) (int64 $maxAge) (hasSuffix "d" $maxAge) }}
        {{- if lt $maxAgeSeconds 120 }}
        {{- fail "cameraRecordingEvents.maxAge must be at least 120 seconds, the stream's duplicate window" }}
        {{- end }}
        {{- if gt $maxAgeSeconds 9223372036 }}
        {{- fail "cameraRecordingEvents.maxAge must be at most 9223372036 seconds (106751d), the longest age JetStream holds" }}
        {{- end }}
        - name: SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE
          value: {{ $maxAge | quote }}
        {{- end }}
        {{- end }}
        - name: SERVICERADAR_AUDIT_EVENTS_ENABLED
          value: {{ include "serviceradar.auditEventsEnabled" . | quote }}
        {{- if eq (include "serviceradar.auditEventsEnabled" .) "true" }}
        {{- $auditSources := default (list) (default (dict) $.Values.auditEvents).sources }}
        - name: SERVICERADAR_AUDIT_EVENTS_SOURCES
          value: {{ join "," $auditSources | quote }}
        {{- with $coreJs.auditEvents }}
        - name: SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_BYTES
          value: {{ .maxBytes | quote }}
        - name: SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_REPLICAS
          value: {{ .replicas | quote }}
        {{- $auditMaxAgeValue := (default (dict) $.Values.auditEvents).maxAge }}
        {{- if not (kindIs "invalid" $auditMaxAgeValue) }}
        {{- $auditWholeFloat := and (kindIs "float64" $auditMaxAgeValue) (eq $auditMaxAgeValue (float64 (int64 $auditMaxAgeValue))) }}
        {{- $auditMaxAge := ternary (int64 $auditMaxAgeValue) $auditMaxAgeValue $auditWholeFloat | toString }}
        {{- if not (regexMatch "^[1-9][0-9]{0,9}d?$" $auditMaxAge) }}
        {{- fail "auditEvents.maxAge must be whole seconds or days with a d suffix, such as 45d" }}
        {{- end }}
        {{- $auditMaxAgeSeconds := ternary (mul (int64 (trimSuffix "d" $auditMaxAge)) 86400) (int64 $auditMaxAge) (hasSuffix "d" $auditMaxAge) }}
        {{- if lt $auditMaxAgeSeconds 120 }}
        {{- fail "auditEvents.maxAge must be at least 120 seconds, the stream's duplicate window" }}
        {{- end }}
        {{- if gt $auditMaxAgeSeconds 9223372036 }}
        {{- fail "auditEvents.maxAge must be at most 9223372036 seconds (106751d), the longest age JetStream holds" }}
        {{- end }}
        - name: SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE
          value: {{ $auditMaxAge | quote }}
        {{- end }}
        {{- end }}
        {{- end }}
        {{- with $coreJs.mqttEvents }}
        {{- $mqttTlsCfg := default (dict) (default (dict) (default (dict) $.Values.nats).mqtt).tls }}
        - name: SERVICERADAR_NATS_MQTT_ENABLED
          value: "true"
        - name: SERVICERADAR_NATS_MQTT_MAX_PAYLOAD
          value: {{ include "serviceradar.natsMqttMaxPayload" $ | quote }}
        - name: SERVICERADAR_NATS_MQTT_ALLOW_INSECURE_PLAINTEXT
          value: {{ include "serviceradar.strictBool" (dict "name" "nats.mqtt.tls.allowInsecurePlaintext" "value" (get $mqttTlsCfg "allowInsecurePlaintext") "default" false) | quote }}
        - name: SERVICERADAR_JS_MQTT_EVENTS_MAX_BYTES
          value: {{ .maxBytes | quote }}
        - name: SERVICERADAR_JS_MQTT_EVENTS_REPLICAS
          value: {{ .replicas | quote }}
        {{- end }}
        {{- range $id := list "metrics" "k8s_inventory" "analytics_predictions" "mtr_results" "scan_results" "trivy_reports" }}
        {{- $js := index $coreJs $id }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $js.stream "suffix" "MAX_BYTES") }}
          value: {{ $js.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $js.stream "suffix" "REPLICAS") }}
          value: {{ $js.replicas | quote }}
        {{- end }}
        {{- range $id := list "telemetry_edge_record_v1_bulk" "telemetry_edge_record_audit_v1_bulk" "telemetry_edge_record_security_quarantine_v1_bulk" "telemetry_edge_record_dlq_v1_bulk" "telemetry_edge_record_recovery_v1" }}
        {{- $js := index $coreJs $id }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $js.stream "suffix" "MAX_BYTES") }}
          value: {{ $js.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $js.stream "suffix" "REPLICAS") }}
          value: {{ $js.replicas | quote }}
        {{- end }}
        {{- range $pair := list (list "EVENTS" "events") (list "FLOWS" "flowsFallback") (list "ARANCINI_CAUSAL" "aranciniFallback") }}
        {{- $js := index $coreJs (index $pair 1) }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" (index $pair 0) "suffix" "FALLBACK_MAX_BYTES") }}
          value: {{ $js.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" (index $pair 0) "suffix" "FALLBACK_REPLICAS") }}
          value: {{ $js.replicas | quote }}
        {{- end }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.notifications.stream "suffix" "MAX_BYTES") }}
          value: {{ $coreJs.notifications.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.notifications.stream "suffix" "REPLICAS") }}
          value: {{ $coreJs.notifications.replicas | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.addonRecords.stream "suffix" "MAX_BYTES") }}
          value: {{ $coreJs.addonRecords.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.addonRecords.stream "suffix" "REPLICAS") }}
          value: {{ $coreJs.addonRecords.replicas | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.addonReturns.stream "suffix" "MAX_BYTES") }}
          value: {{ $coreJs.addonReturns.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.addonReturns.stream "suffix" "REPLICAS") }}
          value: {{ $coreJs.addonReturns.replicas | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.exposureRecovery.stream "suffix" "REPLICAS") }}
          value: {{ $coreJs.exposureRecovery.replicas | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.exposureTransitions.stream "suffix" "MAX_BYTES") }}
          value: {{ $coreJs.exposureTransitions.maxBytes | quote }}
        - name: {{ include "serviceradar.jetstreamEnvName" (dict "stream" $coreJs.exposureDimensions.stream "suffix" "MAX_BYTES") }}
          value: {{ $coreJs.exposureDimensions.maxBytes | quote }}
        - name: SERVICERADAR_OTX_RAW_MAX_BUCKET_BYTES
          value: {{ $coreJs.threatIntel.maxBytes | quote }}
        {{- /* The Zen rule bucket (Zen.RuleBucket) is replicated like the datasvc
             bucket that held the same bundles before it. */}}
        - name: SERVICERADAR_JS_KV_SERVICERADAR_ZEN_RULES_REPLICAS
          value: {{ $coreJs.datasvcKV.replicas | quote }}
{{- end }}

{{- define "serviceradar.core.retentionEnv" -}}
{{- $coreVals := .coreVals -}}
{{- $ansibleVals := .ansibleVals -}}
{{- with .root }}
{{- $mtrAutomation := default (dict) $coreVals.mtrAutomation -}}
{{- $observabilityRetention := default (dict) $coreVals.observabilityRetention -}}
{{- $auditRetention := default (dict) $coreVals.auditHistoryRetention }}
        {{- /* Keep `default false` here even though the chart default in
               values.yaml is now true. Sprig's `default` treats `false` as
               EMPTY, so `default true $mtrAutomation.enabled` would return true
               even when an operator explicitly sets enabled: false -- making
               MTR impossible to turn off. The enabled-by-default behavior lives
               in values.yaml, where an explicit false still wins. */}}
        - name: MTR_AUTOMATION_ENABLED
          value: {{ default false $mtrAutomation.enabled | quote }}
        - name: MTR_AUTOMATION_BASELINE_ENABLED
          value: {{ default false $mtrAutomation.baselineEnabled | quote }}
        - name: MTR_AUTOMATION_TRIGGER_ENABLED
          value: {{ default false $mtrAutomation.triggerEnabled | quote }}
        - name: MTR_AUTOMATION_CONSENSUS_ENABLED
          value: {{ default false $mtrAutomation.consensusEnabled | quote }}
        - name: MTR_BASELINE_TICK_MS
          value: {{ default 60000 $mtrAutomation.baselineTickMs | quote }}
        - name: MTR_CONSENSUS_COHORT_RETENTION_MS
          value: {{ default 300000 $mtrAutomation.consensusCohortRetentionMs | quote }}
        - name: MTR_RETENTION_DAYS
          value: {{ default 30 $coreVals.mtrRetentionDays | quote }}
        - name: SERVICERADAR_TRACE_SUMMARY_RETENTION_DAYS
          value: {{ default 3 $observabilityRetention.traceSummaryDays | quote }}
        - name: SERVICERADAR_OTEL_TRACES_RETENTION_DAYS
          value: {{ default 3 $observabilityRetention.otelTracesDays | quote }}
        - name: SERVICERADAR_LOGS_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.logsDays | quote }}
        - name: SERVICERADAR_OTEL_METRICS_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.otelMetricsDays | quote }}
        - name: SERVICERADAR_OTEL_METRIC_POINTS_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.otelMetricPointsDays | quote }}
        - name: SERVICERADAR_OCSF_EVENTS_RETENTION_DAYS
          value: {{ default 14 $observabilityRetention.ocsfEventsDays | quote }}
        - name: SERVICERADAR_RAW_METRICS_RETENTION_DAYS
          value: {{ default 7 $observabilityRetention.rawMetricsDays | quote }}
        - name: SERVICERADAR_CAPACITY_FORECASTS_RETENTION_DAYS
          value: {{ default 395 $observabilityRetention.capacityForecastsDays | quote }}
        - name: SERVICERADAR_OCSF_NETWORK_ACTIVITY_RETENTION_DAYS
          value: {{ default 90 $observabilityRetention.ocsfNetworkActivityDays | quote }}
        {{- if $observabilityRetention.defaultDays }}
        - name: SERVICERADAR_CNPG_TELEMETRY_DEFAULT_DAYS
          value: {{ $observabilityRetention.defaultDays | quote }}
        {{- end }}
        - name: SERVICERADAR_TIMESERIES_METRICS_RETENTION_DAYS
          value: {{ default 7 $observabilityRetention.timeseriesMetricsDays | quote }}
        - name: SERVICERADAR_TIMESERIES_METRICS_COMPRESS_AFTER_HOURS
          value: {{ default 2 $observabilityRetention.timeseriesMetricsCompressAfterHours | quote }}
        - name: SERVICERADAR_TIMESERIES_METRICS_CHUNK_INTERVAL_HOURS
          value: {{ default 4 $observabilityRetention.timeseriesMetricsChunkIntervalHours | quote }}
        - name: SERVICERADAR_HOURLY_ROLLUP_RETENTION_DAYS
          value: {{ default 395 $observabilityRetention.hourlyRollupDays | quote }}
        - name: SERVICERADAR_ADHOC_SCAN_RESULTS_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.adhocScanResultsDays | quote }}
        - name: SERVICERADAR_SERVICE_STATUS_RETENTION_DAYS
          value: {{ default 14 $observabilityRetention.serviceStatusDays | quote }}
        - name: SERVICERADAR_ENDPOINT_INVENTORY_HISTORY_RETENTION_DAYS
          value: {{ default 395 $observabilityRetention.endpointInventoryHistoryDays | quote }}
        - name: SERVICERADAR_SPANS_RED_RETENTION_DAYS
          value: {{ default 90 $observabilityRetention.spansRedDays | quote }}
        - name: SERVICERADAR_OTEL_METRICS_HOURLY_STATS_RETENTION_DAYS
          value: {{ default 90 $observabilityRetention.otelMetricsHourlyStatsDays | quote }}
        {{- if $observabilityRetention.tracesStatsDays }}
        - name: SERVICERADAR_TRACES_STATS_RETENTION_DAYS
          value: {{ $observabilityRetention.tracesStatsDays | quote }}
        {{- end }}
        - name: SERVICERADAR_OTEL_TRACES_CHUNK_INTERVAL_HOURS
          value: {{ default 6 $observabilityRetention.otelTracesChunkIntervalHours | quote }}
        - name: SERVICERADAR_LOGS_CHUNK_INTERVAL_HOURS
          value: {{ default 24 $observabilityRetention.logsChunkIntervalHours | quote }}
        - name: SERVICERADAR_OCSF_NETWORK_ACTIVITY_CHUNK_INTERVAL_HOURS
          value: {{ default 24 $observabilityRetention.ocsfNetworkActivityChunkIntervalHours | quote }}
        - name: SERVICERADAR_OTEL_METRICS_CHUNK_INTERVAL_HOURS
          value: {{ default 24 $observabilityRetention.otelMetricsChunkIntervalHours | quote }}
        - name: SERVICERADAR_OTEL_METRIC_POINTS_CHUNK_INTERVAL_HOURS
          value: {{ default 6 $observabilityRetention.otelMetricPointsChunkIntervalHours | quote }}
        - name: SERVICERADAR_OCSF_EVENTS_CHUNK_INTERVAL_HOURS
          value: {{ default 6 $observabilityRetention.ocsfEventsChunkIntervalHours | quote }}
        - name: SERVICERADAR_RAW_METRICS_CHUNK_INTERVAL_HOURS
          value: {{ default 24 $observabilityRetention.rawMetricsChunkIntervalHours | quote }}
        - name: SERVICERADAR_CAPACITY_FORECASTS_CHUNK_INTERVAL_HOURS
          value: {{ default 24 $observabilityRetention.capacityForecastsChunkIntervalHours | quote }}
        - name: SERVICERADAR_OBSERVABILITY_RETENTION_BATCH_SIZE
          value: {{ default 50000 $observabilityRetention.batchSize | quote }}
        - name: SERVICERADAR_OBSERVABILITY_RETENTION_CRON
          value: {{ default "17 3 * * *" $observabilityRetention.cron | quote }}
        - name: SERVICERADAR_SWEEP_HOST_RESULT_RETENTION_DAYS
          value: {{ default 7 $observabilityRetention.sweepHostResultDays | quote }}
        - name: SERVICERADAR_SWEEP_EXECUTION_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.sweepExecutionDays | quote }}
        - name: SERVICERADAR_TRIVY_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.trivyDays | quote }}
        - name: SERVICERADAR_ENDPOINT_INVENTORY_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.endpointInventoryDays | quote }}
        - name: SERVICERADAR_DATASET_SNAPSHOT_RETENTION_DAYS
          value: {{ default 2 $observabilityRetention.datasetSnapshotDays | quote }}
        - name: SERVICERADAR_DATASET_SNAPSHOT_KEEP_LAST
          value: {{ default 1 $observabilityRetention.datasetSnapshotKeepLast | quote }}
        - name: SERVICERADAR_TOPOLOGY_LINK_RETENTION_DAYS
          value: {{ default 30 $observabilityRetention.topologyLinkDays | quote }}
        # Audit-history retention (Settings -> Audit -> History version tables
        # plus the api_events / security_events event logs). 0 disables a
        # version-table window. The api and security event windows clamp to
        # at least 1 day at runtime, and the version batch size clamps to 1.
        - name: API_EVENTS_RETENTION_DAYS
          value: {{ if hasKey $auditRetention "apiEventsDays" }}{{ get $auditRetention "apiEventsDays" | quote }}{{ else }}{{ 90 | quote }}{{ end }}
        - name: SECURITY_EVENTS_RETENTION_DAYS
          value: {{ if hasKey $auditRetention "securityEventsDays" }}{{ get $auditRetention "securityEventsDays" | quote }}{{ else }}{{ 90 | quote }}{{ end }}
        - name: AUDIT_RETENTION_ANSIBLE_PLAYBOOK_RUN_DAYS
          value: {{ if hasKey $auditRetention "ansiblePlaybookRunDays" }}{{ get $auditRetention "ansiblePlaybookRunDays" | quote }}{{ else }}{{ 90 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NORTHBOUND_ACTION_INVOCATION_DAYS
          value: {{ if hasKey $auditRetention "northboundActionInvocationDays" }}{{ get $auditRetention "northboundActionInvocationDays" | quote }}{{ else }}{{ 90 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NORTHBOUND_ACTION_EVENT_HANDLER_DAYS
          value: {{ if hasKey $auditRetention "northboundActionEventHandlerDays" }}{{ get $auditRetention "northboundActionEventHandlerDays" | quote }}{{ else }}{{ 90 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NETWORK_CREDENTIAL_SECRET_DAYS
          value: {{ if hasKey $auditRetention "networkCredentialSecretDays" }}{{ get $auditRetention "networkCredentialSecretDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NETWORK_CREDENTIAL_RULE_DAYS
          value: {{ if hasKey $auditRetention "networkCredentialRuleDays" }}{{ get $auditRetention "networkCredentialRuleDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_PROXMOX_CONSOLE_SESSION_DAYS
          value: {{ if hasKey $auditRetention "proxmoxConsoleSessionDays" }}{{ get $auditRetention "proxmoxConsoleSessionDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_ANSIBLE_CONTROLLER_DAYS
          value: {{ if hasKey $auditRetention "ansibleControllerDays" }}{{ get $auditRetention "ansibleControllerDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_ANSIBLE_PLAYBOOK_DAYS
          value: {{ if hasKey $auditRetention "ansiblePlaybookDays" }}{{ get $auditRetention "ansiblePlaybookDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_ANSIBLE_PLAYBOOK_SCHEDULE_DAYS
          value: {{ if hasKey $auditRetention "ansiblePlaybookScheduleDays" }}{{ get $auditRetention "ansiblePlaybookScheduleDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_ANSIBLE_PLAYBOOK_REPOSITORY_DAYS
          value: {{ if hasKey $auditRetention "ansiblePlaybookRepositoryDays" }}{{ get $auditRetention "ansiblePlaybookRepositoryDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NORTHBOUND_ACTION_PROVIDER_DAYS
          value: {{ if hasKey $auditRetention "northboundActionProviderDays" }}{{ get $auditRetention "northboundActionProviderDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_NORTHBOUND_ACTION_DESCRIPTOR_DAYS
          value: {{ if hasKey $auditRetention "northboundActionDescriptorDays" }}{{ get $auditRetention "northboundActionDescriptorDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_VISIBILITY_PROFILE_DAYS
          value: {{ if hasKey $auditRetention "visibilityProfileDays" }}{{ get $auditRetention "visibilityProfileDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_AUTH_LOCKOUT_DAYS
          value: {{ if hasKey $auditRetention "authLockoutDays" }}{{ get $auditRetention "authLockoutDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_AUTHORED_DASHBOARD_DAYS
          value: {{ if hasKey $auditRetention "authoredDashboardDays" }}{{ get $auditRetention "authoredDashboardDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_DASHBOARD_REPORT_SCHEDULE_DAYS
          value: {{ if hasKey $auditRetention "dashboardReportScheduleDays" }}{{ get $auditRetention "dashboardReportScheduleDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_RETENTION_SWEEP_GROUP_DAYS
          value: {{ if hasKey $auditRetention "sweepGroupDays" }}{{ get $auditRetention "sweepGroupDays" | quote }}{{ else }}{{ 180 | quote }}{{ end }}
        - name: AUDIT_VERSION_RETENTION_BATCH_SIZE
          value: {{ if hasKey $auditRetention "versionBatchSize" }}{{ get $auditRetention "versionBatchSize" | quote }}{{ else }}{{ 10000 | quote }}{{ end }}
        - name: ANSIBLE_RETENTION_RUN_DETAIL_DAYS
          value: {{ default 90 $ansibleVals.runDetailDays | quote }}
        - name: ANSIBLE_RETENTION_RUN_SUMMARY_DAYS
          value: {{ default "" $ansibleVals.runSummaryDays | quote }}
        - name: ANSIBLE_RETENTION_INTERVAL_SECONDS
          value: {{ default 86400 $ansibleVals.retentionIntervalSeconds | quote }}
        - name: AWX_CONTROLLER_HEALTH_INTERVAL_SECONDS
          value: {{ default 30 $ansibleVals.controllerHealthIntervalSeconds | quote }}
        - name: AWX_RUN_WATCHDOG_INTERVAL_SECONDS
          value: {{ default 60 $ansibleVals.runWatchdogIntervalSeconds | quote }}
        - name: AWX_SCHEDULE_EVALUATOR_INTERVAL_SECONDS
          value: {{ default 60 $ansibleVals.scheduleEvaluatorIntervalSeconds | quote }}
        - name: ANSIBLE_CATALOG_BASE_DIR
          value: {{ default "/var/lib/serviceradar/ansible_catalog" $ansibleVals.catalogBaseDir | quote }}
{{- end }}
{{- end }}
