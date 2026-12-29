{{- define "serviceradar.core.connectionsEnv" -}}
{{- $coreVals := .coreVals -}}
{{- $cnpg := .cnpg -}}
{{- $webNgPublicUrl := .webNgPublicUrl -}}
{{- $secrets := .secrets -}}
{{- $deviceEnrichmentRulesDir := .deviceEnrichmentRulesDir -}}
{{- $natsEnabled := .natsEnabled -}}
{{- $hasManualNatsCreds := .hasManualNatsCreds -}}
{{- with .root }}
{{- $cnpgPooler := default (dict) $cnpg.pooler -}}
{{- $cnpgPoolerRoute := default (dict) $cnpgPooler.route -}}
{{- $webNg := default (dict) .Values.webNg -}}
{{- $pluginStorage := default (dict) $webNg.pluginStorage -}}
{{- $gateway := default (dict) .Values.agentGateway -}}
{{- $gatewayService := default (dict) $gateway.service -}}
{{- $bumblebeeCatalogRefresh := default (dict) .Values.bumblebeeCatalogRefresh -}}
{{- $bumblebeeCatalogRefreshEnabled := true -}}
{{- if hasKey $bumblebeeCatalogRefresh "enabled" -}}{{- $bumblebeeCatalogRefreshEnabled = get $bumblebeeCatalogRefresh "enabled" -}}{{- end -}}
{{- $objectStoreRetention := default (dict) .Values.objectStoreRetention -}}
{{- $objectStoreRetentionEnabled := true -}}
{{- if hasKey $objectStoreRetention "enabled" -}}{{- $objectStoreRetentionEnabled = get $objectStoreRetention "enabled" -}}{{- end -}}
{{- $objectStoreRetentionDryRun := false -}}
{{- if hasKey $objectStoreRetention "dryRun" -}}{{- $objectStoreRetentionDryRun = get $objectStoreRetention "dryRun" -}}{{- end -}}
{{- $gatewayArtifactPublicUrl := "" -}}
{{- if $gateway.publicHostname -}}
{{- $gatewayArtifactPublicUrl = printf "https://%s:%v" $gateway.publicHostname (default 50053 $gatewayService.artifactPort) -}}
{{- end -}}
{{- $agentArtifactPublicUrl := default $webNgPublicUrl $gatewayArtifactPublicUrl -}}
{{- $syncIngestor := default (dict) $coreVals.syncIngestor }}
        - name: SYNC_INGESTOR_BATCH_CONCURRENCY
          value: {{ default 2 $syncIngestor.batchConcurrency | quote }}
        - name: SYNC_INGESTOR_COALESCE_MS
          value: {{ default 250 $syncIngestor.coalesceMs | quote }}
        - name: SYNC_INGESTOR_MAX_INFLIGHT
          value: {{ default 2 $syncIngestor.maxInflight | quote }}
        - name: SYNC_INGESTOR_QUEUE_MAX_CHUNKS
          value: {{ default 10 $syncIngestor.queueMaxChunks | quote }}
        - name: SYNC_INGESTOR_WORKER_TIMEOUT_MS
          value: {{ default 120000 $syncIngestor.workerTimeoutMs | quote }}
        - name: PLUGIN_STORAGE_SIGNING_SECRET
          valueFrom:
            secretKeyRef:
              name: {{ $secrets | quote }}
              key: plugin-storage-signing-secret
        {{- if $agentArtifactPublicUrl }}
        - name: PLUGIN_STORAGE_PUBLIC_URL
          value: {{ $agentArtifactPublicUrl | quote }}
        {{- end }}
        {{- if $pluginStorage.downloadTtlSeconds }}
        - name: PLUGIN_STORAGE_DOWNLOAD_TTL_SECONDS
          value: {{ $pluginStorage.downloadTtlSeconds | quote }}
        {{- end }}
        - name: BUMBLEBEE_CATALOG_REFRESH_ENABLED
          value: {{ $bumblebeeCatalogRefreshEnabled | quote }}
        - name: OBJECT_STORE_RETENTION_ENABLED
          value: {{ $objectStoreRetentionEnabled | quote }}
        - name: OBJECT_STORE_RETENTION_DRY_RUN
          value: {{ $objectStoreRetentionDryRun | quote }}
        - name: OBJECT_STORE_RETENTION_CRON
          value: {{ default "0 3 * * *" $objectStoreRetention.cron | quote }}
        - name: OBJECT_STORE_RETENTION_AGENT_RELEASE_KEEP_LATEST
          value: {{ default 1 $objectStoreRetention.agentReleaseKeepLatest | quote }}
        - name: OBJECT_STORE_RETENTION_DATASVC_TIMEOUT_MS
          value: {{ default 30000 $objectStoreRetention.datasvcTimeoutMs | quote }}
        - name: OBJECT_STORE_RETENTION_NATIVE_ADDON_ORPHAN_GRACE_SECONDS
          value: {{ default 604800 $objectStoreRetention.nativeAddonOrphanGraceSeconds | quote }}
        - name: SYNC_INGESTOR_ASYNC
          value: {{ include "serviceradar.boolDefaultTrue" (list $syncIngestor "async") | eq "true" | quote }}
        - name: DEVICE_ENRICHMENT_RULES_DIR
          value: {{ $deviceEnrichmentRulesDir | quote }}
        - name: CNPG_HOST
          value: {{ include "serviceradar.cnpgWorkloadHost" (dict "root" . "workload" "core") | quote }}
        - name: CNPG_PORT
          value: {{ default 5432 $cnpg.port | quote }}
        {{- if and (default false $cnpgPooler.enabled) (default false (get $cnpgPoolerRoute "core")) }}
        - name: CNPG_TLS_SERVER_NAME
          value: {{ include "serviceradar.cnpgDirectHost" . | quote }}
        - name: DATABASE_PREPARE
          value: "unnamed"
        - name: OBAN_NOTIFIER
          value: "pg"
        {{- end }}
        - name: CNPG_DATABASE
          value: {{ default "serviceradar" $cnpg.database | quote }}
        - name: CNPG_USERNAME
          valueFrom:
            secretKeyRef:
              name: {{ default "serviceradar-db-credentials" $cnpg.credentialsSecret | quote }}
              key: username
        - name: CNPG_PASSWORD
          valueFrom:
            secretKeyRef:
              name: {{ default "serviceradar-db-credentials" $cnpg.credentialsSecret | quote }}
              key: password
        - name: CNPG_SSL_MODE
          value: {{ default "verify-full" $cnpg.sslmode | quote }}
        - name: CNPG_CA_FILE
          value: {{ default "/etc/serviceradar/cnpg/ca.crt" $cnpg.caFile | quote }}
        {{- if $cnpg.requireClientCert }}
        - name: CNPG_CERT_FILE
          value: {{ printf "%s/%s" (default "/etc/serviceradar/certs" $cnpg.certDir) (default "cnpg-client.pem" $cnpg.clientCertName) | quote }}
        - name: CNPG_KEY_FILE
          value: {{ printf "%s/%s" (default "/etc/serviceradar/certs" $cnpg.certDir) (default "cnpg-client-key.pem" $cnpg.clientKeyName) | quote }}
        {{- end }}
        - name: DATASVC_HOST
          value: {{ printf "serviceradar-datasvc.%s.svc.cluster.local" .Release.Namespace | quote }}
        - name: DATASVC_PORT
          value: "50057"
        - name: DATASVC_SEC_MODE
          value: {{ default "mtls" .Values.kv.secMode | quote }}
        - name: DATASVC_SSL
          value: "true"
        - name: DATASVC_CERT_DIR
          value: "/etc/serviceradar/certs"
        - name: DATASVC_CERT_NAME
          value: "core"
        - name: NATS_ENABLED
          value: "true"
        - name: NATS_URL
          value: {{ printf "tls://serviceradar-nats.%s.svc.cluster.local:4222" .Release.Namespace | quote }}
        - name: NATS_TLS
          value: "true"
        - name: NATS_SERVER_NAME
          value: "serviceradar-nats"
        # Built-in NATS identities and their static permissions, rendered from
        # the same list as the broker configuration. The certificate
        # authorization callout grants an adopted infrastructure certificate
        # its static block from here.
        - name: SERVICERADAR_NATS_STATIC_USERS_FILE
          value: "/etc/serviceradar/nats-static-users/static-users.yaml"
        {{- include "serviceradar.runtimeCertRotationEnv" . | nindent 8 }}
        {{- include "serviceradar.natsCalloutSeedsEnv" . | nindent 8 }}
        {{- if $natsEnabled }}
        {{- include "serviceradar.natsHubReadinessEnv" . | nindent 8 }}
        {{- include "serviceradar.natsInventoryEnv" . | nindent 8 }}
        {{- end }}
        {{- if or $hasManualNatsCreds .Values.natsCreds.autoGenerate }}
        - name: NATS_CREDS_FILE
          value: "/etc/serviceradar/creds/core.creds"
        {{- end }}
{{- end }}
{{- end }}

{{- define "serviceradar.core.extensionsEnv" -}}
{{- $coreVals := .coreVals -}}
{{- $geoipMmdb := .geoipMmdb -}}
{{- with .root }}
        - name: GEOLITE_MMDB_SCHEDULER_ENABLED
          value: {{ default false $geoipMmdb.enabled | quote }}
        - name: GEOLITE_MMDB_DOWNLOAD_ENABLED
          value: {{ default false $geoipMmdb.enabled | quote }}
        - name: IPINFO_MMDB_SCHEDULER_ENABLED
          value: {{ default false $geoipMmdb.enabled | quote }}
        - name: IPINFO_MMDB_DOWNLOAD_ENABLED
          value: {{ default false $geoipMmdb.enabled | quote }}
        {{- if $geoipMmdb.enabled }}
        - name: GEOLITE_MMDB_DIR
          value: {{ default "/var/lib/serviceradar/geoip" $geoipMmdb.basePath | quote }}
        {{- end }}
        {{- with .Values.otelExporter }}
        {{- if .enabled }}
        - name: OTEL_EXPORTER_OTLP_ENDPOINT
          value: {{ include "serviceradar.otelExporterEndpoint" $.root | quote }}
        - name: OTEL_CERT_DIR
          value: {{ default "/etc/serviceradar/certs" .certDir | quote }}
        - name: OTEL_CERT_NAME
          value: "core"
        - name: OTEL_SERVICE_NAME
          value: "serviceradar-core-elx"
        - name: OTEL_TRACES_SAMPLER_ARG
          value: {{ default "1.0" .samplingRatio | quote }}
        {{- end }}
        {{- end }}
        {{- include "serviceradar.graph.env" $.root | nindent 8 }}
        {{- /* Keep the publisher consistent with the broker grants and reserved storage. */}}
        {{- $recordingEnv := list
          "SERVICERADAR_CAMERA_RECORDING_EVENTS_ENABLED"
          "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_BYTES"
          "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_REPLICAS"
          "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE"
          "SERVICERADAR_AUDIT_EVENTS_ENABLED"
          "SERVICERADAR_AUDIT_EVENTS_SOURCES"
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_BYTES"
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_REPLICAS"
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE" }}
        {{- with $coreVals.extraEnv }}
        {{- range $name, $value := . }}
        {{- if not (has $name $recordingEnv) }}
        - name: {{ $name | quote }}
          value: {{ $value | quote }}
        {{- end }}
        {{- end }}
        {{- end }}
        {{- with $coreVals.extraEnvValueFrom }}
        {{- range $name, $valueFrom := . }}
        {{- if not (has $name $recordingEnv) }}
        - name: {{ $name | quote }}
          valueFrom:
{{- toYaml $valueFrom | nindent 12 }}
        {{- end }}
        {{- end }}
        {{- end }}
{{- end }}
{{- end }}
