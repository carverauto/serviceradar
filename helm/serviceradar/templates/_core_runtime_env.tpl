{{- define "serviceradar.core.runtimeEnv" -}}
{{- $coreVals := .coreVals -}}
{{- $coreObanShutdownGrace := .coreObanShutdownGrace -}}
{{- $secrets := .secrets -}}
{{- $webNgPublicUrl := .webNgPublicUrl -}}
{{- with .root }}
{{- $coreClusterSelector := default "app=serviceradar-core" $coreVals.kubernetesSelector -}}
{{- $coreClusterNodeBasename := default "serviceradar_core" $coreVals.kubernetesNodeBasename -}}
{{- $database := default (dict) $coreVals.database -}}
{{- $controlDatabase := default (dict) $coreVals.controlDatabase -}}
{{- $obanQueues := default (dict) $coreVals.obanQueues -}}
{{- $mailer := default (dict) $coreVals.mailer -}}
{{- /*
  Notification platform (openspec add-notification-platform, tasks 3.4.6).

  `:control_plane` wasm notification plugins execute on the platform-resident
  serviceradar-agent this chart already deploys, through the same
  plugin.run_action command an edge dispatch uses - which is why there is
  exactly one Wasm host in the product. Core has to be told which agent that
  is; there is deliberately no default in the application, because guessing an
  agent id would dispatch a customer's notifications to whichever agent
  happened to match. The chart knows the answer, so it supplies it.

  With agent.enabled=false and no explicit override, nothing is set and a
  :control_plane plugin channel fails with `platform_agent_unconfigured`
  instead of dispatching somewhere arbitrary.
*/ -}}
{{- $notificationAgentVals := default (dict) .Values.agent -}}
{{- $notificationAgentEnabled := true -}}
{{- if hasKey $notificationAgentVals "enabled" -}}
{{- $notificationAgentEnabled = $notificationAgentVals.enabled -}}
{{- end -}}
{{- $notificationVals := default (dict) $coreVals.notifications -}}
{{- $notificationPlatformAgent := default (dict) $notificationVals.platformAgent -}}
{{- $notificationAgentId := default "" $notificationPlatformAgent.agentId -}}
{{- if and (eq $notificationAgentId "") $notificationAgentEnabled -}}
{{- $notificationAgentId = default "k8s-agent" $notificationAgentVals.agentId -}}
{{- end -}}
{{- $notificationAgentPartition := default (coalesce .Values.partitionId $notificationAgentVals.partitionId "default") $notificationPlatformAgent.partitionId -}}
{{- $notificationReceiptSweep := default (dict) $notificationVals.receiptSweep -}}
{{- $notificationReceiptSweepEnabled := true -}}
{{- if hasKey $notificationReceiptSweep "enabled" -}}
{{- $notificationReceiptSweepEnabled = $notificationReceiptSweep.enabled -}}
{{- end -}}
{{- $mailerFrom := default (dict) $mailer.from -}}
{{- $mailerSecret := default "" $mailer.existingSecret }}
        {{- with (default (dict) $coreVals.netprobeAddon) }}
        {{- if .artifacts }}
        # Per-arch signed artifact refs for the netprobe native add-on, from the published
        # serviceradar-native-addon-index.json. Supplying them lets NetprobeAddonPackageSeeder
        # approve an assignable package; absent, it stages the manifest version.
        - name: SERVICERADAR_NETPROBE_ADDON_ARTIFACTS
          value: {{ .artifacts | toJson | quote }}
        {{- end }}
        {{- if .version }}
        - name: SERVICERADAR_NETPROBE_ADDON_VERSION
          value: {{ .version | quote }}
        {{- end }}
        {{- if .ociRef }}
        - name: SERVICERADAR_NETPROBE_ADDON_OCI_REF
          value: {{ .ociRef | quote }}
        {{- end }}
        {{- if .ociDigest }}
        - name: SERVICERADAR_NETPROBE_ADDON_OCI_DIGEST
          value: {{ .ociDigest | quote }}
        {{- end }}
        {{- end }}
        {{- with (default (dict) $coreVals.workloadIdentityAddon) }}
        {{- if .artifacts }}
        # Per-arch signed artifact refs for the workload-identity native add-on,
        # from the published serviceradar-native-addon-index.json. Supplying them
        # lets WorkloadIdentityAddonPackageSeeder approve an assignable package;
        # absent, it stages the manifest version.
        - name: SERVICERADAR_WORKLOAD_IDENTITY_ADDON_ARTIFACTS
          value: {{ .artifacts | toJson | quote }}
        {{- end }}
        {{- if .version }}
        - name: SERVICERADAR_WORKLOAD_IDENTITY_ADDON_VERSION
          value: {{ .version | quote }}
        {{- end }}
        {{- if .ociRef }}
        - name: SERVICERADAR_WORKLOAD_IDENTITY_ADDON_OCI_REF
          value: {{ .ociRef | quote }}
        {{- end }}
        {{- if .ociDigest }}
        - name: SERVICERADAR_WORKLOAD_IDENTITY_ADDON_OCI_DIGEST
          value: {{ .ociDigest | quote }}
        {{- end }}
        {{- end }}
        {{- with (default (dict) $coreVals.endpointInventoryAddon) }}
        {{- if .artifacts }}
        # Per-arch signed artifact refs for the endpoint-inventory native add-on,
        # from the published serviceradar-native-addon-index.json. Supplying them
        # lets EndpointInventoryAddonPackageSeeder approve an assignable package;
        # absent, it stages the manifest version.
        - name: SERVICERADAR_ENDPOINT_INVENTORY_ADDON_ARTIFACTS
          value: {{ .artifacts | toJson | quote }}
        {{- end }}
        {{- if .version }}
        - name: SERVICERADAR_ENDPOINT_INVENTORY_ADDON_VERSION
          value: {{ .version | quote }}
        {{- end }}
        {{- if .ociRef }}
        - name: SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_REF
          value: {{ .ociRef | quote }}
        {{- end }}
        {{- if .ociDigest }}
        - name: SERVICERADAR_ENDPOINT_INVENTORY_ADDON_OCI_DIGEST
          value: {{ .ociDigest | quote }}
        {{- end }}
        {{- end }}
        {{- include "serviceradar.starrocksAnalyticsEnv" . | nindent 8 }}
        {{- include "serviceradar.agentCertValidityEnv" . | nindent 8 }}
        - name: CLUSTER_ENABLED
          value: "true"
        {{- include "serviceradar.distributionTlsEnv" . | nindent 8 }}
        - name: CLUSTER_STRATEGY
          value: {{ default "dns" $coreVals.clusterStrategy | quote }}
        - name: CLUSTER_DNS_QUERY
          value: {{ printf "serviceradar-core-elx-headless.%s.svc.cluster.local" .Release.Namespace | quote }}
        - name: CLUSTER_NODE_BASENAME
          value: {{ $coreClusterNodeBasename | quote }}
        - name: CLUSTER_WEB_DNS_QUERY
          value: {{ default (printf "serviceradar-web-ng-headless.%s.svc.cluster.local" .Release.Namespace) $coreVals.clusterWebDnsQuery | quote }}
        - name: CLUSTER_WEB_NODE_BASENAME
          value: {{ default "serviceradar_web_ng" $coreVals.clusterWebNodeBasename | quote }}
        - name: CLUSTER_GATEWAY_DNS_QUERY
          value: {{ default (printf "serviceradar-agent-gateway-headless.%s.svc.cluster.local" .Release.Namespace) $coreVals.clusterGatewayDnsQuery | quote }}
        - name: CLUSTER_GATEWAY_NODE_BASENAME
          value: {{ default "serviceradar_agent_gateway" $coreVals.clusterGatewayNodeBasename | quote }}
        - name: NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: POD_NAME
          valueFrom:
            fieldRef:
              fieldPath: metadata.name
        - name: POD_NAMESPACE
          valueFrom:
            fieldRef:
              fieldPath: metadata.namespace
        - name: POD_IP
          valueFrom:
            fieldRef:
              fieldPath: status.podIP
        - name: KUBERNETES_SELECTOR
          value: {{ $coreClusterSelector | quote }}
        - name: KUBERNETES_NODE_BASENAME
          value: {{ $coreClusterNodeBasename | quote }}
        - name: CLUSTER_WEB_SERVICE
          value: {{ default "serviceradar-web-ng-headless" $coreVals.clusterWebService | quote }}
        - name: CLUSTER_GATEWAY_SERVICE
          value: {{ default "serviceradar-agent-gateway-headless" $coreVals.clusterGatewayService | quote }}
        - name: RELEASE_NODE
          value: "serviceradar_core@$(POD_IP)"
        - name: RELEASE_DISTRIBUTION
          value: "name"
        - name: RELEASE_COOKIE
          valueFrom:
            secretKeyRef:
              name: {{ $secrets | quote }}
              key: cluster-cookie
        - name: EDGE_ONBOARDING_ENCRYPTION_KEY
          valueFrom:
            secretKeyRef:
              name: {{ $secrets | quote }}
              key: edge-onboarding-key
        - name: SERVICERADAR_EDGE_CRYPTO_SECRET
          valueFrom:
            secretKeyRef:
              name: {{ $secrets | quote }}
              key: web-ng-secret-key-base
        - name: ELIXIR_ERL_OPTIONS
          value: "+fnu"
        - name: ERL_FLAGS
          value: "-kernel inet_dist_listen_min 9100 -kernel inet_dist_listen_max 9155"
        - name: SPIFFE_CERT_DIR
          value: "/etc/serviceradar/certs"
        - name: SERVICERADAR_CLUSTER_COORDINATOR
          value: "true"
        - name: SERVICERADAR_COORDINATOR_DB_HOST
          value: {{ include "serviceradar.cnpgDirectHost" . | quote }}
        - name: SERVICERADAR_CORE_RUN_MIGRATIONS
          value: "false"
        # B-5 sub-issue 2: partition identity for this deployment. MUST
        # match the value rendered into the NATS authorization block
        # (templates/_nats_static_users.tpl) so runtime services share one deployment
        # partition context.
        - name: SERVICERADAR_OTX_PARTITION
          value: {{ coalesce .Values.partitionId (default (dict) .Values.agent).partitionId "default" | quote }}
        {{- if not (hasKey (default (dict) $coreVals.extraEnv) "SERVICERADAR_NATS_ACCOUNT_NAME") }}
        # Hub account in templates/nats.yaml. Managed certificate bootstrap signs
        # only this name. The local leaf account is a different name.
        - name: SERVICERADAR_NATS_ACCOUNT_NAME
          value: "SERVICERADAR"
        {{- end }}
        - name: SERVICERADAR_CORE_OBAN_ENABLED
          value: "true"
        - name: OBAN_SHUTDOWN_GRACE_PERIOD_MS
          value: {{ mul $coreObanShutdownGrace 1000 | quote }}
        - name: SERVICERADAR_ASH_OBAN_SCHEDULER_ENABLED
          value: {{ include "serviceradar.boolDefaultTrue" (list $coreVals "ashObanSchedulerEnabled") | eq "true" | quote }}
        - name: SERVICERADAR_WASM_PLUGIN_AUTOMATIC_ROLLOUTS
          value: {{ include "serviceradar.boolDefaultTrue" (list $coreVals "wasmPluginAutomaticRollouts") | eq "true" | quote }}
        - name: SERVICERADAR_CORE_REPO_ENABLED
          value: "true"
        - name: SERVICERADAR_CORE_REGISTRIES_ENABLED
          value: "true"
        - name: SERVICERADAR_CORE_VAULT_ENABLED
          value: "true"
        {{- if not (hasKey (default (dict) $coreVals.extraEnv) "SERVICERADAR_LOCAL_MAILER") }}
        - name: SERVICERADAR_LOCAL_MAILER
          value: "false"
        {{- end }}
        {{- if not (hasKey (default (dict) $coreVals.extraEnv) "SERVICERADAR_ALERT_EVALUATION_MODE") }}
        {{- $alertEvaluationMode := include "serviceradar.alertEvaluationMode" . }}
        - name: SERVICERADAR_ALERT_EVALUATION_MODE
          value: {{ $alertEvaluationMode | quote }}
        {{- end }}
        # Outbound mail. With none of this set the mailer resolves to
        # Swoosh.Adapters.Test, which reports every send as successful and
        # delivers nothing - so an email notification channel refuses to
        # validate until a relay is configured here (or in Settings > Mail)
        # rather than looking healthy and paging nobody.
        {{- if $mailer.adapter }}
        - name: SERVICERADAR_MAILER_ADAPTER
          value: {{ $mailer.adapter | quote }}
        {{- end }}
        {{- if $mailer.relay }}
        - name: SMTP_RELAY_HOST
          value: {{ $mailer.relay | quote }}
        - name: SMTP_RELAY_PORT
          value: {{ default 587 $mailer.port | quote }}
        {{- if $mailer.hostname }}
        - name: SMTP_RELAY_HOSTNAME
          value: {{ $mailer.hostname | quote }}
        {{- end }}
        - name: SMTP_RELAY_AUTH
          value: {{ default "if_available" $mailer.auth | quote }}
        - name: SMTP_RELAY_TLS
          value: {{ default "if_available" $mailer.tls | quote }}
        - name: SMTP_RELAY_SSL
          value: {{ default false $mailer.ssl | quote }}
        {{- end }}
        {{- if $mailerSecret }}
        # Relay credentials come from an existing Secret, never from values.
        # A password in values.yaml is a password in the release manifest, in
        # `helm get values`, and in whatever GitOps repository holds it.
        - name: SMTP_RELAY_USERNAME
          valueFrom:
            secretKeyRef:
              name: {{ $mailerSecret | quote }}
              key: {{ default "smtp-username" $mailer.usernameKey | quote }}
              optional: true
        - name: SMTP_RELAY_PASSWORD
          valueFrom:
            secretKeyRef:
              name: {{ $mailerSecret | quote }}
              key: {{ default "smtp-password" $mailer.passwordKey | quote }}
              optional: true
        {{- end }}
        {{- if $mailerFrom.name }}
        - name: SERVICERADAR_MAIL_FROM_NAME
          value: {{ $mailerFrom.name | quote }}
        {{- end }}
        {{- if $mailerFrom.email }}
        - name: SERVICERADAR_MAIL_FROM_EMAIL
          value: {{ $mailerFrom.email | quote }}
        {{- end }}
        - name: POOL_SIZE
          value: {{ default 40 $database.poolSize | quote }}
        - name: DATABASE_QUEUE_TARGET_MS
          value: {{ default 2000 $database.queueTargetMs | quote }}
        - name: DATABASE_QUEUE_INTERVAL_MS
          value: {{ default 2000 $database.queueIntervalMs | quote }}
        - name: DATABASE_TIMEOUT_MS
          value: {{ default 120000 $database.timeoutMs | quote }}
        - name: DATABASE_POOL_TIMEOUT_MS
          value: {{ default 120000 $database.poolTimeoutMs | quote }}
        - name: CONTROL_REPO_ENABLED
          value: {{ include "serviceradar.boolDefaultTrue" (list $controlDatabase "enabled") | eq "true" | quote }}
        - name: CONTROL_REPO_POOL_SIZE
          value: {{ default 5 $controlDatabase.poolSize | quote }}
        - name: CONTROL_DATABASE_QUEUE_TARGET_MS
          value: {{ default 2000 $controlDatabase.queueTargetMs | quote }}
        - name: CONTROL_DATABASE_QUEUE_INTERVAL_MS
          value: {{ default 2000 $controlDatabase.queueIntervalMs | quote }}
        - name: CONTROL_DATABASE_TIMEOUT_MS
          value: {{ default 120000 $controlDatabase.timeoutMs | quote }}
        - name: CONTROL_DATABASE_POOL_TIMEOUT_MS
          value: {{ default 120000 $controlDatabase.poolTimeoutMs | quote }}
        - name: OBAN_QUEUE_DEFAULT
          value: {{ default 10 $obanQueues.default | quote }}
        - name: OBAN_QUEUE_MAINTENANCE
          value: {{ default 5 $obanQueues.maintenance | quote }}
        - name: OBAN_QUEUE_MONITORING
          value: {{ default 5 $obanQueues.monitoring | quote }}
        - name: OBAN_QUEUE_ALERTS
          value: {{ default 5 $obanQueues.alerts | quote }}
        - name: OBAN_QUEUE_SERVICE_CHECKS
          value: {{ default 10 $obanQueues.serviceChecks | quote }}
        {{- if ne $notificationAgentId "" }}
        - name: SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_ID
          value: {{ $notificationAgentId | quote }}
        - name: SERVICERADAR_NOTIFICATION_PLATFORM_AGENT_PARTITION
          value: {{ $notificationAgentPartition | quote }}
        {{- end }}
        {{- if $webNgPublicUrl }}
        - name: SERVICERADAR_NOTIFICATION_ACTION_BASE_URL
          value: {{ $webNgPublicUrl | quote }}
        {{- end }}
        {{- if not $notificationReceiptSweepEnabled }}
        # The receipt sweep is what closes out an agent-routed delivery whose
        # command result never came back, without depending on
        # STATUS_HANDLER_ENABLED. Turning it off leaves those rows to the blind
        # stall sweep, which re-sends rather than settling from the command row.
        - name: SERVICERADAR_NOTIFICATION_RECEIPT_SWEEP_ENABLED
          value: "false"
        {{- end }}
        - name: OBAN_QUEUE_NOTIFICATIONS
          value: {{ default 5 $obanQueues.notifications | quote }}
        - name: OBAN_QUEUE_ONBOARDING
          value: {{ default 3 $obanQueues.onboarding | quote }}
        - name: OBAN_QUEUE_EVENTS
          value: {{ default 10 $obanQueues.events | quote }}
        - name: OBAN_QUEUE_SWEEPS
          value: {{ default 20 $obanQueues.sweeps | quote }}
        - name: OBAN_QUEUE_EDGE
          value: {{ default 10 $obanQueues.edge | quote }}
        - name: OBAN_QUEUE_INTEGRATIONS
          value: {{ default 5 $obanQueues.integrations | quote }}
        - name: OBAN_QUEUE_NATS_ACCOUNTS
          value: {{ default 3 $obanQueues.natsAccounts | quote }}
{{- end }}
{{- end }}
