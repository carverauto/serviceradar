{{- define "serviceradar.fullname" -}}
{{- printf "serviceradar" -}}
{{- end -}}

{{/*
Get image tag for a service.
Uses global.imageTag if set, otherwise falls back to the service-specific tag.
Usage: {{ include "serviceradar.imageTag" (dict "Values" .Values "Chart" .Chart "service" "core") }}
*/}}
{{- define "serviceradar.imageTag" -}}
{{- $global := .Values.global | default dict -}}
{{- $globalTag := $global.imageTag | default "" -}}
{{- $svcTag := index (.Values.image.tags | default dict) .service | default "" -}}
{{- $chartTag := "" -}}
{{- if .Chart -}}
{{- $chartTag = printf "v%s" .Chart.AppVersion -}}
{{- end -}}
{{- $tag := coalesce $globalTag $svcTag $chartTag -}}
{{- if not $tag -}}
{{- fail "serviceradar.imageTag: no tag resolved. Set global.imageTag, image.tags.<service>, or pass Chart so it can default to the chart appVersion." -}}
{{- end -}}
{{- $tag -}}
{{- end -}}

{{/*
Get the base registry/repository prefix for first-party ServiceRadar images.
*/}}
{{- define "serviceradar.imageRegistry" -}}
{{- $image := .Values.image | default dict -}}
{{- trimSuffix "/" (default "ghcr.io/carverauto" $image.registry) -}}
{{- end -}}

{{/*
Build a first-party ServiceRadar image repository.
Usage: {{ include "serviceradar.imageRepository" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-web-ng") }}
*/}}
{{- define "serviceradar.imageRepository" -}}
{{- printf "%s/%s" (include "serviceradar.imageRegistry" .) .name -}}
{{- end -}}

{{/*
Build an image ref suffix for a service.
Uses image.digests.<service> when set, otherwise falls back to :tag behavior.
Usage: {{ include "serviceradar.imageRepository" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-core-elx") }}{{ include "serviceradar.imageRefSuffix" (dict "Values" .Values "Chart" .Chart "service" "core") }}
*/}}
{{- define "serviceradar.imageRefSuffix" -}}
{{- $image := .Values.image | default dict -}}
{{- $digests := $image.digests | default dict -}}
{{- $digest := index $digests .service | default "" -}}
{{- if $digest -}}
{{- if hasPrefix "@" $digest -}}
{{- $digest -}}
{{- else -}}
{{- printf "@%s" $digest -}}
{{- end -}}
{{- else -}}
{{- printf ":%s" (include "serviceradar.imageTag" .) -}}
{{- end -}}
{{- end -}}

{{/*
Build a full first-party ServiceRadar image reference.
Usage: {{ include "serviceradar.imageRef" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-core-elx" "service" "core") }}
*/}}
{{- define "serviceradar.imageRef" -}}
{{- printf "%s%s" (include "serviceradar.imageRepository" .) (include "serviceradar.imageRefSuffix" .) -}}
{{- end -}}

{{/*
The default ServiceRadar CNPG image tag, as tag@digest.

SINGLE SOURCE OF TRUTH. cnpg-cluster.yaml calls this helper to pin the default
PostgreSQL image tag and digest.
*/}}
{{- define "serviceradar.cnpgDefaultImageTag" -}}
18.4.0-sr4@sha256:59e442dec59fac3149e3a3c49ba0cc2987bfb052bca1a0ea8c01b4bb31427d1d
{{- end -}}

{{/*
Build the default ServiceRadar CNPG image name. cnpg.imageName can still override
the full ref when a deployment needs a bespoke database image.
*/}}
{{- define "serviceradar.cnpgImageName" -}}
{{- $cnpg := .cnpg | default (default dict .Values.cnpg) -}}
{{- if $cnpg.imageName -}}
{{- $cnpg.imageName -}}
{{- else -}}
{{- /* PostgreSQL 18.4 + TimescaleDB 2.24.0 / PostGIS 3.6.2 / AGE 1.7.0 / pgvector 0.8.2.
       Always pin a digest as well as a tag: a tag alone is mutable, and a broken
       re-push over 18.3.0-sr5 (c70e6cf6, timescaledb needing GLIBC_2.38) let Harbor
       garbage-collect the manifests two live clusters were pinned to -- the
       2026-06-17 demo CNPG outage. Do NOT repin to c70e6cf6, and do not publish
       over an existing tag.

       BEFORE BUMPING THIS, read the extension-version invariant in
       templates/cnpg-extension-update-job.yaml. Briefly: an image ships one
       timescaledb-<version>.so, and Postgres cannot open a database whose catalog
       names a version the image does not carry. The pre-upgrade job converges
       catalogs while the OLD image is still running, so the incoming image's
       TimescaleDB version must be one the outgoing image can update a catalog TO
       (i.e. the outgoing image's default_version). Skipping a release breaks that. */ -}}
{{- printf "%s:%s" (include "serviceradar.imageRepository" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-cnpg")) (default (include "serviceradar.cnpgDefaultImageTag" .) $cnpg.imageTag) -}}
{{- end -}}
{{- end -}}

{{/*
Get image pull policy.
Uses global.imagePullPolicy if set, otherwise defaults to IfNotPresent.
Usage: {{ include "serviceradar.imagePullPolicy" . }}
*/}}
{{- define "serviceradar.imagePullPolicy" -}}
{{- $global := .Values.global | default dict -}}
{{- $global.imagePullPolicy | default "IfNotPresent" -}}
{{- end -}}

{{/*
Build a reference to a third-party image the chart renders itself, from
image.thirdParty.<name>.repository and .tag; NATS keeps its tag in
image.tags.nats. The fallback references keep `helm upgrade --reuse-values`
working for releases that predate image.thirdParty. Keep the fallback tags
aligned with values.yaml. A key set to "" fails. A fractional tag fails
because YAML has already parsed it as a number (3.20 is 3.2), so it must be
quoted.
Usage: {{ include "serviceradar.thirdPartyImage" (dict "Values" .Values "name" "alpine") }}
*/}}
{{- define "serviceradar.thirdPartyImage" -}}
{{- $previous := dict
  "nats" (dict "repository" "nats")
  "alpine" (dict "repository" "alpine" "tag" "3.24")
  "busybox" (dict "repository" "busybox" "tag" "1.36")
  "mysql" (dict "repository" "mysql" "tag" "8.4")
  "kubectl" (dict "repository" "bitnami/kubectl" "tag" "latest") -}}
{{- $images := (.Values.image | default dict).thirdParty | default dict -}}
{{- $image := index $images .name | default dict -}}
{{- $fallback := index $previous .name | default dict -}}
{{- $repository := ternary $image.repository $fallback.repository (hasKey $image "repository") | default "" | toString -}}
{{- $tagPath := printf "image.thirdParty.%s.tag" .name -}}
{{- $rawTag := ternary $image.tag $fallback.tag (hasKey $image "tag") -}}
{{- if eq .name "nats" -}}
{{- $tagPath = "image.tags.nats" -}}
{{- $rawTag = ((.Values.image | default dict).tags | default dict).nats | default "latest" -}}
{{- end -}}
{{- if and (kindIs "float64" $rawTag) (ne $rawTag (floor $rawTag)) -}}
{{- fail (printf "%s must be quoted: YAML reads it as the number %v" $tagPath $rawTag) -}}
{{- end -}}
{{- $tag := $rawTag | default "" | toString -}}
{{- if not $repository -}}
{{- fail (printf "image.thirdParty.%s.repository is required" .name) -}}
{{- end -}}
{{- if not $tag -}}
{{- fail (printf "%s is required" $tagPath) -}}
{{- end -}}
{{- printf "%s:%s" $repository $tag -}}
{{- end -}}

{{/*
Apply the same pod credential to first-party and third-party images rendered
by ServiceRadar templates, including hooks. Dgraph resolves its credentials
through its own helper.
*/}}
{{- define "serviceradar.imagePullSecrets" -}}
{{- if .Values.image.registryPullSecret }}
imagePullSecrets:
  - name: {{ .Values.image.registryPullSecret | quote }}
{{- end }}
{{- end -}}

{{/*
Render a Kubernetes NetworkPolicy ports list from values entries shaped as:
  - protocol: TCP
    port: 50052
    endPort: 50060 # optional
*/}}
{{/*
The port the log collector's TCP syslog listener binds in the pod. The Deployment, the
compatibility Service and the namespace NetworkPolicy must all agree on it.
*/}}
{{- define "serviceradar.logCollectorSyslogTcpTargetPort" -}}
{{- $tcpCollector := default (dict) (default (dict) .Values.logCollector).tcpCollector -}}
{{- $syslog := default (dict) (default (dict) (default (dict) $tcpCollector.service).ports).syslog -}}
{{- if hasKey $syslog "targetPort" -}}
{{- $syslog.targetPort -}}
{{- else -}}
514
{{- end -}}
{{- end -}}

{{- define "serviceradar.networkPolicyPorts" -}}
{{- range . }}
- protocol: {{ default "TCP" .protocol }}
  port: {{ .port }}
  {{- if .endPort }}
  endPort: {{ .endPort }}
  {{- end }}
{{- end }}
{{- end -}}

{{/*
A boolean value that must be a YAML boolean. A string such as the one
`--set-string ...=false` produces is truthy in Go templates, so it fails here
instead of reading as true in one template and false in another. Absent takes
the default. Renders "true" or "false".
Takes (dict "name" <value path, for the error> "value" <value> "default" <bool>).
*/}}
{{- define "serviceradar.strictBool" -}}
{{- if kindIs "invalid" .value -}}
{{- ternary "true" "false" .default -}}
{{- else if kindIs "bool" .value -}}
{{- ternary "true" "false" .value -}}
{{- else -}}
{{- fail (printf "%s must be a boolean (true or false), got %s %q" .name (kindOf .value) (toString .value)) -}}
{{- end -}}
{{- end -}}

{{/*
A count that must be a whole number >= 0. Absent takes the default; a fraction,
a negative number or a string fails rather than being truncated.
Takes (dict "name" <value path> "value" <value> "default" <int>). Renders the number.
*/}}
{{- define "serviceradar.wholeCount" -}}
{{- if kindIs "invalid" .value -}}
{{- .default -}}
{{- else if and (or (kindIs "int" .value) (kindIs "int64" .value) (kindIs "float64" .value) (typeIs "json.Number" .value)) (regexMatch `^[0-9]+$` (toString .value)) -}}
{{- toString .value -}}
{{- else -}}
{{- fail (printf "%s must be a whole number >= 0, got %s %q" .name (typeOf .value) (toString .value)) -}}
{{- end -}}
{{- end -}}

{{- define "serviceradar.cameraRecordingEventsEnabled" -}}
{{- $recording := default (dict) .Values.cameraRecordingEvents -}}
{{- include "serviceradar.strictBool" (dict "name" "cameraRecordingEvents.enabled" "value" $recording.enabled "default" (default false .Values.nvr.enabled)) -}}
{{- end -}}

{{- define "serviceradar.auditEventsEnabled" -}}
{{- $audit := default (dict) .Values.auditEvents -}}
{{- include "serviceradar.strictBool" (dict "name" "auditEvents.enabled" "value" $audit.enabled "default" false) -}}
{{- end -}}

{{- define "serviceradar.recordingEvidenceEnabled" -}}
{{- $config := default (dict) (default (dict) .Values.webNg).recordingEvidence -}}
{{- $enabled := eq (include "serviceradar.strictBool" (dict "name" "webNg.recordingEvidence.enabled" "value" $config.enabled "default" false)) "true" -}}
{{- if and $enabled (not (has $config.profile (list "production" "test"))) -}}
  {{- fail "webNg.recordingEvidence.profile must be production or test" -}}
{{- end -}}
{{- if and $enabled (ne (include "serviceradar.cameraRecordingEventsEnabled" .) "true") -}}
  {{- fail "webNg.recordingEvidence.enabled requires cameraRecordingEvents.enabled" -}}
{{- end -}}
{{- $enabled -}}
{{- end -}}

{{- define "serviceradar.integrityReadGrantEnabled" -}}
{{- $runtime := default (dict) (default (dict) .Values.webNg).controlPlaneRuntime -}}
{{- include "serviceradar.strictBool" (dict "name" "webNg.controlPlaneRuntime.integrity.enabled" "value" (default (dict) $runtime.integrity).enabled "default" false) -}}
{{- end -}}

{{- define "serviceradar.recordingEvidenceExportEnabled" -}}
{{- $config := default (dict) (default (dict) .Values.webNg).recordingEvidence -}}
{{- $enabled := eq (include "serviceradar.strictBool" (dict "name" "webNg.recordingEvidence.exportEnabled" "value" $config.exportEnabled "default" false)) "true" -}}
{{- if and $enabled (ne (include "serviceradar.recordingEvidenceEnabled" .) "true") -}}
  {{- fail "webNg.recordingEvidence.exportEnabled requires webNg.recordingEvidence.enabled" -}}
{{- end -}}
{{- $enabled -}}
{{- end -}}

{{/*
Hooks for the commercial ServiceRadar Vantage addon, which deploys its own
services. vantage.enabled turns on the serviceradar-vantage and
serviceradar-media-worker NATS identities, issues the addon media worker's
client certificate, counts the addon's fixed JetStream streams, and leaves the
addon media worker pods out of the namespace-wide egress policies (the addon
ships their own). vantage.mediaWorker.allowNvrRead admits those pods to the NVR
analysis-read listener for local read grants.
*/}}
{{- define "serviceradar.vantageEnabled" -}}
{{- include "serviceradar.strictBool" (dict "name" "vantage.enabled" "value" (default (dict) .Values.vantage).enabled "default" false) -}}
{{- end -}}

{{- define "serviceradar.vantageMediaWorkerAllowNvrRead" -}}
{{- include "serviceradar.strictBool" (dict "name" "vantage.mediaWorker.allowNvrRead" "value" (default (dict) (default (dict) .Values.vantage).mediaWorker).allowNvrRead "default" false) -}}
{{- end -}}

{{- define "serviceradar.validateVantageMediaWorkerNvrReadPort" -}}
{{- if and (eq (include "serviceradar.vantageEnabled" .) "true") (eq (include "serviceradar.vantageMediaWorkerAllowNvrRead" .) "true") -}}
{{- $nvr := default (dict) .Values.nvr -}}
{{- if $nvr.enabled -}}
{{- $mw := default (dict) (default (dict) .Values.vantage).mediaWorker -}}
{{- $nvrReadPort := int (default 8445 $mw.nvrReadPort) -}}
{{- $read := default (dict) $nvr.read -}}
{{- $readPort := int (default 8444 $read.port) -}}
{{- if and $read.enabled (eq $nvrReadPort $readPort) -}}
{{- fail (printf "vantage.mediaWorker.nvrReadPort (%d) collides with nvr.read.port (%d), which is restricted to serviceradar-web-ng playback reads: set a dedicated analysis-read port or disable vantage.mediaWorker.allowNvrRead" $nvrReadPort $readPort) -}}
{{- end -}}
{{- $ingest := default (dict) $nvr.ingest -}}
{{- $ingestPort := int (default 8443 $ingest.port) -}}
{{- if and $ingest.enabled (eq $nvrReadPort $ingestPort) -}}
{{- fail (printf "vantage.mediaWorker.nvrReadPort (%d) collides with nvr.ingest.port (%d), which is restricted to serviceradar-core ingest: set a dedicated analysis-read port or disable vantage.mediaWorker.allowNvrRead" $nvrReadPort $ingestPort) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "serviceradar.runtimeCertsSecretName" -}}
{{- default "serviceradar-runtime-certs" .Values.certs.runtimeSecretName -}}
{{- end -}}

{{- define "serviceradar.runtimeIssuerSecretName" -}}
{{- $certs := default dict .Values.certs -}}
{{- default (include "serviceradar.runtimeCertsSecretName" .) (get $certs "issuerSecretName") -}}
{{- end -}}

{{- define "serviceradar.cnpgIssuerSecretName" -}}
{{- $certs := default dict .Values.certs -}}
{{- default (include "serviceradar.runtimeCertsSecretName" .) (get $certs "cnpgIssuerSecretName") -}}
{{- end -}}

{{/*
Render an explicit Kubernetes Secret projection for runtime certificate files.
Every runtime-certificate volume must use this helper so a workload cannot read
CA signing keys or another workload's leaf private key from the shared source
Secret. Callers remain responsible for supplying the smallest key list they
need.
*/}}
{{- define "serviceradar.runtimeCertItems" -}}
{{- range . }}
- key: {{ . | quote }}
  path: {{ . | quote }}
{{- end }}
{{- end -}}

{{/*
The runtime certificate generator's rotation record (runtime-cert-rotation.json),
read by core to record each reissued certificate on the adopted component that
held its predecessor. Public certificates only; no key from the Secret is
projected. Optional: a Secret written before the record existed has no such key.
*/}}
{{- define "serviceradar.runtimeCertRotationEnv" -}}
- name: SERVICERADAR_RUNTIME_CERT_ROTATION_FILE
  value: "/etc/serviceradar/runtime-cert-rotation/runtime-cert-rotation.json"
{{- end -}}

{{- define "serviceradar.runtimeCertRotationVolumeMount" -}}
- name: runtime-cert-rotation
  mountPath: /etc/serviceradar/runtime-cert-rotation
  readOnly: true
{{- end -}}

{{- define "serviceradar.runtimeCertRotationVolume" -}}
- name: runtime-cert-rotation
  secret:
    secretName: {{ include "serviceradar.runtimeCertsSecretName" . | quote }}
    optional: true
    items:
    - key: runtime-cert-rotation.json
      path: runtime-cert-rotation.json
{{- end -}}

{{/*
The chart's own NATS client identities: each certificate file the generator
issues for a NATS client, and the common name of its subject. One list feeds
core's inventory projection, the subject list core reads, and the generator's
required-files check, so the three cannot drift. The files that are copies of
another identity's certificate (flowgger, otel, netflow-collector) are not
identities and are not listed. Disabling vantage removes the addon media worker
from this inventory even if the Secret still holds its certificate, and the
telemetry writer identity is listed only while telemetryWriter.enabled is true.
*/}}
{{- define "serviceradar.natsChartIdentities" -}}
{{- $collectorEnrollmentEnabled := eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) -}}
- {file: "tools.pem", cn: "serviceradar-tools"}
- {file: "web.pem", cn: "serviceradar-web-ng"}
- {file: "core.pem", cn: "serviceradar-core"}
- {file: "gateway.pem", cn: "serviceradar-agent-gateway"}
- {file: "kv.pem", cn: "serviceradar-datasvc"}
- {file: "agent.pem", cn: "serviceradar-agent"}
{{- if not $collectorEnrollmentEnabled }}
- {file: "log-collector.pem", cn: "serviceradar-log-collector"}
- {file: "trapd.pem", cn: "serviceradar-trapd"}
- {file: "flow-collector.pem", cn: "serviceradar-flow-collector"}
- {file: "bmp-collector.pem", cn: "serviceradar-bmp-collector"}
{{- end }}
{{- if default false (default (dict) .Values.gnmiCollector).enabled }}
- {file: "gnmi-collector.pem", cn: "serviceradar-gnmi-collector"}
{{- end }}
- {file: "falcosidekick.pem", cn: "serviceradar-falcosidekick"}
{{- if not $collectorEnrollmentEnabled }}
- {file: "trivy-sidecar.pem", cn: "serviceradar-trivy-sidecar"}
- {file: "k8s-inventory.pem", cn: "serviceradar-k8s-inventory"}
{{- end }}
{{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) .Values.telemetryWriter) "enabled")) "true" }}
- {file: "telemetry-writer.pem", cn: "serviceradar-telemetry-writer"}
{{- end }}
{{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) .Values.anomalyScorer) "enabled")) "true" }}
- {file: "anomaly-scorer.pem", cn: "serviceradar-anomaly-scorer"}
{{- end }}
{{- if eq (include "serviceradar.vantageEnabled" .) "true" }}
- {file: "media-worker.pem", cn: "serviceradar-media-worker"}
- {file: "vantage.pem", cn: "serviceradar-vantage"}
{{- end }}
{{- end -}}

{{/*
"true" when the chart's generator job runs and so owns the runtime certificate
Secret: every chart identity's certificate is then guaranteed to be in it.
*/}}
{{- define "serviceradar.runtimeCertGeneratorOwned" -}}
{{- $generator := default dict (get (default dict .Values.certs) "generator") -}}
{{- $enabled := true -}}
{{- if hasKey $generator "enabled" -}}
{{- $enabled = get $generator "enabled" -}}
{{- end -}}
{{- ternary "true" "false" (and $enabled (ne "true" (include "serviceradar.hostedRuntimeEnabled" .))) -}}
{{- end -}}

{{- define "serviceradar.coreProjectsFixedNatsInventory" -}}
{{- if and (dig "enabled" true (default dict .Values.core)) (dig "enabled" true (default dict .Values.nats)) -}}
{{- include "serviceradar.runtimeCertGeneratorOwned" . -}}
{{- else -}}false{{- end -}}
{{- end -}}

{{/*
"true" when NATS certificate authorization is turned on. The one setting.
*/}}
{{- define "serviceradar.natsCertificateAuthorizationEnabled" -}}
{{- $certAuth := default dict (get (default dict .Values.nats) "certificateAuthorization") -}}
{{- ternary "true" "false" (eq (toString (default false (get $certAuth "enabled"))) "true") -}}
{{- end -}}

{{/*
"true" when the hub broker renders its leafnodes listener: the chart NATS
broker, nats.leafnodes.enabled, and nats.certificateAuthorization.enabled must
all be on, matching templates/nats.yaml.
*/}}
{{- define "serviceradar.natsLeafListenerConfigured" -}}
{{- $nats := default dict .Values.nats -}}
{{- $natsEnabled := or (not (hasKey $nats "enabled")) $nats.enabled -}}
{{- $leafnodes := default dict (get $nats "leafnodes") -}}
{{- $leafnodesEnabled := eq (toString (default false (get $leafnodes "enabled"))) "true" -}}
{{- $certAuthEnabled := eq "true" (include "serviceradar.natsCertificateAuthorizationEnabled" .) -}}
{{- ternary "true" "false" (and $natsEnabled $leafnodesEnabled $certAuthEnabled) -}}
{{- end -}}

{{- define "serviceradar.natsLeafRequireHybridKex" -}}
{{- $leafnodes := default dict (get (default dict .Values.nats) "leafnodes") -}}
{{- ternary "false" "true" (eq (toString (get $leafnodes "requireHybridKex")) "false") -}}
{{- end -}}

{{/*
"true" when the chart NATS broker and its native MQTT 3.1.1 listener are both
enabled. Opt-in (default false) so existing clusters and JetStream budgets are
unaffected until explicitly enabled. MQTT clients authenticate through the
NATS authorization callout, so nats.certificateAuthorization.enabled must be on.
*/}}
{{- define "serviceradar.natsMqttEnabled" -}}
{{- $nats := default dict .Values.nats -}}
{{- $natsEnabled := or (not (hasKey $nats "enabled")) $nats.enabled -}}
{{- $mqtt := default dict (get $nats "mqtt") -}}
{{- $mqttEnabled := eq (include "serviceradar.strictBool" (dict "name" "nats.mqtt.enabled" "value" (get $mqtt "enabled") "default" false)) "true" -}}
{{- $enabled := and $natsEnabled $mqttEnabled -}}
{{- if and $enabled (ne (include "serviceradar.natsCertificateAuthorizationEnabled" .) "true") -}}
{{- fail "nats.mqtt.enabled=true requires nats.certificateAuthorization.enabled=true: MQTT clients authenticate through the NATS authorization callout" -}}
{{- end -}}
{{- ternary "true" "false" $enabled -}}
{{- end -}}

{{/*
Validated per-client MQTT max_payload ceiling in bytes (default 65536).
*/}}
{{- define "serviceradar.natsMqttMaxPayload" -}}
{{- $mqtt := default dict (get (default dict .Values.nats) "mqtt") -}}
{{- $raw := get $mqtt "maxPayload" -}}
{{- if or (kindIs "invalid" $raw) (eq (toString $raw) "") -}}
65536
{{- else -}}
{{- $bytes := int64 (include "serviceradar.natsSizeBytes" (dict "value" $raw "what" "nats.mqtt.maxPayload")) -}}
{{- if le $bytes 0 -}}
{{- fail "nats.mqtt.maxPayload must be a positive byte size" -}}
{{- end -}}
{{- printf "%d" $bytes -}}
{{- end -}}
{{- end -}}

{{/*
Settings telling core what the chart rendered for the NATS hub so it can report
hub readiness without inspecting the broker configuration.
*/}}
{{- define "serviceradar.natsHubReadinessEnv" -}}
- name: SERVICERADAR_NATS_CERTIFICATE_AUTHORIZATION_ENABLED
  value: {{ include "serviceradar.natsCertificateAuthorizationEnabled" . | quote }}
- name: SERVICERADAR_NATS_LEAF_LISTENER_ENABLED
  value: {{ include "serviceradar.natsLeafListenerConfigured" . | quote }}
{{- end -}}

{{/*
The callout signing seeds, for core only, from the issuer Secret: with
certificate authorization on, core signs every grant with them. Optional, so
core starts without them and reports that they are not provisioned.
*/}}
{{- define "serviceradar.natsCalloutSeedsEnv" -}}
{{- if eq "true" (include "serviceradar.natsCertificateAuthorizationEnabled" .) }}
- name: SERVICERADAR_NATS_CALLOUT_SEEDS_DIR
  value: "/etc/serviceradar/nats-callout-seeds"
{{- end }}
{{- end -}}

{{- define "serviceradar.natsCalloutSeedsVolumeMount" -}}
{{- if eq "true" (include "serviceradar.natsCertificateAuthorizationEnabled" .) }}
- name: nats-callout-seeds
  mountPath: /etc/serviceradar/nats-callout-seeds
  readOnly: true
{{- end }}
{{- end -}}

{{- define "serviceradar.natsCalloutSeedsVolume" -}}
{{- if eq "true" (include "serviceradar.natsCertificateAuthorizationEnabled" .) }}
- name: nats-callout-seeds
  secret:
    secretName: {{ include "serviceradar.runtimeIssuerSecretName" . | quote }}
    optional: true
    defaultMode: 0440
    items:
{{ include "serviceradar.runtimeCertItems" (list "nats-callout-issuer.seed" "nats-callout-auth.seed" "nats-callout-system.seed") | indent 4 }}
{{- end }}
{{- end -}}

{{/*
"true" when the chart's generator provisions the NATS authorization callout
signing set: it owns the runtime certificate Secret, and that is also the
issuer Secret the seeds belong in. With a distinct issuer Secret, a hosted
install or a disabled generator, whoever supplies the Secrets supplies the
three seeds and both broker fragments.
*/}}
{{- define "serviceradar.natsCalloutSigningGeneratorOwned" -}}
{{- ternary "true" "false" (and (eq "true" (include "serviceradar.runtimeCertGeneratorOwned" .)) (eq (include "serviceradar.runtimeIssuerSecretName" .) (include "serviceradar.runtimeCertsSecretName" .))) -}}
{{- end -}}

{{/*
The public certificate files core is given for first adoption of the chart's
NATS client identities (ServiceRadar.Edge.ChartIdentityInventory), as a JSON
list. When the generator owns the Secret it is every chart identity. Otherwise
the Secret's supplier lists what it carries in certs.inventoryCertificates,
which defaults to none: a Secret volume does not mount when a listed key is
missing, and core must start whatever a supplier's Secret holds.
*/}}
{{- define "serviceradar.natsInventoryCertificateFiles" -}}
{{- $allowed := list -}}
{{- range (include "serviceradar.natsChartIdentities" . | fromYamlArray) -}}
{{- $allowed = append $allowed .file -}}
{{- end -}}
{{- $files := $allowed -}}
{{- if ne "true" (include "serviceradar.coreProjectsFixedNatsInventory" .) -}}
{{- $files = default list (get (default dict .Values.certs) "inventoryCertificates") -}}
{{- range $files -}}
{{- if not (has . $allowed) -}}
{{- fail (printf "certs.inventoryCertificates lists %v: allowed names are %s" . (join ", " $allowed)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $files | uniq | toJson -}}
{{- end -}}

{{- define "serviceradar.natsInventoryEnv" -}}
- name: SERVICERADAR_NATS_INFRASTRUCTURE_CERTS_DIR
  value: "/etc/serviceradar/nats-infrastructure-certs"
- name: SERVICERADAR_NATS_CHART_IDENTITIES_FILE
  value: "/etc/serviceradar/nats-static-users/chart-identities.yaml"
- name: SERVICERADAR_NATS_INFRASTRUCTURE_ROOT_FILE
  value: "/etc/serviceradar/certs/root.pem"
{{- end -}}

{{- define "serviceradar.natsInventoryVolumeMount" -}}
- name: nats-infrastructure-certs
  mountPath: /etc/serviceradar/nats-infrastructure-certs
  readOnly: true
{{- end -}}

{{/*
Public certificates only, each named explicitly. With nothing to project the
directory is still mounted, empty: an items list that is empty would project
every key of the Secret, private keys included.
*/}}
{{- define "serviceradar.natsInventoryVolume" -}}
{{- $files := include "serviceradar.natsInventoryCertificateFiles" . | fromJsonArray -}}
{{- $certs := include "serviceradar.addonCertificates" . | fromJsonArray -}}
- name: nats-infrastructure-certs
{{- if $certs }}
  projected:
    sources:
      {{- if $files }}
      - secret:
          name: {{ include "serviceradar.runtimeCertsSecretName" . | quote }}
          items:
{{ include "serviceradar.runtimeCertItems" $files | indent 12 }}
      {{- end }}
      {{- range $certs }}
      - secret:
          name: {{ .secretName | quote }}
          optional: true
          items:
            - key: {{ .certificateKey | quote }}
              path: {{ printf "addon-%s.pem" .identity | quote }}
      {{- end }}
{{- else if $files }}
  secret:
    secretName: {{ include "serviceradar.runtimeCertsSecretName" . | quote }}
    items:
{{ include "serviceradar.runtimeCertItems" $files | indent 4 }}
{{- else }}
  emptyDir: {}
{{- end }}
{{- end -}}

{{/*
Hosted runtimes receive their certificate Secret from the control plane. The
presence of the hosted runtime contract is the authoritative hosted-mode
signal; tenant-side certificate generation must stay disabled even if a base
values layer accidentally enables a generator.
*/}}
{{- define "serviceradar.hostedRuntimeEnabled" -}}
{{- $hosted := default dict .Values.hostedRuntime -}}
{{- ternary "true" "false" (ne "" (default "" (get $hosted "contractVersion"))) -}}
{{- end -}}

{{/*
Pod-template annotations that force cert consumers to roll when the managed
runtime cert layout version changes.
*/}}
{{- define "serviceradar.runtimeCertRollAnnotations" -}}
serviceradar.io/runtime-cert-layout-version: {{ default "1" (default (dict) .Values.certs).runtimeLayoutVersion | quote }}
serviceradar.io/runtime-tls-revision: {{ default "initial" (default (dict) .Values.certs).runtimeRevision | quote }}
{{- end -}}

{{- define "serviceradar.kvEnv" -}}
{{- $vals := .Values -}}
{{- $trustDomain := default (include "serviceradar.trustDomain" $vals) $vals.kv.trustDomain -}}
{{- if not $vals.kv.enabled }}
{{- else }}
- name: CONFIG_SOURCE
  value: "file"
- name: KV_ADDRESS
  value: {{ default (printf "serviceradar-datasvc.%s.svc.cluster.local:50057" .Release.Namespace) $vals.kv.address | quote }}
- name: KV_SEC_MODE
  value: "{{ default "mtls" $vals.kv.secMode }}"
- name: KV_TRUST_DOMAIN
  value: "{{ $trustDomain }}"
- name: KV_CERT_DIR
  value: "{{ default "/etc/serviceradar/certs" $vals.kv.certDir }}"
{{- end }}
{{- end -}}
{{- define "serviceradar.configSyncEnv" -}}
{{- $cfg := merge (dict "enabled" true "seed" true "watch" false "kvKey" "" "role" "" "extraArgs" "" "extraEnv" (dict)) (default (dict) .cfg) -}}
- name: CONFIG_SYNC_ENABLED
  value: "{{ ternary "true" "false" $cfg.enabled }}"
- name: CONFIG_SYNC_SEED
  value: "{{ ternary "true" "false" $cfg.seed }}"
- name: CONFIG_SYNC_WATCH
  value: "{{ ternary "true" "false" $cfg.watch }}"
{{- if $cfg.kvKey }}
- name: CONFIG_KV_KEY
  value: {{ $cfg.kvKey | quote }}
{{- end }}
{{- if $cfg.role }}
- name: CONFIG_SYNC_ROLE
  value: {{ $cfg.role | quote }}
{{- end }}
{{- if $cfg.extraArgs }}
- name: CONFIG_SYNC_EXTRA_ARGS
  value: {{ $cfg.extraArgs | quote }}
{{- end }}
{{- if $cfg.extraEnv }}
{{- range $name, $value := $cfg.extraEnv }}
- name: {{ $name }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "serviceradar.coreAddress" -}}
{{- $vals := .Values -}}
{{- $ns := .Release.Namespace -}}
{{- default (printf "serviceradar-core.%s.svc.cluster.local:50052" $ns) $vals.coreClient.address -}}
{{- end -}}

{{- define "serviceradar.coreEnv" -}}
{{- $vals := .Values -}}
{{- $trustDomain := default (include "serviceradar.trustDomain" $vals) $vals.coreClient.trustDomain -}}
- name: CORE_ADDRESS
  value: "{{ include "serviceradar.coreAddress" . }}"
- name: CORE_SEC_MODE
  value: "{{ default "mtls" $vals.coreClient.secMode }}"
- name: CORE_TRUST_DOMAIN
  value: "{{ $trustDomain }}"
- name: CORE_CERT_DIR
  value: "{{ default "/etc/serviceradar/certs" $vals.coreClient.certDir }}"
{{- end -}}

{{/*
NetFlow, sFlow and IPFIX flows are stored only in StarRocks: EventWriter has no
CNPG flow write, so a collector without the warehouse would deliver flows that
are acknowledged and dropped. Refuse to render it instead.
*/}}
{{- define "serviceradar.requireStarRocksForNetFlow" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- if not $sr.enabled }}
{{- fail "flowCollector.enabled requires analytics.starrocks.enabled: NetFlow, sFlow and IPFIX flows are stored only in StarRocks" }}
{{- end }}
{{- end -}}

{{/*
Every telemetry dataset is written to exactly one store, so there is no shadow
(dual-write) list. Values that still carry the removed
analytics.starrocks.shadowDatasets key, even an empty one, would otherwise
render silently and leave the operator believing CNPG keeps a copy.
*/}}
{{- define "serviceradar.rejectRemovedStarRocksValues" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- if hasKey $sr "shadowDatasets" -}}
{{- fail "analytics.starrocks.shadowDatasets was removed: each telemetry dataset is written only to the store it is read from, so nothing is shadowed into CNPG. Delete the key from your values. See docs/docs/helm-configuration.md, \"Optional StarRocks Analytics\"." -}}
{{- end -}}
{{- end -}}

{{/*
A digest of every StarRocks analytics setting, for a pod annotation. It hashes
the values rather than the rendered ConfigMap so a template that is rendered on
its own, as the chart tests do, does not need the ConfigMap template loaded.
cutoverDatasets is ignored by the chart, so it does not roll pods either.
*/}}
{{- define "serviceradar.starrocksAnalyticsChecksum" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- omit $sr "cutoverDatasets" | toJson | sha256sum -}}
{{- end -}}

{{/*
Deployment default lifetime for agent mTLS certificates. core-elx, web-ng and
the agent-gateway all resolve it, so they must see the same value. Unset keeps
the built-in 90-day default; the releases reject anything outside 7..365 at boot.
*/}}
{{- define "serviceradar.agentCertValidityEnv" -}}
{{- $days := get (default (dict) .Values.certs) "agentValidityDays" -}}
{{- if and (not (kindIs "invalid" $days)) (ne (toString $days) "") }}
- name: AGENT_CERT_VALIDITY_DAYS
  value: {{ $days | toString | quote }}
{{- end }}
{{- end -}}

{{- define "serviceradar.starrocksAnalyticsEnv" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- if $sr.enabled }}
- name: SERVICERADAR_STARROCKS_ENABLED
  value: "true"
- name: SERVICERADAR_STARROCKS_CATALOG_ENABLED
  valueFrom:
    configMapKeyRef:
      name: {{ include "serviceradar.fullname" . }}-starrocks-analytics
      key: catalogEnabled
- name: SERVICERADAR_STARROCKS_DATABASE
  valueFrom:
    configMapKeyRef:
      name: {{ include "serviceradar.fullname" . }}-starrocks-analytics
      key: database
{{- $retention := default (dict) $sr.retentionDays }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_FLOWS
  value: {{ $retention.flows | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_METRICS
  value: {{ $retention.metrics | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_LOGS
  value: {{ $retention.logs | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_EVENTS
  value: {{ $retention.events | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_MTR
  value: {{ $retention.mtr | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_OTEL
  value: {{ $retention.otel | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_TRACES
  value: {{ $retention.traces | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_BMP
  value: {{ $retention.bmp | default 365 | quote }}
- name: SERVICERADAR_STARROCKS_RETENTION_DAYS_ATTRIBUTION
  value: {{ $retention.attribution | default 30 | quote }}
{{- /* Not `default`: sprig treats 0 as empty, and 0 is the strictest setting
       this knob accepts (serve only a fully current view), not an absent one. */}}
{{- $rollupStaleAfter := 7200 }}
{{- if not (kindIs "invalid" $sr.rollupStaleAfterSeconds) }}
{{- $rollupStaleAfter = $sr.rollupStaleAfterSeconds }}
{{- end }}
- name: SERVICERADAR_STARROCKS_ROLLUP_STALE_AFTER_SECONDS
  value: {{ $rollupStaleAfter | quote }}
{{- /* Same reason as above: 0 is the strictest setting (never reuse a mark),
       not an absent one. */}}
{{- $rollupCacheTtl := 60 }}
{{- if not (kindIs "invalid" $sr.rollupCacheTtlSeconds) }}
{{- $rollupCacheTtl = $sr.rollupCacheTtlSeconds }}
{{- end }}
- name: SERVICERADAR_STARROCKS_ROLLUP_CACHE_TTL_SECONDS
  value: {{ $rollupCacheTtl | quote }}
{{- /* Stream Load sizing (see analytics.starrocks.streamLoad in values.yaml).
       Read from the analytics ConfigMap so a change rolls core through its
       checksum. */}}
{{- range $key := list "maxRows" "maxBytes" "maxAgeMs" "maxInFlight" }}
- name: SERVICERADAR_STARROCKS_STREAM_LOAD_{{ $key | snakecase | upper }}
  valueFrom:
    configMapKeyRef:
      name: {{ include "serviceradar.fullname" $ }}-starrocks-analytics
      key: streamLoad{{ $key | title }}
{{- end }}
- name: SERVICERADAR_STARROCKS_FE_HTTP
  value: {{ printf "http://%s:%v" $sr.fe.service $sr.fe.httpPort | quote }}
- name: SERVICERADAR_STARROCKS_FE_HOST
  value: {{ $sr.fe.service | quote }}
- name: SERVICERADAR_STARROCKS_FE_QUERY_PORT
  value: {{ $sr.fe.queryPort | quote }}
{{- /* Same Frontend account the provisioning Jobs authenticate as (both run
       `mysql -u root` with this secret), so it has one source of truth. */}}
- name: SERVICERADAR_STARROCKS_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "serviceradar.starrocksFePasswordSecretName" . | quote }}
      key: {{ include "serviceradar.starrocksFePasswordSecretKey" . | quote }}
{{- end }}
{{- end -}}

{{/*
The Secret holding the StarRocks Frontend `root` password, in the release
namespace. core, web-ng (EventWriter Stream Load and the MyXQL reader) and both
provisioning Jobs authenticate as that one account.

There is deliberately no way to render StarRocks analytics without it, and no
flag to allow one: the operator chart creates `root` with no password unless
its initPassword is enabled, so an empty value here meant every install path
connected to a Frontend anyone who could reach port 9030 could administer.
The render fails instead of silently falling back to a passwordless login.
*/}}
{{- define "serviceradar.starrocksFePasswordSecretName" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- $cat := default (dict) $sr.catalog -}}
{{- if and $sr.enabled (not $cat.fePasswordSecretName) -}}
{{- fail "analytics.starrocks.catalog.fePasswordSecretName is required when analytics.starrocks.enabled=true: set it to a Secret in the release namespace whose key analytics.starrocks.catalog.fePasswordSecretKey (default \"password\") holds the StarRocks Frontend root password, the same value as the StarRocks operator's initPassword Secret. A passwordless Frontend is not supported; see \"Frontend root password\" in k8s/starrocks/README.md." -}}
{{- end -}}
{{- $cat.fePasswordSecretName -}}
{{- end -}}

{{- define "serviceradar.starrocksFePasswordSecretKey" -}}
{{- $sr := default (dict) (default (dict) .Values.analytics).starrocks -}}
{{- $cat := default (dict) $sr.catalog -}}
{{- $cat.fePasswordSecretKey | default "password" -}}
{{- end -}}

{{/*
Topology spread constraints to distribute replicas of one workload across nodes.
Enabled when .Values.topologySpread.enabled is true.
Usage: {{ include "serviceradar.topologySpread" (dict "root" . "app" "serviceradar-core") | nindent 6 }}
*/}}
{{- define "serviceradar.topologySpread" -}}
{{- $root := .root -}}
{{- $app := .app -}}
{{- $ts := default (dict) $root.Values.topologySpread -}}
{{- if $ts.enabled }}
topologySpreadConstraints:
  - maxSkew: {{ $ts.maxSkew | default 1 }}
    topologyKey: {{ $ts.topologyKey | default "kubernetes.io/hostname" }}
    whenUnsatisfiable: {{ $ts.whenUnsatisfiable | default "ScheduleAnyway" }}
    labelSelector:
      matchLabels:
        app: {{ $app | quote }}
{{- end }}
{{- end -}}

{{/*
Deployment update strategy helper. Renders `strategy:` from a component's
`.strategy` map when provided (supporting `type: RollingUpdate` with optional
`rollingUpdate.maxSurge` / `rollingUpdate.maxUnavailable`, or `type: Recreate`).
When omitted, renders `defaultType` if non-empty or nothing.
Usage: {{- include "serviceradar.deploymentStrategy" (dict "component" "core" "strategy" $coreVals.strategy "defaultType" "RollingUpdate") | nindent 2 }}
*/}}
{{- define "serviceradar.deploymentStrategy" -}}
{{- $component := default "component" .component -}}
{{- $strategy := .strategy -}}
{{- $defaultType := default "" .defaultType -}}
{{- if and $strategy (not (kindIs "map" $strategy)) -}}
  {{- fail (printf "%s.strategy must be a map" $component) -}}
{{- end -}}
{{- if and (kindIs "map" $strategy) (gt (len $strategy) 0) }}
{{- $type := default "RollingUpdate" $strategy.type -}}
{{- if not (has $type (list "RollingUpdate" "Recreate")) -}}
  {{- fail (printf "%s.strategy.type must be RollingUpdate or Recreate (got %v)" $component $type) -}}
{{- end -}}
{{- $hasRu := and (hasKey $strategy "rollingUpdate") (not (empty $strategy.rollingUpdate)) -}}
{{- if and (eq $type "Recreate") $hasRu -}}
  {{- fail (printf "%s.strategy.rollingUpdate cannot be set when strategy.type is Recreate" $component) -}}
{{- end -}}
{{- if $hasRu -}}
  {{- $ru := $strategy.rollingUpdate -}}
  {{- if not (kindIs "map" $ru) -}}
    {{- fail (printf "%s.strategy.rollingUpdate must be a map" $component) -}}
  {{- end -}}
  {{- $surgeZero := and (hasKey $ru "maxSurge") (or (eq (toString $ru.maxSurge) "0") (eq (toString $ru.maxSurge) "0%")) -}}
  {{- $unavailZero := and (hasKey $ru "maxUnavailable") (or (eq (toString $ru.maxUnavailable) "0") (eq (toString $ru.maxUnavailable) "0%")) -}}
  {{- if and $surgeZero $unavailZero -}}
    {{- fail (printf "%s.strategy.rollingUpdate cannot set both maxSurge and maxUnavailable to 0" $component) -}}
  {{- end -}}
{{- end }}
strategy:
  type: {{ $type }}
  {{- if $hasRu }}
  rollingUpdate:
    {{- toYaml $strategy.rollingUpdate | nindent 4 }}
  {{- end }}
{{- else if $defaultType }}
strategy:
  type: {{ $defaultType }}
{{- end }}
{{- end -}}

{{/*
Restricted-compliant pod-level securityContext.
Usage: {{- include "serviceradar.podSecurityContext" . | nindent 6 }}
*/}}
{{- define "serviceradar.podSecurityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 1001
  runAsGroup: 1001
  fsGroup: 1001
  fsGroupChangePolicy: OnRootMismatch
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{/*
Restricted-compliant pod securityContext for Elixir release images.
The release root under /app is owned by the image runtime UID.
*/}}
{{- define "serviceradar.elixirReleasePodSecurityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  fsGroupChangePolicy: OnRootMismatch
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{/*
Restricted-compliant container-level securityContext.
Usage: {{- include "serviceradar.containerSecurityContext" . | nindent 10 }}
*/}}
{{- define "serviceradar.containerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
{{- end -}}

{{/*
Container securityContext with NET_RAW for workloads that need raw network sockets.
This is not Pod Security Baseline compliant.
Usage: {{- include "serviceradar.networkContainerSecurityContext" . | nindent 10 }}
*/}}
{{- define "serviceradar.networkContainerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  runAsUser: 0
  runAsNonRoot: false
  capabilities:
    add: ["NET_RAW"]
{{- end -}}

{{/*
Restricted-compliant container securityContext with NET_BIND_SERVICE (for low ports).
Usage: {{- include "serviceradar.bindServiceContainerSecurityContext" . | nindent 10 }}
*/}}
{{- define "serviceradar.bindServiceContainerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
    add: ["NET_BIND_SERVICE"]
{{- end -}}

{{/*
Restricted-compliant container securityContext for root-based utility images by
forcing an explicit non-root UID/GID aligned with the ServiceRadar runtime user.
Usage: {{- include "serviceradar.nonRootContainerSecurityContext" . | nindent 10 }}
*/}}
{{- define "serviceradar.nonRootContainerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  runAsUser: 1001
  runAsGroup: 1001
  capabilities:
    drop: ["ALL"]
{{- end -}}

{{/*
Whether this release may render a Secret it reuses by lookup. The secret generator
stamps Helm ownership metadata (app.kubernetes.io/managed-by=Helm,
meta.helm.sh/release-name, meta.helm.sh/release-namespace) on the CNPG Secrets it
creates or patches, so a failed first install can be recovered with `helm upgrade`
and Helm can adopt the Secret cleanly. If an older or external Secret exists
without full Helm ownership metadata for this release, Helm would refuse to adopt
it, so render it only when it does not exist yet or already carries complete Helm
ownership metadata for this release.
Returns "true" or "".
*/}}
{{- define "serviceradar.releaseMayRenderSecret" -}}
{{- $existing := lookup "v1" "Secret" .namespace .name -}}
{{- if not $existing -}}
true
{{- else -}}
{{- $labels := default (dict) $existing.metadata.labels -}}
{{- $annotations := default (dict) $existing.metadata.annotations -}}
{{- if and (eq (default "" (index $labels "app.kubernetes.io/managed-by")) "Helm") (eq (default "" (index $annotations "meta.helm.sh/release-name")) .releaseName) (eq (default "" (index $annotations "meta.helm.sh/release-namespace")) .releaseNamespace) -}}
true
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Init container that blocks workload startup until platform.schema_migrations
records every migration this release ships. The list of migrations is a file in
the tools image, built from the same commit as the application images, so no
chart value has to name the newest one. Shared by web-ng and core so neither
starts against an unmigrated or half-migrated CNPG database during a fresh
`helm install --wait` or an upgrade.
*/}}
{{- define "serviceradar.waitMigrationsInitContainer" -}}
{{- $cnpg := include "serviceradar.effectiveCNPG" . | fromYaml -}}
{{- $cnpgClusterName := include "serviceradar.cnpgClusterName" . -}}
{{- $coreVals := default (dict) .Values.core -}}
{{- $migrationVals := default (dict) $coreVals.migrations -}}
{{- $expectedVersion := $migrationVals.expectedVersion -}}
{{- if kindIs "invalid" $expectedVersion -}}
{{- $expectedVersion = "" -}}
{{- else if kindIs "float64" $expectedVersion -}}
{{- $expectedVersion = int64 $expectedVersion -}}
{{- end -}}
- name: wait-migrations
  image: {{ include "serviceradar.imageRef" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-tools" "service" "tools") }}
  imagePullPolicy: {{ include "serviceradar.imagePullPolicy" . }}
  {{- include "serviceradar.containerSecurityContext" . | nindent 2 }}
  command: ["/bin/sh", "-c"]
  env:
  - name: MIGRATIONS_EXPECTED_VERSION
    value: {{ $expectedVersion | toString | quote }}
  - name: MIGRATIONS_SHIPPED_FILE
    value: /usr/local/share/serviceradar/schema-migrations
  - name: CNPG_HOST
    value: {{ include "serviceradar.cnpgDirectHost" . | quote }}
  - name: CNPG_PORT
    value: {{ default 5432 $cnpg.port | quote }}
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
  args:
  - |
    set -eu
    export PGPASSWORD="${CNPG_PASSWORD}"
    export PGSSLMODE="${CNPG_SSL_MODE:-disable}"
    if [ -n "${CNPG_CA_FILE:-}" ]; then
      export PGSSLROOTCERT="${CNPG_CA_FILE}"
    fi
    if [ -n "${CNPG_CERT_FILE:-}" ] && [ -n "${CNPG_KEY_FILE:-}" ]; then
      export PGSSLCERT="${CNPG_CERT_FILE}"
      export PGSSLKEY="${CNPG_KEY_FILE}"
    fi
    # An existence check on platform.schema_migrations only proves the
    # table is there, not that it is CURRENT -- a schema left behind by a
    # skipped migration hook (helm upgrade --no-hooks) passes it happily
    # and web-ng then boots against tables its release expects but the
    # database does not have. Require every migration listed in this image
    # instead. An explicit core.migrations.expectedVersion replaces the list
    # with a comparison against the applied high-water mark.
    #
    # Postgres does the comparing: versions are 14-digit timestamps, which is
    # not something to hand to `test -ge` in whatever /bin/sh this image ships.
    EXPECTED="${MIGRATIONS_EXPECTED_VERSION:-}"
    if [ -n "${EXPECTED}" ]; then
      WANTED="version ${EXPECTED} or newer"
      PROBE="SELECT COALESCE(MAX(version), 0), (COALESCE(MAX(version), 0) >= ${EXPECTED}) FROM platform.schema_migrations"
      BEHIND="newest applied"
    elif [ -s "${MIGRATIONS_SHIPPED_FILE}" ]; then
      SHIPPED=""
      COUNT=0
      while read -r VERSION; do
        SHIPPED="${SHIPPED}${SHIPPED:+,}(${VERSION})"
        COUNT=$((COUNT + 1))
      done < "${MIGRATIONS_SHIPPED_FILE}"
      WANTED="all ${COUNT} shipped migrations"
      PROBE="WITH shipped(version) AS (VALUES ${SHIPPED}) SELECT COALESCE(MIN(version), 0), COUNT(*) = 0 FROM shipped WHERE version NOT IN (SELECT version FROM platform.schema_migrations)"
      BEHIND="first missing"
    else
      # A tools image older than this chart has no list to compare against.
      WANTED="any version; this image lists no migrations"
      PROBE="SELECT COALESCE(MAX(version), 0), TRUE FROM platform.schema_migrations"
      BEHIND="newest applied"
    fi
    echo "Waiting for platform schema migrations (expecting ${WANTED})..."
    FOUND=""
    for i in $(seq 1 120); do
      # Unset on a failed probe so a mid-loop outage cannot leave a stale
      # value in the timeout message below.
      RESULT=""
      RESULT=$(psql -h "${CNPG_HOST}" -p "${CNPG_PORT:-5432}" -U "${CNPG_USERNAME}" -d "${CNPG_DATABASE}" -tAc "${PROBE}" 2>/dev/null) || true
      case "${RESULT}" in
        *"|t")
          echo "Migrations current (${WANTED})."
          exit 0
          ;;
        *"|f")
          FOUND="${RESULT%%|*}"
          echo "Schema is behind: ${BEHIND}=${FOUND}, expecting ${WANTED} ($i/120)"
          ;;
        *)
          echo "Waiting for migrations... ($i/120)"
          ;;
      esac
      sleep 2
    done
    if [ -n "${FOUND}" ]; then
      echo "Timed out: schema is stale (${BEHIND}=${FOUND}, expecting ${WANTED}). The" >&2
      echo "serviceradar-core-migrations Job did not run or did not finish -- a" >&2
      echo "'helm upgrade --no-hooks' skips it, since it is a pre-upgrade hook." >&2
    else
      echo "Timed out waiting for migrations: platform.schema_migrations unreadable." >&2
    fi
    exit 1
  volumeMounts:
  - name: cert-data
    mountPath: /etc/serviceradar/certs
    readOnly: true
  - name: {{ $cnpgClusterName }}-ca
    mountPath: /etc/serviceradar/cnpg
    readOnly: true
{{- end -}}

{{/*
Password from an existing Secret (lookup) or from values. Never random.

Argo CD templates on repo-server, which cannot read namespace Secrets, so
lookup is empty on every sync. randAlphaNum in that path rotated CNPG
credentials and rolled core/web-ng on each apply.
*/}}
{{- define "serviceradar.reuseSecretPassword" -}}
{{- $existing := lookup "v1" "Secret" .namespace .name -}}
{{- if and $existing $existing.data $existing.data.password -}}
{{- b64dec $existing.data.password -}}
{{- else -}}
{{- default "" .fromValues -}}
{{- end -}}
{{- end -}}

{{/*
Generate checksum for db credentials to trigger pod restart when secret changes.
Uses lookup when the renderer can read Secrets. When lookup is empty (Argo
repo-server), stay stable: a random fallback rolls core and web-ng on every
sync. Values passwords still participate so an operator-supplied rotation
rolls the workloads.
*/}}
{{- define "serviceradar.dbCredentialsChecksum" -}}
{{- $ns := include "serviceradar.cnpgNamespace" . -}}
{{- $cnpg := default (dict) .Values.cnpg -}}
{{- $secretName := default "serviceradar-db-credentials" $cnpg.credentialsSecret -}}
{{- $superSecretName := default "cnpg-superuser" $cnpg.superuserSecret -}}
{{- $existingSecret := (lookup "v1" "Secret" $ns $secretName) -}}
{{- $existingSuperSecret := (lookup "v1" "Secret" $ns $superSecretName) -}}
{{- $secretPayload := "" -}}
{{- if and $existingSecret $existingSecret.data -}}
{{- $secretPayload = printf "%s%s" $secretPayload ($existingSecret.data | toJson) -}}
{{- end -}}
{{- if and $existingSuperSecret $existingSuperSecret.data -}}
{{- $secretPayload = printf "%s%s" $secretPayload ($existingSuperSecret.data | toJson) -}}
{{- end -}}
{{- if ne $secretPayload "" -}}
{{- $secretPayload | sha256sum -}}
{{- else -}}
{{- $valuesPass := default "" $cnpg.password -}}
{{- $valuesSuper := default "" $cnpg.superuserPassword -}}
{{- if or $valuesPass $valuesSuper -}}
{{- printf "%s|%s" $valuesPass $valuesSuper | sha256sum -}}
{{- else -}}
lookup-unavailable
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
CNPG cluster and connection endpoint helpers.

The direct host is used for migrations, bootstrap, DDL, and any client that is
not transaction-pooler safe. The pooler host is used only by workload templates
that opt into cnpg.pooler.route.<workload>.
*/}}
{{- define "serviceradar.cnpgClusterName" -}}
{{- $cnpg := include "serviceradar.effectiveCNPG" . | fromYaml -}}
{{- default "cnpg" $cnpg.clusterName -}}
{{- end -}}

{{- define "serviceradar.cnpgDirectHost" -}}
{{- $cnpg := default (dict) .Values.cnpg -}}
{{- $clusterName := include "serviceradar.cnpgClusterName" . -}}
{{- default (printf "%s-rw.%s.svc.cluster.local" $clusterName (include "serviceradar.cnpgNamespace" .)) $cnpg.host -}}
{{- end -}}

{{- define "serviceradar.cnpgPoolerName" -}}
{{- $cnpg := default (dict) .Values.cnpg -}}
{{- $pooler := default (dict) $cnpg.pooler -}}
{{- $clusterName := include "serviceradar.cnpgClusterName" . -}}
{{- default (printf "%s-pooler-rw" $clusterName) $pooler.name -}}
{{- end -}}

{{- define "serviceradar.cnpgPoolerHost" -}}
{{- $cnpg := default (dict) .Values.cnpg -}}
{{- $pooler := default (dict) $cnpg.pooler -}}
{{- $poolerName := include "serviceradar.cnpgPoolerName" . -}}
{{- default (printf "%s.%s.svc.cluster.local" $poolerName (include "serviceradar.cnpgNamespace" .)) $pooler.host -}}
{{- end -}}

{{- define "serviceradar.cnpgWorkloadHost" -}}
{{- $root := .root -}}
{{- $workload := .workload -}}
{{- $cnpg := default (dict) $root.Values.cnpg -}}
{{- $pooler := default (dict) $cnpg.pooler -}}
{{- $route := default (dict) $pooler.route -}}
{{- $routeWorkload := default false (get $route $workload) -}}
{{- if and (default false $pooler.enabled) $routeWorkload -}}
{{- include "serviceradar.cnpgPoolerHost" $root -}}
{{- else -}}
{{- include "serviceradar.cnpgDirectHost" $root -}}
{{- end -}}
{{- end -}}

{{- define "serviceradar.gatewayApiEnvoyProxyName" -}}
{{- printf "%s-%s-edge" (include "serviceradar.fullname" .) .Release.Namespace | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiGatewayClassName" -}}
{{- printf "%s-%s-envoy" (include "serviceradar.fullname" .) .Release.Namespace | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiGatewayName" -}}
{{- printf "%s-edge-gateway" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiRouteName" -}}
{{- printf "%s-edge-route" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiStreamingRouteName" -}}
{{- printf "%s-camera-stream-route" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiRedirectRouteName" -}}
{{- printf "%s-edge-http-redirect" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiCertificateName" -}}
{{- printf "%s-edge-tls" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiBackendTrafficPolicyName" -}}
{{- printf "%s-edge-policy" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.gatewayApiStreamingBackendTrafficPolicyName" -}}
{{- printf "%s-camera-stream-policy" (include "serviceradar.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Return the canonical externally reachable web-ng origin.

The accepted root slash is stripped before the value reaches callback and
artifact URL consumers. Explicit ports other than the Endpoint's public HTTPS
port are rejected so PHX_HOST and Endpoint.url cannot disagree.
*/}}
{{- define "serviceradar.webNgPublicUrl" -}}
{{- $webNg := default (dict) .Values.webNg -}}
{{- $publicUrl := trim (default "" $webNg.publicUrl) -}}
{{- if $publicUrl -}}
  {{- $parsed := urlParse $publicUrl -}}
  {{- $scheme := lower (default "" (get $parsed "scheme")) -}}
  {{- $host := default "" (get $parsed "host") -}}
  {{- $path := default "" (get $parsed "path") -}}
  {{- $query := default "" (get $parsed "query") -}}
  {{- $fragment := default "" (get $parsed "fragment") -}}
  {{- $userinfo := default "" (get $parsed "userinfo") -}}
  {{- $hasExplicitPort := regexMatch ":[0-9]+$" $host -}}
  {{- $hasSupportedPort := regexMatch ":443$" $host -}}
  {{- if or (ne $scheme "https") (eq $host "") (and (ne $path "") (ne $path "/")) (ne $query "") (ne $fragment "") (ne $userinfo "") (and $hasExplicitPort (not $hasSupportedPort)) -}}
    {{- fail "webNg.publicUrl must be a bare HTTPS origin on port 443 (for example, https://serviceradar.example.com)" -}}
  {{- end -}}
  {{- trimSuffix "/" $publicUrl -}}
{{- end -}}
{{- end -}}

{{/* Fail chart rendering when callback execution is enabled without its exact reviewed contract. */}}
{{- define "serviceradar.validateAutomationCallbacks" -}}
{{- $callbacks := default (dict) .Values.automationCallbacks -}}
{{- $enabled := false -}}
{{- if hasKey $callbacks "enabled" -}}{{- $enabled = get $callbacks "enabled" -}}{{- end -}}
{{- if $enabled -}}
  {{- if le (int (default 0 $callbacks.awxCredentialTypeId)) 0 -}}
    {{- fail "automationCallbacks.awxCredentialTypeId must be a positive AWX credential type ID when automationCallbacks.enabled=true" -}}
  {{- end -}}
  {{- if le (int (default 0 $callbacks.awxOrganizationId)) 0 -}}
    {{- fail "automationCallbacks.awxOrganizationId must be a positive AWX organization ID when automationCallbacks.enabled=true" -}}
  {{- end -}}
  {{- if not (regexMatch "^[0-9a-f]{64}$" (default "" $callbacks.awxInjectorDigest)) -}}
    {{- fail "automationCallbacks.awxInjectorDigest must be the lowercase SHA-256 of the reviewed AWX injector when automationCallbacks.enabled=true" -}}
  {{- end -}}
  {{- $responsePolicy := default (dict) $callbacks.responsePolicy -}}
  {{- if eq (default "" $responsePolicy.existingSecretName) "" -}}
    {{- fail "automationCallbacks.responsePolicy.existingSecretName is required when automationCallbacks.enabled=true" -}}
  {{- end -}}
  {{- if eq (default "" $responsePolicy.secretKey) "" -}}
    {{- fail "automationCallbacks.responsePolicy.secretKey is required when automationCallbacks.enabled=true" -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/* Keep target-scoped SSH account/principal policy in an operator-owned Secret. */}}
{{- define "serviceradar.validateRemoteAccessSSHCertificatePolicy" -}}
{{- $remoteAccess := default (dict) .Values.remoteAccess -}}
{{- $policy := default (dict) $remoteAccess.sshCertificatePolicy -}}
{{- $enabled := false -}}
{{- if hasKey $policy "enabled" -}}{{- $enabled = get $policy "enabled" -}}{{- end -}}
{{- if $enabled -}}
  {{- if eq (default "" $policy.existingSecretName) "" -}}
    {{- fail "remoteAccess.sshCertificatePolicy.existingSecretName is required when remoteAccess.sshCertificatePolicy.enabled=true" -}}
  {{- end -}}
  {{- if eq (default "" $policy.secretKey) "" -}}
    {{- fail "remoteAccess.sshCertificatePolicy.secretKey is required when remoteAccess.sshCertificatePolicy.enabled=true" -}}
  {{- end -}}
  {{- $workloads := default (dict) $policy.workloads -}}
  {{- $web := true -}}
  {{- if hasKey $workloads "web" -}}{{- $web = get $workloads "web" -}}{{- end -}}
  {{- $core := false -}}
  {{- if hasKey $workloads "core" -}}{{- $core = get $workloads "core" -}}{{- end -}}
  {{- if not (or $web $core) -}}
    {{- fail "remoteAccess.sshCertificatePolicy must be mounted in at least one workload" -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/* Keep SSH CA private-key custody explicit and fail closed on incomplete mounts. */}}
{{- define "serviceradar.validateRemoteAccessSSHCaSigner" -}}
{{- $remoteAccess := default (dict) .Values.remoteAccess -}}
{{- $signer := default (dict) $remoteAccess.sshCaSigner -}}
{{- $enabled := false -}}
{{- if hasKey $signer "enabled" -}}{{- $enabled = get $signer "enabled" -}}{{- end -}}
{{- if $enabled -}}
  {{- if eq (default "" $signer.existingSecretName) "" -}}
    {{- fail "remoteAccess.sshCaSigner.existingSecretName is required when remoteAccess.sshCaSigner.enabled=true" -}}
  {{- end -}}
  {{- if eq (default "" $signer.secretKey) "" -}}
    {{- fail "remoteAccess.sshCaSigner.secretKey is required when remoteAccess.sshCaSigner.enabled=true" -}}
  {{- end -}}
  {{- if not (regexMatch "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$" (default "" $signer.keyId)) -}}
    {{- fail "remoteAccess.sshCaSigner.keyId must be a stable non-secret key identifier" -}}
  {{- end -}}
  {{- if ne (default "/run/secrets/serviceradar_ssh_ca" $signer.mountPath) "/run/secrets/serviceradar_ssh_ca" -}}
    {{- fail "remoteAccess.sshCaSigner.mountPath must remain /run/secrets/serviceradar_ssh_ca" -}}
  {{- end -}}
  {{- if not (kindIs "slice" $signer.args) -}}
    {{- fail "remoteAccess.sshCaSigner.args must be a JSON-array-compatible list" -}}
  {{- end -}}
  {{- $workloads := default (dict) $signer.workloads -}}
  {{- $web := true -}}
  {{- if hasKey $workloads "web" -}}{{- $web = get $workloads "web" -}}{{- end -}}
  {{- $core := false -}}
  {{- if hasKey $workloads "core" -}}{{- $core = get $workloads "core" -}}{{- end -}}
  {{- if not (or $web $core) -}}
    {{- fail "remoteAccess.sshCaSigner must be mounted in at least one workload" -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/* Keep browser ICE metadata non-secret and TURN REST key custody file-only. */}}
{{- define "serviceradar.validateRemoteAccessDesktopWebRTC" -}}
{{- $remoteAccess := default (dict) .Values.remoteAccess -}}
{{- $desktop := default (dict) $remoteAccess.desktop -}}
{{- $rdp := default (dict) $desktop.rdp -}}
{{- $rdpEnabled := false -}}
{{- if hasKey $rdp "enabled" -}}{{- $rdpEnabled = get $rdp "enabled" -}}{{- end -}}
{{- $webrtc := default (dict) $rdp.webRTC -}}
{{- $iceServers := default (list) $webrtc.iceServers -}}
{{- if and $rdpEnabled (not (kindIs "slice" $iceServers)) -}}
  {{- fail "remoteAccess.desktop.rdp.webRTC.iceServers must be a list" -}}
{{- end -}}
{{- $iceServersJSON := toJson $iceServers -}}
{{- if and $rdpEnabled (regexMatch "(?i)\"(username|credential|turn_shared_secret|shared_secret)\"[[:space:]]*:" $iceServersJSON) -}}
  {{- fail "remoteAccess.desktop.rdp.webRTC.iceServers must not contain credentials or shared secrets" -}}
{{- end -}}
{{- $turnConfigured := and $rdpEnabled (regexMatch "(?i)\"turns?:" $iceServersJSON) -}}
{{- if $turnConfigured -}}
  {{- $turn := default (dict) $webrtc.turn -}}
  {{- if eq (default "" $turn.existingSecretName) "" -}}
    {{- fail "remoteAccess.desktop.rdp.webRTC.turn.existingSecretName is required when TURN endpoints are configured" -}}
  {{- end -}}
  {{- if eq (default "" $turn.secretKey) "" -}}
    {{- fail "remoteAccess.desktop.rdp.webRTC.turn.secretKey is required when TURN endpoints are configured" -}}
  {{- end -}}
  {{- $ttl := int (default 600 $turn.credentialTtlSeconds) -}}
  {{- if or (le $ttl 0) (gt $ttl 3600) -}}
    {{- fail "remoteAccess.desktop.rdp.webRTC.turn.credentialTtlSeconds must be between 1 and 3600" -}}
  {{- end -}}
{{- end -}}
{{- end -}}

{{/*
Renders "true" when the string context is an IPv4 or IPv6 CIDR in canonical
text form with a non-zero prefix (no catch-all), and nothing otherwise.
*/}}
{{- define "serviceradar.strictCIDR" -}}
{{- $cidr := . -}}
{{- $ipv4Pattern := `^((0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])\.){3}(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])/([1-9]|[12][0-9]|3[0-2])$` -}}
{{- $validCIDR := regexMatch $ipv4Pattern $cidr -}}
{{- if and (not $validCIDR) (contains ":" $cidr) -}}
  {{- $cidrParts := splitList "/" $cidr -}}
  {{- if eq (len $cidrParts) 2 -}}
    {{- $address := index $cidrParts 0 -}}
    {{- $prefix := index $cidrParts 1 -}}
    {{- $prefixValid := regexMatch `^([1-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$` $prefix -}}
    {{- $addressValid := and (regexMatch `^[0-9A-Fa-f:]+$` $address) (not (contains ":::" $address)) -}}
    {{- $compressed := splitList "::" $address -}}
    {{- if and $prefixValid $addressValid (le (len $compressed) 2) -}}
      {{- $groups := list -}}
      {{- range $side := $compressed -}}
        {{- if ne $side "" -}}
          {{- $groups = concat $groups (splitList ":" $side) -}}
        {{- end -}}
      {{- end -}}
      {{- $groupsValid := true -}}
      {{- range $group := $groups -}}
        {{- if not (regexMatch `^[0-9A-Fa-f]{1,4}$` $group) -}}
          {{- $groupsValid = false -}}
        {{- end -}}
      {{- end -}}
      {{- if eq (len $compressed) 2 -}}
        {{- $validCIDR = and $groupsValid (lt (len $groups) 8) -}}
      {{- else -}}
        {{- $validCIDR = and $groupsValid (eq (len $groups) 8) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- if $validCIDR -}}true{{- end -}}
{{- end -}}

{{/*
Resolved WebRTC ICE credential configuration (add-webrtc-turn-relay), returned
as YAML for `fromYaml`:

  backend         none | static_secret
  ttlSeconds      credential TTL, 60..3600
  secretName      the operator-owned TURN REST shared-secret Secret
  secretKey       its key
  browserTurnUrls turn:/turns: URLs web-ng mints for browsers (external)
  peerTurnUrls    turn: URLs core-elx mints for its own ExWebRTC peer (external).
                  Transport omitted or transport=udp. turns: and transport=tcp
                  are rejected: ex_ice allocates only on TURN over UDP.
                  Never the chart-managed relay: core-elx sends straight to
                  the browser's relay address there and allocates nothing.
  peerBackend     backend for core-elx: `none` when no external TURN server is
                  left for it to allocate on
  turnServer      whether the chart-managed relay (serviceradar-turn-relay) renders
  mediaPortMin    UDP ports core-elx binds for WebRTC peers and the relay sends
  mediaPortMax    to, when the relay renders

The shared secret is ServiceRadar-to-itself material (it authenticates
ServiceRadar to its own TURN server), so it lives in a Kubernetes Secret
mounted as a file into web-ng and the TURN relay (and core-elx when
peerTurnUrls is set) only -- never in values, an environment value, or the
unified credential store.
*/}}
{{- define "serviceradar.webrtcIce" -}}
{{- $webrtc := default (dict) .Values.webrtc -}}
{{- $ice := default (dict) $webrtc.iceCredentials -}}
{{- $staticSecret := default (dict) $ice.staticSecret -}}
{{- $turn := default (dict) $webrtc.turnServer -}}
{{- $turnEnabled := default false $turn.enabled -}}
{{- $backend := default "none" $ice.backend -}}
{{- if not (has $backend (list "none" "static_secret")) -}}
  {{- fail (printf "webrtc.iceCredentials.backend must be none or static_secret, got %q" $backend) -}}
{{- end -}}
{{- $ttl := int (default 600 $ice.ttlSeconds) -}}
{{- if or (lt $ttl 60) (gt $ttl 3600) -}}
  {{- fail "webrtc.iceCredentials.ttlSeconds must be between 60 and 3600" -}}
{{- end -}}
{{- $turnHost := `([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?` -}}
{{- $turnUrlPattern := printf `^turns?:%s(\?transport=(udp|tcp))?$` $turnHost -}}
{{- $peerTurnUrlPattern := printf `^turn:%s(\?transport=udp)?$` $turnHost -}}
{{- $browserUrls := list -}}
{{- $peerUrls := list -}}
{{- $mediaPorts := default (dict) (default (dict) $webrtc.media).portRange -}}
{{- $mediaPortMin := 20000 -}}
{{- if not (kindIs "invalid" $mediaPorts.min) -}}
  {{- $mediaPortMin = int $mediaPorts.min -}}
{{- end -}}
{{- $mediaPortMax := 20499 -}}
{{- if not (kindIs "invalid" $mediaPorts.max) -}}
  {{- $mediaPortMax = int $mediaPorts.max -}}
{{- end -}}
{{- if $turnEnabled -}}
  {{- include "serviceradar.webrtcTurnRemovedValues" . -}}
  {{- if or (lt $mediaPortMin 1025) (gt $mediaPortMax 65535) (gt $mediaPortMin $mediaPortMax) -}}
    {{- fail "webrtc.media.portRange must satisfy 1025 <= min <= max <= 65535" -}}
  {{- end -}}
  {{- /* The relay never sends to its own address, so a media pod there is out of reach. */ -}}
  {{- range $key, $pod := dict "webrtc.turnServer" $turn "core" (default (dict) .Values.core) -}}
    {{- if $pod.hostNetwork -}}
      {{- fail (printf "%s.hostNetwork is not supported with webrtc.turnServer.enabled: the TURN relay refuses to relay to its own address, so it and the core-elx pods that serve media must not share a node address" $key) -}}
    {{- end -}}
  {{- end -}}
  {{- if ne $backend "static_secret" -}}
    {{- fail "webrtc.turnServer.enabled requires webrtc.iceCredentials.backend=static_secret (the TURN server verifies the same shared secret)" -}}
  {{- end -}}
  {{- $host := default "" $turn.externalHostname -}}
  {{- if eq $host "" -}}
    {{- fail "webrtc.turnServer.externalHostname is required when webrtc.turnServer.enabled=true" -}}
  {{- end -}}
  {{- if not (regexMatch `^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$` $host) -}}
    {{- fail (printf "webrtc.turnServer.externalHostname must be a DNS name, got %q" $host) -}}
  {{- end -}}
  {{- $externalPorts := default (dict) $turn.externalPorts -}}
  {{- $browserUrls = append $browserUrls (printf "turn:%s:%d?transport=udp" $host (int (default 3478 $externalPorts.udp))) -}}
  {{- $browserUrls = append $browserUrls (printf "turn:%s:%d?transport=tcp" $host (int (default 3478 $externalPorts.tcp))) -}}
  {{- if default false (default (dict) $turn.tls).enabled -}}
    {{- $browserUrls = append $browserUrls (printf "turns:%s:%d?transport=tcp" $host (int (default 5349 $externalPorts.tls))) -}}
  {{- end -}}
{{- end -}}
{{- range $key := list "turnUrls" "peerTurnUrls" -}}
  {{- $urls := default (list) (get $ice $key) -}}
  {{- if not (kindIs "slice" $urls) -}}
    {{- fail (printf "webrtc.iceCredentials.%s must be a list of turn:/turns: URLs" $key) -}}
  {{- end -}}
  {{- range $url := $urls -}}
    {{- if not (and (kindIs "string" $url) (regexMatch $turnUrlPattern $url)) -}}
      {{- fail (printf "webrtc.iceCredentials.%s entries must be turn:/turns: URLs with a host, optional port and optional transport=udp|tcp; credentials are forbidden" $key) -}}
    {{- end -}}
    {{- if and (eq $key "peerTurnUrls") (not (regexMatch $peerTurnUrlPattern $url)) -}}
      {{- fail "webrtc.iceCredentials.peerTurnUrls entries must be turn: URLs with transport omitted or transport=udp; turns: and transport=tcp are not allocated by core-elx" -}}
    {{- end -}}
    {{- if eq $key "turnUrls" -}}
      {{- $browserUrls = append $browserUrls $url -}}
    {{- else -}}
      {{- $peerUrls = append $peerUrls $url -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- if gt (len $browserUrls) 8 -}}
  {{- fail "webrtc.iceCredentials allows at most 8 browser TURN URLs" -}}
{{- end -}}
{{- if eq $backend "static_secret" -}}
  {{- if eq (default "" $staticSecret.existingSecretName) "" -}}
    {{- fail "webrtc.iceCredentials.staticSecret.existingSecretName is required when webrtc.iceCredentials.backend=static_secret" -}}
  {{- end -}}
  {{- if eq (default "" $staticSecret.secretKey) "" -}}
    {{- fail "webrtc.iceCredentials.staticSecret.secretKey is required when webrtc.iceCredentials.backend=static_secret" -}}
  {{- end -}}
  {{- if eq (len $browserUrls) 0 -}}
    {{- fail "webrtc.iceCredentials.backend=static_secret needs browser TURN URLs: enable webrtc.turnServer or set webrtc.iceCredentials.turnUrls" -}}
  {{- end -}}
  {{- if and (eq (len $peerUrls) 0) (not $turnEnabled) -}}
    {{- fail "webrtc.iceCredentials.backend=static_secret needs a TURN URL core-elx can reach: enable webrtc.turnServer or set webrtc.iceCredentials.peerTurnUrls" -}}
  {{- end -}}
{{- end -}}
{{- toYaml (dict "backend" $backend "ttlSeconds" $ttl "secretName" (default "" $staticSecret.existingSecretName) "secretKey" (default "shared-secret" $staticSecret.secretKey) "browserTurnUrls" $browserUrls "peerTurnUrls" $peerUrls "peerBackend" (ternary "none" $backend (eq (len $peerUrls) 0)) "turnServer" $turnEnabled "mediaPortMin" $mediaPortMin "mediaPortMax" $mediaPortMax) -}}
{{- end -}}

{{- define "serviceradar.webrtcTurnServerName" -}}
{{- printf "%s-turn" (include "serviceradar.fullname" .) -}}
{{- end -}}

{{/*
Headless Service that resolves to one address per media-serving pod. The relay
sends to those addresses only.
*/}}
{{- define "serviceradar.webrtcMediaServiceName" -}}
{{- printf "%s-webrtc-media" (include "serviceradar.fullname" .) -}}
{{- end -}}

{{/*
Values of the TURN server that ran before serviceradar-turn-relay. Dropping them
silently could relay from an image, or with limits, the operator did not ask for.
*/}}
{{- define "serviceradar.webrtcTurnRemovedValues" -}}
{{- $turn := .Values.webrtc.turnServer -}}
{{- $removed := list -}}
{{- range $key := list "image" "singleHop" "mediaPeerCIDRs" "deniedPeerCIDRs" "maxPermissions" -}}
  {{- if hasKey $turn $key -}}
    {{- $removed = append $removed (printf "webrtc.turnServer.%s" $key) -}}
  {{- end -}}
{{- end -}}
{{- if gt (len $removed) 0 -}}
  {{- fail (printf "%s no longer exists: remove it from your values. The chart now runs ServiceRadar's own TURN relay (image serviceradar-turn-relay; set image.registry, image.tags.turnRelay or image.digests.turnRelay to change it). It relays only to core-elx on webrtc.media.portRange, so it needs no peer lists. After an upgrade with --reuse-values, use --reset-then-reuse-values instead. See the upgrade notes in docs/docs/webrtc-turn-relay.md" (join ", " $removed)) -}}
{{- end -}}
{{- end -}}

{{/*
Relay ports of the chart-managed TURN relay, as YAML with min and max.
  {{ include "serviceradar.webrtcRelayPorts" .Values.webrtc.turnServer | fromYaml }}
*/}}
{{- define "serviceradar.webrtcRelayPorts" -}}
{{- $range := default (dict) .relayPortRange -}}
{{- $min := 49160 -}}
{{- if not (kindIs "invalid" $range.min) -}}
  {{- $min = int $range.min -}}
{{- end -}}
{{- $max := 50159 -}}
{{- if not (kindIs "invalid" $range.max) -}}
  {{- $max = int $range.max -}}
{{- end -}}
{{- if or (lt $min 1025) (gt $max 65535) (gt $min $max) -}}
  {{- fail "webrtc.turnServer.relayPortRange must satisfy 1025 <= min <= max <= 65535" -}}
{{- end -}}
{{- if gt (sub $max $min) 999 -}}
  {{- fail "webrtc.turnServer.relayPortRange may span at most 1000 ports" -}}
{{- end -}}
{{- toYaml (dict "min" $min "max" $max) -}}
{{- end -}}

{{/*
GOMEMLIMIT for a Kubernetes memory limit, in bytes: half of it. The kernel charges
the socket buffers of a pod to the same limit, outside the Go heap. Empty when
there is no limit.
  {{ include "serviceradar.goMemoryLimit" "1Gi" }}
*/}}
{{- define "serviceradar.goMemoryLimit" -}}
{{- $quantity := "" -}}
{{- if and (kindIs "float64" .) (eq (floor .) .) -}}
  {{- $quantity = printf "%.0f" . -}}
{{- else if not (kindIs "invalid" .) -}}
  {{- $quantity = trim (toString .) -}}
{{- end -}}
{{- if $quantity -}}
  {{- if not (regexMatch `^[0-9]+(\.[0-9]+)?(k|M|G|T|Ki|Mi|Gi|Ti)?$` $quantity) -}}
    {{- fail (printf "memory limit %q must be a number with an optional k, M, G, T, Ki, Mi, Gi or Ti" $quantity) -}}
  {{- end -}}
  {{- $units := dict "" 1 "k" 1000 "M" 1000000 "G" 1000000000 "T" 1000000000000 "Ki" 1024 "Mi" 1048576 "Gi" 1073741824 "Ti" 1099511627776 -}}
  {{- $unit := regexFind `[A-Za-z]+$` $quantity -}}
  {{- $limit := mulf (trimSuffix $unit $quantity | float64) (get $units $unit) 0.5 | int64 -}}
  {{- if le $limit 0 -}}
    {{- fail (printf "memory limit %q must be greater than zero" $quantity) -}}
  {{- end -}}
  {{- $limit -}}
{{- end -}}
{{- end -}}

{{/*
ICE credential provider env for web-ng (audience "browser") or core-elx
(audience "peer"). Usage:
  {{ include "serviceradar.webrtcIceEnv" (dict "ice" $webrtcIce "audience" "browser") }}
*/}}
{{- define "serviceradar.webrtcIceEnv" -}}
- name: SERVICERADAR_WEBRTC_ICE_BACKEND
  value: {{ .ice.backend | quote }}
{{- if eq .ice.backend "static_secret" }}
- name: SERVICERADAR_WEBRTC_ICE_CREDENTIAL_TTL_SECONDS
  value: {{ .ice.ttlSeconds | quote }}
- name: SERVICERADAR_WEBRTC_TURN_SHARED_SECRET_FILE
  value: "/etc/serviceradar/webrtc-turn/shared-secret"
- name: SERVICERADAR_WEBRTC_TURN_URLS_JSON
  value: {{ toJson (ternary .ice.browserTurnUrls .ice.peerTurnUrls (eq .audience "browser")) | quote }}
{{- end }}
{{- end -}}

{{/*
Media port range, single-hop TURN host, and relay status address env for
core-elx: remote desktop peers get the browser's ICE servers and must not
allocate on the chart-managed relay, and core collects status from its
headless status Service. Nothing renders without the chart-managed relay, so
core-elx keeps binding ephemeral ports and collects no relay status otherwise.
  {{ include "serviceradar.webrtcMediaEnv" (dict "ice" $webrtcIce "values" .Values "namespace" .Release.Namespace "turnServerName" (include "serviceradar.webrtcTurnServerName" .)) }}
*/}}
{{- define "serviceradar.webrtcMediaEnv" -}}
{{- if .ice.turnServer -}}
- name: SERVICERADAR_WEBRTC_MEDIA_PORT_RANGE
  value: {{ printf "%d-%d" (int .ice.mediaPortMin) (int .ice.mediaPortMax) | quote }}
- name: SERVICERADAR_WEBRTC_SINGLE_HOP_TURN_HOST
  value: {{ .values.webrtc.turnServer.externalHostname | quote }}
- name: SERVICERADAR_WEBRTC_RELAY_STATUS_ADDRESS
  value: {{ printf "%s-status.%s.svc.cluster.local:9478" .turnServerName .namespace | quote }}
{{- end -}}
{{- end -}}

{{- define "serviceradar.webrtcIceVolumeMount" -}}
{{- if eq .backend "static_secret" -}}
- name: webrtc-turn-shared-secret
  mountPath: /etc/serviceradar/webrtc-turn
  readOnly: true
{{- end }}
{{- end -}}

{{- define "serviceradar.webrtcIceVolume" -}}
{{- if eq .backend "static_secret" -}}
- name: webrtc-turn-shared-secret
  secret:
    secretName: {{ .secretName | quote }}
    defaultMode: 0440
    items:
      - key: {{ .secretKey | quote }}
        path: shared-secret
{{- end }}
{{- end -}}

{{/*
Convert a Kubernetes storage quantity to whole GiB.

Three CNPG WAL parameters derive from cnpg.storageSize, and pg_wal shares the data
PVC, so a mis-parsed size is a disk-exhaustion bug rather than a cosmetic one. The
pattern this replaces stripped the unit instead of converting it, which rendered a
1Ti volume as "1" and collapsed its WAL cap to the 10GB floor.

A bare number is BYTES in Kubernetes, not GiB -- mapping it to GiB turns
storageSize: 107374182400 into 4294967296 GiB and an effectively unbounded cap,
which is the exact condition the WAL cap guard exists to prevent.

Fails loudly on anything it cannot compute rather than guessing.
*/}}
{{- define "serviceradar.storageGiB" -}}
{{- div (int64 (include "serviceradar.quantityBytes" (default "250Gi" .))) 1073741824 -}}
{{- end -}}

{{/*
Convert a Kubernetes storage quantity to bytes (see serviceradar.storageGiB for why
a bare number is bytes and why a fraction fails). Kubernetes units are
case-sensitive: Gi is 2^30 and G is 10^9.
*/}}
{{- define "serviceradar.quantityBytes" -}}
{{- /* fromYaml decodes every number as float64, so an integer size that crossed
       the effectiveCNPG round-trip arrives as e.g. 1.073741824e+11. Accept
       whole floats exactly (as natsSizeBytes does); fractions still fail. */ -}}
{{- $raw := "" -}}
{{- if kindIs "float64" . -}}
{{- if ne (floor .) . -}}
{{- fail (printf "storage size %v must be a whole number; use e.g. 1536Gi instead of 1.5Ti" .) -}}
{{- end -}}
{{- $raw = printf "%.0f" . -}}
{{- else -}}
{{- $raw = trim (toString .) -}}
{{- end -}}
{{- if contains "." $raw -}}
{{- fail (printf "storage size %q must be a whole number; use e.g. 1536Gi instead of 1.5Ti" $raw) -}}
{{- end -}}
{{- $num := regexReplaceAll "[^0-9]" $raw "" -}}
{{- if eq $num "" -}}
{{- fail (printf "storage size %q has no numeric component" $raw) -}}
{{- end -}}
{{- $n := int64 $num -}}
{{- $unit := regexReplaceAll "[0-9]" $raw "" -}}
{{- $bytes := int64 0 -}}
{{- if eq $unit "Ki" -}}{{- $bytes = mul $n 1024 -}}
{{- else if eq $unit "Mi" -}}{{- $bytes = mul $n 1048576 -}}
{{- else if eq $unit "Gi" -}}{{- $bytes = mul $n 1073741824 -}}
{{- else if eq $unit "Ti" -}}{{- $bytes = mul $n 1099511627776 -}}
{{- else if eq $unit "Pi" -}}{{- $bytes = mul $n 1125899906842624 -}}
{{- else if eq $unit "k" -}}{{- $bytes = mul $n 1000 -}}
{{- else if eq $unit "M" -}}{{- $bytes = mul $n 1000000 -}}
{{- else if eq $unit "G" -}}{{- $bytes = mul $n 1000000000 -}}
{{- else if eq $unit "T" -}}{{- $bytes = mul $n 1000000000000 -}}
{{- else if eq $unit "P" -}}{{- $bytes = mul $n 1000000000000000 -}}
{{- else if eq $unit "" -}}{{- $bytes = $n -}}
{{- else -}}
{{- fail (printf "storage size %q uses unsupported unit %q; use Ki/Mi/Gi/Ti/Pi or k/M/G/T/P" $raw $unit) -}}
{{- end -}}
{{- $bytes -}}
{{- end -}}

{{/*
WAL sizing budget derived from a storage quantity, emitted as a dict:
  maxSlotWalKeepSize, maxWalSize, minWalSize (PostgreSQL units), maxWalGiB.

pg_wal shares the data PVC, so every value here is bounded relative to the volume.
The 1GB max_wal_size floor is deliberate: it guarantees an install of ~28Gi or less
spends no extra WAL disk at all, keeping PostgreSQL's own default.
*/}}
{{- define "serviceradar.walBudget" -}}
{{- $storeGiB := int64 (include "serviceradar.storageGiB" .) -}}
{{- $cap := div (mul $storeGiB 30) 100 -}}
{{- if lt $cap 10 -}}{{- $cap = int64 10 -}}{{- end -}}
{{- $half := div $storeGiB 2 -}}
{{- if gt $cap $half -}}{{- $cap = $half -}}{{- end -}}
{{- if lt $cap 1 -}}{{- $cap = int64 1 -}}{{- end -}}
{{- $maxWalGiB := div (mul $storeGiB 7) 100 -}}
{{- if lt $maxWalGiB 1 -}}{{- $maxWalGiB = int64 1 -}}{{- end -}}
{{- if gt $maxWalGiB 8 -}}{{- $maxWalGiB = int64 8 -}}{{- end -}}
{{- $minWalMB := div (mul $maxWalGiB 1024) 8 -}}
{{- if lt $minWalMB 256 -}}{{- $minWalMB = int64 256 -}}{{- end -}}
{{- if gt $minWalMB 1024 -}}{{- $minWalMB = int64 1024 -}}{{- end -}}
{{- dict "maxSlotWalKeepSize" (printf "%dGB" $cap) "maxWalSize" (printf "%dGB" $maxWalGiB) "minWalSize" (printf "%dMB" $minWalMB) "maxWalGiB" $maxWalGiB | toJson -}}
{{- end -}}

{{/*
JetStream storage budget (openspec change update-jetstream-storage-budget).

NATS reserves a stream's full max_bytes on every server holding a replica and
refuses to place a stream when no server has that much of max_file_store left
(err 10005). The chart therefore owns every reservation ServiceRadar creates:
it resolves each from its own value or the selected sizing profile
(files/jetstream-profiles.yaml, nats.jetstream.profile), renders it into the
environment of the component that creates the stream, and checks the total at
render time. Moving to a larger profile: docs/nats-jetstream-profile-runbook.md.
*/}}

{{/*
A size in the NATS quantity grammar, as bytes. NATS lower-cases the suffix:
k/m/g/t are powers of 1000 and kb/ki/kib (and the m/g/t equivalents) are powers
of 1024, so 30G is 30000000000 and 30Gi is 32212254720. A bare number is bytes.
Fails on anything NATS would not read as a positive size.
Takes (dict "value" <raw> "what" <value path, for the error>).
*/}}
{{- define "serviceradar.natsSizeBytes" -}}
{{- $v := .value -}}
{{- $raw := "" -}}
{{- if kindIs "float64" $v -}}
{{- if ne (floor $v) $v -}}
{{- fail (printf "%s: %v is not a whole number of bytes" .what $v) -}}
{{- end -}}
{{- $raw = printf "%.0f" $v -}}
{{- else -}}
{{- $raw = trim (toString $v) -}}
{{- end -}}
{{- if not (regexMatch "^[1-9][0-9]*[A-Za-z]*$" $raw) -}}
{{- fail (printf "%s: %q is not a positive size; use a whole number of bytes or a NATS quantity such as 30G (10^9 bytes) or 30Gi (2^30 bytes)" .what $raw) -}}
{{- end -}}
{{- $n := int64 (regexReplaceAll "^([0-9]+)[A-Za-z]*$" $raw "${1}") -}}
{{- $unit := lower (regexReplaceAll "^[0-9]+([A-Za-z]*)$" $raw "${1}") -}}
{{- $mult := dict "" 1 "k" 1000 "kb" 1024 "ki" 1024 "kib" 1024 "m" 1000000 "mb" 1048576 "mi" 1048576 "mib" 1048576 "g" 1000000000 "gb" 1073741824 "gi" 1073741824 "gib" 1073741824 "t" 1000000000000 "tb" 1099511627776 "ti" 1099511627776 "tib" 1099511627776 -}}
{{- if not (hasKey $mult $unit) -}}
{{- fail (printf "%s: %q uses unit %q, which NATS does not read; use k/M/G/T (powers of 1000) or Ki/Mi/Gi/Ti (powers of 1024)" .what $raw $unit) -}}
{{- end -}}
{{- mul $n (index $mult $unit) -}}
{{- end -}}

{{/*
A JetStream replica count: an integer from 1 to 5 (the NATS maximum).
Takes (dict "value" <raw> "what" <value path, for the error>).
*/}}
{{- define "serviceradar.jetstreamReplicaCount" -}}
{{- $raw := trim (toString .value) -}}
{{- if not (regexMatch "^[1-5]$" $raw) -}}
{{- fail (printf "%s: %q is not a JetStream replica count; use an integer from 1 to 5" .what $raw) -}}
{{- end -}}
{{- $raw -}}
{{- end -}}

{{/*
The JetStream replica count the chart renders: min(configured, nats.replicas)
when the chart deploys NATS itself (the same gate as templates/nats.yaml), so a
standalone server never gets a stream with R>1, which nats-server rejects
(JSStreamReplicasNotSupportedErr), and a cluster never gets more replicas than
it has servers. Against an external NATS the configured value is kept: the
chart does not know its size. Every stream replica count the chart renders goes
through here, and so does the budget.
Takes (dict "root" <root context> "value" <raw> "what" <value path, for the error>).
*/}}
{{- define "serviceradar.jetstreamEffectiveReplicas" -}}
{{- $r := int64 (include "serviceradar.jetstreamReplicaCount" (dict "value" .value "what" .what)) -}}
{{- $nats := default (dict) .root.Values.nats -}}
{{- if or (not (hasKey $nats "enabled")) $nats.enabled -}}
{{- $servers := int64 (default 1 $nats.replicas) -}}
{{- if gt $r $servers -}}{{- $r = $servers -}}{{- end -}}
{{- end -}}
{{- $r -}}
{{- end -}}

{{/*
SERVICERADAR_JS_<STREAM>_<SUFFIX>, where <STREAM> is the stream name upper-cased
with every other character replaced by "_" (design D7). This is the name every
size-owning component reads, e.g. SERVICERADAR_JS_KV_SERVICERADAR_DATASVC_MAX_BYTES.
Takes (dict "stream" <stream name> "suffix" <MAX_BYTES|REPLICAS|...>).
*/}}
{{- define "serviceradar.jetstreamEnvName" -}}
{{- printf "SERVICERADAR_JS_%s_%s" (regexReplaceAll "[^A-Z0-9]" (upper .stream) "_") .suffix -}}
{{- end -}}

{{/*
Every JetStream reservation, resolved, plus the render-time budget, as JSON.
Templates read sizes from here, so the value a component is given is the value
the budget counted. A size is the explicit chart value when set, otherwise the
selected profile's; a replica count is the explicit value when set, otherwise
the profile default.

Budget (design D5), with n = nats.replicas:
  full   = streams with replicas >= n (a replica on every server)
  spread = streams with replicas <  n
  need   = sum(max_bytes of full)
         + ceil(sum(max_bytes * replicas of spread) / n)
         + max(max_bytes of spread)
and need must not exceed 85% of max_file_store. flows and ARANCINI_CAUSAL are
counted at the collector's size whether or not the collector is enabled: a
collector that claimed its stream keeps that size after it is disabled. The
EventWriter fallbacks for them are not counted, so they must not exceed it.

max_file_store must also stay within 94% of nats.persistence.size. That check
is about the disk, and nats.jetstream.allowOvercommit does not skip it.
*/}}
{{- define "serviceradar.jetstreamBudget" -}}
{{- $v := .Values -}}
{{- $nats := default (dict) $v.nats -}}
{{- $js := default (dict) $nats.jetstream -}}
{{- $persistence := default (dict) $nats.persistence -}}
{{- $profileName := toString (default "small" $js.profile) -}}
{{- $data := .Files.Get "files/jetstream-profiles.yaml" | fromYaml -}}
{{- $profiles := default (dict) $data.profiles -}}
{{- if not (hasKey $profiles $profileName) -}}
{{- fail (printf "nats.jetstream.profile %q is not a JetStream sizing profile; use one of: %s" $profileName (keys $profiles | sortAlpha | join ", ")) -}}
{{- end -}}
{{- $profile := index $profiles $profileName -}}
{{- $natsReplicas := int64 (default 1 $nats.replicas) -}}
{{- /* A one- or two-server NATS takes the profile's single-server table (the
     Compose sizes): with R3 streams on every server and fewer servers to spread
     the R1 streams over, the three-server table does not fit. */ -}}
{{- $profileSizes := default (dict) $profile.sizes -}}
{{- $sizeTable := "sizes" -}}
{{- if and (lt $natsReplicas 3) $profile.singleServerSizes -}}
{{- $profileSizes = $profile.singleServerSizes -}}
{{- $sizeTable = "singleServerSizes" -}}
{{- end -}}
{{- $profileReplicas := default (dict) $data.replicas -}}
{{- $profileSource := printf "nats.jetstream.profile=%s" $profileName -}}
{{- if eq $sizeTable "singleServerSizes" -}}
{{- $profileSource = printf "nats.jetstream.profile=%s single-server" $profileName -}}
{{- end -}}
{{- $mfsRaw := $profile.maxFileStore -}}
{{- $mfsSource := $profileSource -}}
{{- if and (not (kindIs "invalid" $js.maxFileStore)) (ne (toString $js.maxFileStore) "") -}}
{{- $mfsRaw = $js.maxFileStore -}}
{{- $mfsSource = "nats.jetstream.maxFileStore" -}}
{{- end -}}
{{- $maxFileStore := int64 (include "serviceradar.natsSizeBytes" (dict "value" $mfsRaw "what" $mfsSource)) -}}
{{- $pvcSize := toString (default "30Gi" $persistence.size) -}}
{{- $pvcBytes := int64 (include "serviceradar.quantityBytes" $pvcSize) -}}

{{- $datasvc := default (dict) $v.datasvc -}}
{{- $logCollector := default (dict) $v.logCollector -}}
{{- $flowCfg := default (dict) (default (dict) $v.flowCollector).config -}}
{{- $bmpCfg := default (dict) (default (dict) $v.bmpCollector).config -}}
{{- $webNg := default (dict) $v.webNg -}}
{{- $pluginStorage := default (dict) $webNg.pluginStorage -}}
{{- $fieldSurvey := default (dict) $webNg.fieldSurveyArtifactStore -}}
{{- $core := default (dict) $v.core -}}
{{- $threatIntel := default (dict) $core.threatIntelRawPayloadStore -}}
{{- $ewStreams := default (dict) (default (dict) $core.eventWriter).streams -}}

{{- $entries := list
  (dict "id" "datasvcKV" "stream" "KV_serviceradar-datasvc" "source" "datasvc.bucketMaxBytes" "value" $datasvc.bucketMaxBytes "replicaSource" "datasvc.jetstreamReplicas" "replicaValue" $datasvc.jetstreamReplicas "counted" true)
  (dict "id" "datasvcObjects" "stream" "OBJ_serviceradar-objects" "source" "datasvc.objectStoreBytes" "value" $datasvc.objectStoreBytes "replicaSource" "datasvc.jetstreamReplicas" "replicaValue" $datasvc.jetstreamReplicas "counted" true)
  (dict "id" "events" "stream" "events" "source" "logCollector.streamMaxBytes" "value" $logCollector.streamMaxBytes "replicaSource" "logCollector.streamReplicas" "replicaValue" $logCollector.streamReplicas "counted" true)
  (dict "id" "flows" "stream" (toString (default "flows" $flowCfg.stream_name)) "source" "flowCollector.config.stream_max_bytes" "value" $flowCfg.stream_max_bytes "replicaSource" "flowCollector.config.stream_replicas" "replicaValue" $flowCfg.stream_replicas "counted" true)
  (dict "id" "plugins" "stream" (printf "OBJ_%s" (default "serviceradar_plugins" $pluginStorage.jetstreamBucket)) "source" "webNg.pluginStorage.jetstreamMaxBucketBytes" "value" $pluginStorage.jetstreamMaxBucketBytes "replicaSource" "webNg.pluginStorage.jetstreamReplicas" "replicaValue" $pluginStorage.jetstreamReplicas "counted" true)
  (dict "id" "arancini" "stream" (toString (default "ARANCINI_CAUSAL" $bmpCfg.streamName)) "source" "bmpCollector.config.streamMaxBytes" "value" $bmpCfg.streamMaxBytes "replicaSource" "bmpCollector.config.streamReplicas" "replicaValue" $bmpCfg.streamReplicas "counted" true)
-}}
{{- range $name := list "metrics" "k8s_inventory" "analytics_predictions" "mtr_results" "scan_results" "trivy_reports" -}}
{{- $ewStream := default (dict) (index $ewStreams $name) -}}
{{- $entries = append $entries (dict "id" $name "stream" $name "source" (printf "core.eventWriter.streams.%s.maxBytes" $name) "value" $ewStream.maxBytes "replicaSource" (printf "core.eventWriter.streams.%s.replicas" $name) "replicaValue" $ewStream.replicas "counted" true) -}}
{{- end -}}
{{- $ewFlows := default (dict) (index $ewStreams "flows") -}}
{{- $ewArancini := default (dict) (index $ewStreams "ARANCINI_CAUSAL") -}}
{{- $ewNotifications := default (dict) (index $ewStreams "notifications") -}}
{{- $ewEdgeRecord := default (dict) (index $ewStreams "telemetry_edge_record_v1_bulk") -}}
{{- $ewEdgeRecordAudit := default (dict) (index $ewStreams "telemetry_edge_record_audit_v1_bulk") -}}
{{- $ewEdgeRecordQuarantine := default (dict) (index $ewStreams "telemetry_edge_record_security_quarantine_v1_bulk") -}}
{{- $ewEdgeRecordDeadLetter := default (dict) (index $ewStreams "telemetry_edge_record_dlq_v1_bulk") -}}
{{- $ewEdgeRecordRecovery := default (dict) (index $ewStreams "telemetry_edge_record_recovery_v1") -}}
{{- $ewExposureTransitions := default (dict) (index $ewStreams "exposure_transitions") -}}
{{- $ewExposureDimensions := default (dict) (index $ewStreams "exposure_dimensions") -}}
{{- $ewAddonRecords := default (dict) (index $ewStreams "addon_records") -}}
{{- $ewAddonReturns := default (dict) (index $ewStreams "addon_returns") -}}
{{- $entries = concat $entries (list
  (dict "id" "notifications" "stream" "NOTIFICATIONS" "source" "core.eventWriter.streams.notifications.maxBytes" "value" $ewNotifications.maxBytes "replicaSource" "core.eventWriter.streams.notifications.replicas" "replicaValue" $ewNotifications.replicas "counted" true)
  (dict "id" "telemetry_edge_record_v1_bulk" "stream" "TELEMETRY_EDGE_RECORD_V1_BULK" "source" "core.eventWriter.streams.telemetry_edge_record_v1_bulk.maxBytes" "value" $ewEdgeRecord.maxBytes "replicaSource" "core.eventWriter.streams.telemetry_edge_record_v1_bulk.replicas" "replicaValue" $ewEdgeRecord.replicas "counted" true)
  (dict "id" "telemetry_edge_record_audit_v1_bulk" "stream" "TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK" "source" "core.eventWriter.streams.telemetry_edge_record_audit_v1_bulk.maxBytes" "value" $ewEdgeRecordAudit.maxBytes "replicaSource" "core.eventWriter.streams.telemetry_edge_record_audit_v1_bulk.replicas" "replicaValue" $ewEdgeRecordAudit.replicas "counted" true)
  (dict "id" "telemetry_edge_record_security_quarantine_v1_bulk" "stream" "TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK" "source" "core.eventWriter.streams.telemetry_edge_record_security_quarantine_v1_bulk.maxBytes" "value" $ewEdgeRecordQuarantine.maxBytes "replicaSource" "core.eventWriter.streams.telemetry_edge_record_security_quarantine_v1_bulk.replicas" "replicaValue" $ewEdgeRecordQuarantine.replicas "counted" true)
  (dict "id" "telemetry_edge_record_dlq_v1_bulk" "stream" "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK" "source" "core.eventWriter.streams.telemetry_edge_record_dlq_v1_bulk.maxBytes" "value" $ewEdgeRecordDeadLetter.maxBytes "replicaSource" "core.eventWriter.streams.telemetry_edge_record_dlq_v1_bulk.replicas" "replicaValue" $ewEdgeRecordDeadLetter.replicas "counted" true)
  (dict "id" "telemetry_edge_record_recovery_v1" "stream" "TELEMETRY_EDGE_RECORD_RECOVERY_V1" "source" "core.eventWriter.streams.telemetry_edge_record_recovery_v1.maxBytes" "value" $ewEdgeRecordRecovery.maxBytes "replicaSource" "core.eventWriter.streams.telemetry_edge_record_recovery_v1.replicas" "replicaValue" $ewEdgeRecordRecovery.replicas "counted" true)
  (dict "id" "exposureTransitions" "stream" "EXPOSURE_TRANSITIONS" "source" "core.eventWriter.streams.exposure_transitions.maxBytes" "value" $ewExposureTransitions.maxBytes "replicaSource" "core.eventWriter.streams.exposure_transitions.replicas" "replicaValue" $ewExposureTransitions.replicas "counted" true)
  (dict "id" "exposureDimensions" "stream" "EXPOSURE_DIMENSIONS" "source" "core.eventWriter.streams.exposure_dimensions.maxBytes" "value" $ewExposureDimensions.maxBytes "replicaSource" "core.eventWriter.streams.exposure_dimensions.replicas" "replicaValue" $ewExposureDimensions.replicas "counted" true)
  (dict "id" "addonRecords" "stream" "ADDON_RECORDS" "source" "core.eventWriter.streams.addon_records.maxBytes" "value" $ewAddonRecords.maxBytes "replicaSource" "core.eventWriter.streams.addon_records.replicas" "replicaValue" $ewAddonRecords.replicas "replicaFloor" true "counted" true)
  (dict "id" "addonReturns" "stream" "ADDON_RETURNS" "source" "core.eventWriter.streams.addon_returns.maxBytes" "value" $ewAddonReturns.maxBytes "replicaSource" "core.eventWriter.streams.addon_returns.replicas" "replicaValue" $ewAddonReturns.replicas "replicaFloor" true "counted" true)
  (dict "id" "exposureRecovery" "stream" "EXPOSURE_RECOVERY" "source" "fixed exposure recovery reservation" "value" "64Mi" "replicaSource" "fixed exposure recovery replicas" "replicaValue" 3 "counted" true)
  (dict "id" "fieldsurvey" "stream" (printf "OBJ_%s" (default "serviceradar_fieldsurvey" $fieldSurvey.jetstreamBucket)) "source" "webNg.fieldSurveyArtifactStore.jetstreamMaxBucketBytes" "value" $fieldSurvey.jetstreamMaxBucketBytes "replicaSource" "" "replicaValue" nil "counted" true)
  (dict "id" "threatIntel" "stream" "OBJ_serviceradar_threat_intel" "source" "core.threatIntelRawPayloadStore.jetstreamMaxBucketBytes" "value" $threatIntel.jetstreamMaxBucketBytes "replicaSource" "" "replicaValue" nil "counted" true)
  (dict "id" "flowsFallback" "stream" "flows" "source" "core.eventWriter.streams.flows.maxBytes" "value" $ewFlows.maxBytes "replicaSource" "core.eventWriter.streams.flows.replicas" "replicaValue" $ewFlows.replicas "counted" false)
  (dict "id" "aranciniFallback" "stream" "ARANCINI_CAUSAL" "source" "core.eventWriter.streams.ARANCINI_CAUSAL.maxBytes" "value" $ewArancini.maxBytes "replicaSource" "core.eventWriter.streams.ARANCINI_CAUSAL.replicas" "replicaValue" $ewArancini.replicas "counted" false)
) -}}

{{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) $v.telemetryWriter) "enabled")) "true" -}}
{{- $compact := has $profileName (list "compact" "tenant-2g") -}}
{{- $state := ternary "256Mi" (ternary "8Gi" "1Gi" (eq $profileName "large")) $compact -}}
{{- $dlq := ternary "128Mi" (ternary "4Gi" "512Mi" (eq $profileName "large")) $compact -}}
{{- $candidates := ternary "64Mi" (ternary "2Gi" "256Mi" (eq $profileName "large")) $compact -}}
{{- $writerReplicas := ternary 1 3 $compact -}}
{{- $snmpOverride := trim (toString (default "" (default (dict) $core.extraEnv).SERVICERADAR_JS_SNMP_TRAPS_MAX_BYTES)) -}}
{{- $snmp := ternary $snmpOverride $state (and (regexMatch "^[0-9]+$" $snmpOverride) (gt (int64 $snmpOverride) 0)) -}}
{{- $writerSizes := dict "STATE_V1" $state "SNMP_TRAPS" $snmp "TELEMETRY_DLQ_V1" $dlq "ALERT_CANDIDATES_V1_S0" $candidates "TELEMETRY_WRITER_HEALTH" "16Mi" "KV_telemetry_block_leases" "4Mi" "KV_SERVICERADAR_WRITER_LEASES" "4Mi" "KV_serviceradar_cutover" "1Mi" "KV_SERVICERADAR_WRITER_SNAPSHOTS" "64Mi" "OBJ_SERVICERADAR_WRITER_PAYLOADS" "512Mi" -}}
{{- range $stream, $size := $writerSizes -}}
{{- $snapshot := has $stream (list "KV_SERVICERADAR_WRITER_SNAPSHOTS" "OBJ_SERVICERADAR_WRITER_PAYLOADS") -}}
{{- $entries = append $entries (dict "id" $stream "stream" $stream "source" "telemetryWriter.enabled" "value" $size "replicaSource" "telemetryWriter.enabled" "replicaValue" (ternary 1 $writerReplicas $snapshot) "counted" true) -}}
{{- end -}}
{{- end -}}

{{- if eq (include "serviceradar.boolDefaultTrue" (list (default (dict) $v.anomalyScorer) "enabled")) "true" -}}
{{- $compact := has $profileName (list "compact" "tenant-2g") -}}
{{- $scorerReplicas := ternary 1 3 $compact -}}
{{- $entries = append $entries (dict "id" "KV_anomaly_scorer_leases" "stream" "KV_anomaly_scorer_leases" "source" "anomalyScorer.enabled" "value" "4Mi" "replicaSource" "anomalyScorer.enabled" "replicaValue" $scorerReplicas "counted" true) -}}
{{- end -}}

{{- /* The Vantage addon's media worker creates its jobs and results streams itself at
     fixed sizes, one replica each; the chart cannot change them, so it counts them
     while vantage is enabled. */ -}}
{{- if eq (include "serviceradar.vantageEnabled" .) "true" -}}
{{- $entries = concat $entries (list
  (dict "id" "cameraMediaJobs" "stream" "CAMERA_MEDIA_JOBS" "source" "fixed Vantage media worker jobs reservation" "value" "512Mi" "replicaSource" "fixed media worker stream replicas" "replicaValue" 1 "counted" true)
  (dict "id" "cameraMediaResults" "stream" "CAMERA_MEDIA_RESULTS" "source" "fixed Vantage media worker results reservation" "value" "2Gi" "replicaSource" "fixed media worker stream replicas" "replicaValue" 1 "counted" true)
) -}}
{{- end -}}

{{- /* Native NATS MQTT ingress (opt-in): reserve MQTT_EVENTS when enabled, and
     also reserve JetStream storage for NATS's internal $MQTT_* QoS 1 state
     streams when qos1.enabled is true. Counted only when nats.mqtt.enabled=true
     so profiles with tight headroom (medium, tenant-2g) stay unaffected when
     MQTT is disabled. */ -}}
{{- if eq (include "serviceradar.natsMqttEnabled" .) "true" -}}
{{- $mqtt := default (dict) $nats.mqtt -}}
{{- $mqttStream := default (dict) $mqtt.stream -}}
{{- $mqttStreamMaxBytes := default "256Mi" $mqttStream.maxBytes -}}
{{- $mqttStreamReplicas := default 1 $mqttStream.replicas -}}
{{- $entries = append $entries (dict "id" "mqttEvents" "stream" "MQTT_EVENTS" "source" "nats.mqtt.stream.maxBytes" "value" $mqttStreamMaxBytes "replicaSource" "nats.mqtt.stream.replicas" "replicaValue" $mqttStreamReplicas "counted" true) -}}
{{- $mqttQos1 := default (dict) $mqtt.qos1 -}}
{{- $mqttQos1Enabled := eq (include "serviceradar.strictBool" (dict "name" "nats.mqtt.qos1.enabled" "value" $mqttQos1.enabled "default" false)) "true" -}}
{{- if $mqttQos1Enabled -}}
{{- $mqttQos1MaxBytes := default "256Mi" $mqttQos1.maxBytes -}}
{{- $mqttQos1Replicas := default 3 $mqttQos1.replicas -}}
{{- $entries = append $entries (dict "id" "mqttQos1" "stream" "$MQTT_*" "source" "nats.mqtt.qos1.maxBytes" "value" $mqttQos1MaxBytes "replicaSource" "nats.mqtt.qos1.replicas" "replicaValue" $mqttQos1Replicas "counted" true) -}}
{{- end -}}
{{- end -}}

{{- $events := .Values.cameraRecordingEvents -}}
{{- $capture := eq (include "serviceradar.cameraRecordingEventsEnabled" .) "true" -}}
{{- $removed := eq (include "serviceradar.strictBool" (dict "name" "cameraRecordingEvents.decommissioned" "value" $events.decommissioned "default" false)) "true" -}}
{{- if and $capture $removed -}}{{ fail "cameraRecordingEvents cannot be enabled and decommissioned" }}{{- end -}}
{{- if not $removed -}}
{{- $recordingBytes := $events.maxBytes -}}
{{- if kindIs "invalid" $recordingBytes -}}
{{- $recordingBytes = (get (dict "tenant-2g" "3Mi" "medium" "32Mi") $profileName | default "64Mi") -}}
{{- end -}}
{{- $entries = append $entries (dict "id" "cameraRecordingEvents" "stream" "CAMERA_RECORDING_EVENTS" "source" "cameraRecordingEvents.maxBytes" "value" $recordingBytes "replicaSource" "cameraRecordingEvents.replicas" "replicaValue" $events.replicas "counted" true) -}}
{{- end -}}
{{- $auditEvents := default (dict) .Values.auditEvents -}}
{{- if eq (include "serviceradar.auditEventsEnabled" .) "true" -}}
{{- $auditBytes := $auditEvents.maxBytes -}}
{{- if kindIs "invalid" $auditBytes -}}
{{- $auditBytes = (get (dict "tenant-2g" "3Mi" "medium" "32Mi") $profileName | default "64Mi") -}}
{{- end -}}
{{- $entries = append $entries (dict "id" "auditEvents" "stream" "AUDIT_CHANGE_EVENTS" "source" "auditEvents.maxBytes" "value" $auditBytes "replicaSource" "auditEvents.replicas" "replicaValue" $auditEvents.replicas "counted" true) -}}
{{- end -}}
{{- $sizes := dict -}}
{{- $full := int64 0 -}}
{{- $spread := int64 0 -}}
{{- $largest := int64 0 -}}
{{- $lines := list -}}
{{- range $e := $entries -}}
{{- $src := $profileSource -}}
{{- $raw := index $profileSizes $e.id -}}
{{- if and $e.source (not (kindIs "invalid" $e.value)) (ne (toString $e.value) "") -}}
{{- $raw = $e.value -}}
{{- $src = $e.source -}}
{{- end -}}
{{- $mb := int64 (include "serviceradar.natsSizeBytes" (dict "value" $raw "what" $src)) -}}
{{- if and (eq $e.id "telemetry_edge_record_recovery_v1") (lt $mb 4194304) -}}
{{- fail "core.eventWriter.streams.telemetry_edge_record_recovery_v1.maxBytes must reserve at least 4Mi" -}}
{{- end -}}
{{- $rraw := index $profileReplicas $e.id -}}
{{- $rsrc := "files/jetstream-profiles.yaml replicas" -}}
{{- if and $e.replicaSource (not (kindIs "invalid" $e.replicaValue)) (ne (toString $e.replicaValue) "") -}}
{{- $rraw = $e.replicaValue -}}
{{- $rsrc = $e.replicaSource -}}
{{- end -}}
{{- $configuredR := int64 (include "serviceradar.jetstreamReplicaCount" (dict "value" $rraw "what" $rsrc)) -}}
{{- $r := int64 (include "serviceradar.jetstreamEffectiveReplicas" (dict "root" $ "value" $rraw "what" $rsrc)) -}}
{{- $capNote := "" -}}
{{- if ne $r $configuredR -}}
{{- $capNote = printf " (capped from R%d by nats.replicas)" $configuredR -}}
{{- end -}}
{{- $budgetR := $r -}}
{{- if $e.replicaFloor -}}
{{- $floorR := int64 (include "serviceradar.jetstreamEffectiveReplicas" (dict "root" $ "value" (index $profileReplicas $e.id) "what" "files/jetstream-profiles.yaml replicas")) -}}
{{- if gt $floorR $budgetR -}}
{{- $budgetR = $floorR -}}
{{- $capNote = printf "%s (budgeted at the profile's R%d: an existing stream's replicas are never lowered)" $capNote $floorR -}}
{{- end -}}
{{- end -}}
{{- $bucket := "not counted" -}}
{{- if $e.counted -}}
{{- if ge $budgetR $natsReplicas -}}
{{- $full = add $full $mb -}}
{{- $bucket = "full" -}}
{{- else -}}
{{- $spread = add $spread (mul $mb $budgetR) -}}
{{- if gt $mb $largest -}}{{- $largest = $mb -}}{{- end -}}
{{- $bucket = "spread" -}}
{{- end -}}
{{- $lines = append $lines (printf "%s: %d bytes (%.2f GiB) x R%d%s, %s [%s]" $e.stream $mb (divf $mb 1073741824) $budgetR $capNote $bucket $src) -}}
{{- end -}}
{{- $_ := set $sizes $e.id (dict "stream" $e.stream "maxBytes" (printf "%d" $mb) "replicas" (printf "%d" $r) "source" $src "bucket" $bucket) -}}
{{- end -}}

{{- $spreadShare := div (add $spread (sub $natsReplicas 1)) $natsReplicas -}}
{{- $need := add $full $spreadShare $largest -}}
{{- $limit := div (mul $maxFileStore 85) 100 -}}
{{- $problems := list -}}
{{- if gt (mul $need 100) (mul $maxFileStore 85) -}}
{{- $problems = append $problems (printf "the most loaded NATS server may have to reserve %d bytes (%.2f GiB), above the limit of %d bytes (%.2f GiB): 85%% of max_file_store %d bytes (%.2f GiB, from %s) with nats.replicas=%d; need = full + ceil(sum(max_bytes x replicas of spread) / nats.replicas) + largest spread max_bytes = %d + %d + %d bytes (a stream with replicas >= nats.replicas reserves its max_bytes on every server and is full; the others are spread)." $need (divf $need 1073741824) $limit (divf $limit 1073741824) $maxFileStore (divf $maxFileStore 1073741824) $mfsSource $natsReplicas $full $spreadShare $largest) -}}
{{- end -}}
{{- range $pair := list (list "flowsFallback" "flows") (list "aranciniFallback" "arancini") -}}
{{- $fallback := index $sizes (index $pair 0) -}}
{{- $owner := index $sizes (index $pair 1) -}}
{{- if gt (int64 $fallback.maxBytes) (int64 $owner.maxBytes) -}}
{{- $problems = append $problems (printf "the EventWriter fallback for %s (%s bytes from %s) exceeds the collector size the budget counts (%s bytes from %s); lower the fallback or raise the collector size." $fallback.stream $fallback.maxBytes $fallback.source $owner.maxBytes $owner.source) -}}
{{- end -}}
{{- end -}}
{{- $budgetMessage := "" -}}
{{- if $problems -}}
{{- $budgetMessage = printf "JetStream storage budget exceeded (nats.jetstream.profile=%s): %s Reservations (max_bytes x replicas, bucket, source): %s. Lower a size, move to a larger sizing profile (docs/nats-jetstream-profile-runbook.md), or set nats.jetstream.allowOvercommit=true to accept that a new stream may not be placeable." $profileName (join " Also, " $problems) (join "; " $lines) -}}
{{- end -}}
{{- $diskMessage := "" -}}
{{- if gt (mul $maxFileStore 100) (mul $pvcBytes 94) -}}
{{- $diskMessage = printf "NATS max_file_store %d bytes (%.2f GiB, from %s) exceeds 94%% of nats.persistence.size %s (%d bytes), so NATS could promise more space than the volume holds. The StatefulSet volumeClaimTemplates are immutable: moving to a larger profile means expanding every serviceradar-nats PVC first and then raising nats.persistence.size, as docs/nats-jetstream-profile-runbook.md describes. nats.jetstream.allowOvercommit does not skip this check." $maxFileStore (divf $maxFileStore 1073741824) $mfsSource $pvcSize $pvcBytes -}}
{{- end -}}
{{- dict "profile" $profileName "sizeTable" $sizeTable "maxFileStore" (printf "%d" $maxFileStore) "natsReplicas" (printf "%d" $natsReplicas) "need" (printf "%d" $need) "limit" (printf "%d" $limit) "sizes" $sizes "budgetMessage" $budgetMessage "diskMessage" $diskMessage | toJson -}}
{{- end -}}

{{/*
Render-time guard, called from templates/nats.yaml: always fails on the disk
ceiling, and fails on the reservation budget unless
nats.jetstream.allowOvercommit is true.
Takes (list <root context> <budget dict from serviceradar.jetstreamBudget>).
*/}}
{{- define "serviceradar.validateJetStreamBudget" -}}
{{- $root := index . 0 -}}
{{- $budget := index . 1 -}}
{{- $js := default (dict) (default (dict) $root.Values.nats).jetstream -}}
{{- if $budget.diskMessage -}}
{{- fail $budget.diskMessage -}}
{{- end -}}
{{- if and $budget.budgetMessage (not $js.allowOvercommit) -}}
{{- fail $budget.budgetMessage -}}
{{- end -}}
{{- end -}}

{{/*
serviceradar.flowCollectorConfigJSON -- the flow-collector.json body shared by
the ordinary ConfigMap (flow-collector.yaml, mounted by the Deployment) and
the hook-scoped bootstrap ConfigMap (flow-collector-bootstrap-configmap.yaml,
mounted by the pre-install/pre-upgrade bootstrap Job). One source of truth so
the two can never drift: the Job must see exactly the config the Deployment
will see, including ready_state_path/rehome_state_path.
*/}}
{{- define "serviceradar.flowCollectorConfigJSON" -}}
{{- $readyPath := .Values.flowCollector.readyPath | default "/var/lib/serviceradar/flow-collector.ready" -}}
{{- $cfg := deepCopy (default (dict) .Values.flowCollector.config) -}}
{{- $rehomePath := index $cfg "rehome_state_path" | default "/var/lib/serviceradar/flow-collector-rehome.json" -}}
{{- $natsUrl := index $cfg "nats_url" | default (printf "tls://serviceradar-nats.%s.svc.cluster.local:4222" .Release.Namespace) -}}
{{- $_ := set $cfg "ready_state_path" $readyPath -}}
{{- $_ := set $cfg "rehome_state_path" $rehomePath -}}
{{- $_ := set $cfg "nats_url" $natsUrl -}}
{{- /* The flows reservation is the one the JetStream budget counted: the explicit
     config value when set, otherwise the sizing profile's. */ -}}
{{- $flows := (include "serviceradar.jetstreamBudget" . | fromJson).sizes.flows -}}
{{- $_ := set $cfg "stream_max_bytes" (int64 $flows.maxBytes) -}}
{{- $_ := set $cfg "stream_replicas" (int64 $flows.replicas) -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) -}}
{{- $security := index $cfg "security" -}}
{{- if kindIs "map" $security -}}
{{- $tls := index $security "tls" -}}
{{- if kindIs "map" $tls -}}
{{- $caFile := default "" (index $tls "ca_file") -}}
{{- if or (eq $caFile "ca.crt") (eq $caFile "/etc/serviceradar/certs/ca.crt") -}}
{{- $_ := set $tls "ca_file" "root.pem" -}}
{{- $_ := set $security "tls" $tls -}}
{{- $_ := set $cfg "security" $security -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- toJson $cfg -}}
{{- end -}}

{{/*
Dgraph subchart fullname. Must stay in lockstep with the official chart's
`dgraph.fullname` (trunc 24): Release.Name-dgraph.
*/}}
{{- define "serviceradar.dgraph.fullname" -}}
{{- printf "%s-dgraph" .Release.Name | trunc 24 | trimSuffix "-" -}}
{{- end -}}

{{- define "serviceradar.dgraph.alphaFullname" -}}
{{- printf "%s-alpha" (include "serviceradar.dgraph.fullname" .) -}}
{{- end -}}

{{- define "serviceradar.dgraph.zeroFullname" -}}
{{- printf "%s-zero" (include "serviceradar.dgraph.fullname" .) -}}
{{- end -}}

{{- define "serviceradar.dgraph.aclSecretName" -}}
{{- printf "%s-acl-secret" (include "serviceradar.dgraph.alphaFullname" .) -}}
{{- end -}}

{{- define "serviceradar.dgraph.alphaTLSSecretName" -}}
{{- printf "%s-tls-secret" (include "serviceradar.dgraph.alphaFullname" .) -}}
{{- end -}}

{{- define "serviceradar.dgraph.zeroTLSSecretName" -}}
{{- printf "%s-tls-secret" (include "serviceradar.dgraph.zeroFullname" .) -}}
{{- end -}}

{{/*
Hostname a client dials. In-chart Service when enabled, else external.host.
Empty when neither is configured: disabling an optional subsystem must not
fail the render of every Deployment that happens to include graph.env.
*/}}
{{- define "serviceradar.dgraph.host" -}}
{{- $d := default (dict) .Values.dgraph -}}
{{- if $d.enabled -}}
{{- printf "%s.%s.svc.cluster.local" (include "serviceradar.dgraph.alphaFullname" .) .Release.Namespace -}}
{{- else -}}
{{- default "" (default (dict) $d.external).host -}}
{{- end -}}
{{- end -}}

{{/*
Non-empty when some Dgraph is reachable: the in-chart cluster, or a configured
external host. Empty means the operator opted out of Dgraph entirely.
*/}}
{{- define "serviceradar.dgraph.configured" -}}
{{- if ne (include "serviceradar.dgraph.host" .) "" -}}
true
{{- end -}}
{{- end -}}

{{- define "serviceradar.dgraph.port" -}}
{{- $d := default (dict) .Values.dgraph -}}
{{- $ext := default (dict) $d.external -}}
{{- default 9080 $ext.port -}}
{{- end -}}

{{/*
TLS mode for application Dgraph clients. In-chart Alpha always serves TLS;
external clusters follow dgraph.external.tlsMode. Application pods use
`require` rather than `verify-ca` so they do not need a CA volume (the schema
Job still verifies).
*/}}
{{- define "serviceradar.dgraph.appTlsMode" -}}
{{- $d := default (dict) .Values.dgraph -}}
{{- if $d.enabled -}}
require
{{- else -}}
{{- $ext := default (dict) $d.external -}}
{{- default "disable" $ext.tlsMode -}}
{{- end -}}
{{- end -}}

{{/*
Userinfo for an external Dgraph. The chart does not provision that cluster, so
the credential comes from a Secret the operator already has
(dgraph.external.credentialsSecret). No secret means no userinfo, which is an
external cluster with ACL disabled. A credential is never a values literal:
graph.env renders into a Deployment spec anyone with `get deploy` can read.
*/}}
{{- define "serviceradar.dgraph.externalUserinfo" -}}
{{- $ext := default (dict) (default (dict) .Values.dgraph).external -}}
{{- if ne (default "" $ext.credentialsSecret) "" -}}
{{- printf "%s:$(DGRAPH_PASSWORD)@" (default "groot" $ext.username) -}}
{{- end -}}
{{- end -}}

{{/*
CA the application pods verify an external Dgraph against, when they verify at
all. The in-chart branch dials `require` and needs none. An external cluster on
`verify-ca` with no caSecret is verifying against the system trust store, which
is correct for a publicly issued certificate and needs no volume either.
*/}}
{{- define "serviceradar.dgraph.appCaSecret" -}}
{{- $d := default (dict) .Values.dgraph -}}
{{- $ext := default (dict) $d.external -}}
{{- if and (not $d.enabled) (eq (include "serviceradar.dgraph.appTlsMode" .) "verify-ca") -}}
{{- default "" $ext.caSecret -}}
{{- end -}}
{{- end -}}

{{- define "serviceradar.dgraph.caVolumeMount" -}}
{{- if ne (include "serviceradar.dgraph.appCaSecret" .) "" }}
- name: dgraph-ca
  mountPath: /etc/dgraph-ca
  readOnly: true
{{- end }}
{{- end -}}

{{- define "serviceradar.dgraph.caVolume" -}}
{{- $ext := default (dict) (default (dict) .Values.dgraph).external -}}
{{- if ne (include "serviceradar.dgraph.appCaSecret" .) "" }}
- name: dgraph-ca
  secret:
    secretName: {{ include "serviceradar.dgraph.appCaSecret" . | quote }}
    items:
    - key: {{ default "ca.crt" $ext.caKey | quote }}
      path: ca.crt
{{- end }}
{{- end -}}

{{/*
`sslrootcert` for the rendered DGRAPH_URL. Without it a `verify-ca` dial checks
the system trust store, which a private CA is not in, so every
connection fails the handshake.
*/}}
{{- define "serviceradar.dgraph.appSslRootCert" -}}
{{- if ne (include "serviceradar.dgraph.appCaSecret" .) "" -}}
&sslrootcert=/etc/dgraph-ca/ca.crt
{{- end -}}
{{- end -}}

{{/*
DGRAPH_* for the topology graph clients (core, web-ng). Dgraph is the only
topology graph, so a release with neither the in-chart cluster nor an external
endpoint fails to render instead of running without topology.
The in-chart cluster's groot password is the generated ACL Secret, never a
literal: kubelet expands $(DGRAPH_PASSWORD) from the preceding entry.
*/}}
{{- define "serviceradar.graph.env" -}}
{{- $d := default (dict) .Values.dgraph -}}
{{- if not (include "serviceradar.dgraph.configured" .) }}
{{- fail "The topology graph requires Dgraph: set dgraph.enabled=true, or dgraph.external.host for an existing cluster." }}
{{- end }}
- name: DGRAPH_HOST
  value: {{ include "serviceradar.dgraph.host" . | quote }}
- name: DGRAPH_PORT
  value: {{ include "serviceradar.dgraph.port" . | quote }}
- name: DGRAPH_TLS_MODE
  value: {{ include "serviceradar.dgraph.appTlsMode" . | quote }}
{{- if $d.enabled }}
- name: DGRAPH_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "serviceradar.dgraph.aclSecretName" . | quote }}
      key: groot_password
- name: DGRAPH_URL
  value: {{ printf "dgraph://groot:$(DGRAPH_PASSWORD)@%s:%s?sslmode=%s" (include "serviceradar.dgraph.host" .) (include "serviceradar.dgraph.port" .) (include "serviceradar.dgraph.appTlsMode" .) | quote }}
{{- else }}
{{- $ext := default (dict) $d.external }}
{{- if ne (default "" $ext.credentialsSecret) "" }}
- name: DGRAPH_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ $ext.credentialsSecret | quote }}
      key: {{ default "password" $ext.credentialsKey | quote }}
{{- end }}
- name: DGRAPH_URL
  value: {{ printf "dgraph://%s%s:%s?sslmode=%s%s" (include "serviceradar.dgraph.externalUserinfo" .) (include "serviceradar.dgraph.host" .) (include "serviceradar.dgraph.port" .) (include "serviceradar.dgraph.appTlsMode" .) (include "serviceradar.dgraph.appSslRootCert" .) | quote }}
{{- end }}
{{- end -}}

{{/*
Secret holding the StarRocks JDBC catalog reader's username and password. One
name, because three templates have to agree on it: the secret generator mints
it, CNPG managed.roles sets the role's password from it, and the catalog Job
puts that same password into CREATE EXTERNAL CATALOG.
*/}}
{{- define "serviceradar.starrocks.readerSecretName" -}}
{{- $cat := default (dict) (default (dict) (default (dict) .Values.analytics).starrocks).catalog -}}
{{- default "serviceradar-starrocks-reader" $cat.readerPasswordSecret -}}
{{- end -}}

{{/*
serviceradar.boolDefaultTrue renders "true" or "false" for (list $dict "key").
An absent key, a nil or empty value, or a container that is not a map all mean
true; an explicit false (the boolean or the string "false") renders "false".
Use it instead of `default true $x.key`: Sprig's `default` treats false as
empty, so that form turns an explicit `false` back into true.
*/}}
{{- define "serviceradar.boolDefaultTrue" -}}
{{- $d := index . 0 -}}
{{- $k := index . 1 -}}
{{- $v := "" -}}
{{- if and (kindIs "map" $d) (hasKey $d $k) -}}{{- $v = index $d $k -}}{{- end -}}
{{- if or (kindIs "invalid" $v) (eq (toString $v) "") -}}true
{{- else if eq (lower (toString $v)) "false" -}}false
{{- else if $v -}}true
{{- else -}}false
{{- end -}}
{{- end -}}

{{/*
Extra SANs for the NATS runtime certificate so edge-site leaf servers can verify
the leafnode listener by its public name. Renders a leading-comma list
(",DNS:a,DNS:b") or nothing.
*/}}
{{- define "serviceradar.natsLeafCertSans" -}}
{{- $hosted := default (dict) .Values.hostedRuntime -}}
{{- $endpoints := default (dict) $hosted.publicEndpoints -}}
{{- $leafnodes := default (dict) (default (dict) .Values.nats).leafnodes -}}
{{- $leafTls := default (dict) $leafnodes.tls -}}
{{- $mqtt := default (dict) (default (dict) .Values.nats).mqtt -}}
{{- $mqttTls := default (dict) $mqtt.tls -}}
{{- $names := list -}}
{{- with $endpoints.natsLeafHost }}{{ $names = append $names . }}{{ end -}}
{{- range (default (list) $leafTls.extraDnsNames) }}{{ $names = append $names . }}{{ end -}}
{{- range (default (list) $mqttTls.extraDnsNames) }}{{ $names = append $names . }}{{ end -}}
{{- range (uniq $names) }},DNS:{{ . }}{{ end -}}
{{- end -}}

{{/*
The host:port the hub advertises to connected leaf servers for reconnecting:
the same public endpoint leaves are told to dial. Empty when
hostedRuntime.publicEndpoints.natsLeafHost is unset.
*/}}
{{- define "serviceradar.natsLeafAdvertise" -}}
{{- $hosted := default (dict) .Values.hostedRuntime -}}
{{- $endpoints := default (dict) $hosted.publicEndpoints -}}
{{- with $endpoints.natsLeafHost -}}
{{ . }}:{{ default 7422 $endpoints.natsLeafPort }}
{{- end -}}
{{- end -}}

{{/*
Effective upstream URL edge-site leaf servers dial, derived from the hosted
public endpoint facts. Empty when hostedRuntime.publicEndpoints.natsLeafHost is
unset, so web-ng keeps its configured default.
*/}}
{{- define "serviceradar.natsLeafUpstreamUrl" -}}
{{- with include "serviceradar.natsLeafAdvertise" . -}}
tls://{{ . }}
{{- end -}}
{{- end -}}

{{/* Neutral workload identity and CNPG helpers. */}}
{{- define "serviceradar.componentServiceAccount" -}}
{{- $component := .component -}}
{{- $values := .values -}}
{{- $defaults := dict "core" "serviceradar-core" "webNg" "serviceradar-web-ng" "datasvc" "serviceradar-datasvc" "agent" "serviceradar-agent" "logCollector" "serviceradar-log-collector" "trapd" "serviceradar-trapd" "flowCollector" "serviceradar-flow-collector" "bmpCollector" "serviceradar-bmp-collector" "gnmiCollector" "serviceradar-gnmi-collector" "k8sInventory" "serviceradar-k8s-inventory" "trivySidecar" "serviceradar-trivy-sidecar" "telemetryWriter" "serviceradar-telemetry-writer" "anomalyScorer" "serviceradar-anomaly-scorer" "otel" "serviceradar-otel" "flowgger" "serviceradar-flowgger" -}}
{{- $neutral := get (default (dict) $values.serviceAccounts) $component -}}
{{- $fallback := get $defaults $component -}}
{{- if eq $component "agent" -}}
  {{- $fallback = default $fallback (default (dict) $values.agent).serviceAccount -}}
{{- end -}}
{{- default $fallback $neutral -}}
{{- end -}}

{{- define "serviceradar.trustDomain" -}}
{{- default "carverauto.dev" .trustDomain -}}
{{- end -}}

{{- define "serviceradar.effectiveCNPG" -}}
{{- $cnpg := deepCopy (default (dict) .Values.cnpg) -}}
{{- $defaults := dict "clusterName" "cnpg" "instances" 3 "storageClass" "" "storageSize" "250Gi" -}}
{{- range $key, $builtIn := $defaults -}}
  {{- if or (not (hasKey $cnpg $key)) (eq (get $cnpg $key | toJson) "null") -}}
    {{- $_ := set $cnpg $key $builtIn -}}
  {{- end -}}
{{- end -}}
{{- $cnpg | toYaml -}}
{{- end -}}

{{- define "serviceradar.cnpgNamespace" -}}
{{- $cnpg := default (dict) .Values.cnpg -}}
{{- default .Release.Namespace $cnpg.namespace -}}
{{- end -}}

{{/*
Durable alert evaluation mode (SERVICERADAR_ALERT_EVALUATION_MODE).

An explicit core.alertEvaluation.mode always wins. When unset, a fresh
install starts active: it never ran a pre-1.4.85 evaluator, so the
prepared quarantine protects nothing. An upgrade stays prepared unless
the install marker ConfigMap (rendered only on first install and kept
across upgrades) proves the deployment began on a chart with the
fresh-install default. Renderers that always report an upgrade and
cannot perform lookup (Argo CD repo-server) resolve unset to prepared;
GitOps installs set the mode explicitly in their values.
*/}}
{{- define "serviceradar.alertEvaluationMode" -}}
{{- $coreVals := default (dict) .Values.core -}}
{{- $configured := toString (default "" (default (dict) $coreVals.alertEvaluation).mode) -}}
{{- if $configured -}}
{{- if not (has $configured (list "prepared" "active" "draining")) -}}
{{- fail (printf "core.alertEvaluation.mode must be prepared, active or draining, got %q" $configured) -}}
{{- end -}}
{{- $configured -}}
{{- else if .Release.IsInstall -}}
active
{{- else if lookup "v1" "ConfigMap" .Release.Namespace "serviceradar-alert-evaluation-install" -}}
active
{{- else -}}
prepared
{{- end -}}
{{- end -}}

{{/*
The durable edge-record pipeline has no chart values: it is always on, core derives
and signs its contract registry, and core delivers the agent spool budget. Values
that still carry the removed edgeRecords block, even an empty one, would otherwise
render silently and leave the operator believing the keys still mean something.
*/}}
{{- define "serviceradar.rejectRemovedEdgeRecordValues" -}}
{{- if hasKey .Values "edgeRecords" -}}
{{- fail "edgeRecords was removed: the durable edge-record pipeline is always on and core derives its contract registry. Delete the edgeRecords block from your values. See docs/docs/data-pipeline.md, \"Upgrading from the static registry\"." -}}
{{- end -}}
{{- end -}}

{{/*
Bounded pod DNS resolver options applied unconditionally across chart workloads.
*/}}
{{- define "serviceradar.podDnsConfig" -}}
dnsConfig:
  options:
    - name: ndots
      value: "2"
    - name: timeout
      value: "2"
    - name: attempts
      value: "2"
    - name: single-request-reopen
{{- end -}}

{{- define "serviceradar.otelExporterEndpoint" -}}
{{- $otel := default (dict) .Values.otelExporter -}}
{{- default (printf "https://serviceradar-log-collector.%s.svc.cluster.local:4317" .Release.Namespace) $otel.endpoint -}}
{{- end -}}

{{/* One external syslog Service, shared by its render and NetworkPolicy. */}}
{{- define "serviceradar.logCollectorExternalSyslog" -}}
{{- $collector := default (dict) .Values.logCollector -}}
{{- $tcp := default (dict) $collector.tcpCollector -}}
{{- $external := default (dict) $collector.externalService -}}
{{- $legacy := default (dict) $tcp.externalService -}}
{{- $ports := default (dict) $external.ports -}}
{{- $legacyPorts := default (dict) $legacy.ports -}}
{{- $legacyEnabled := and (default false $tcp.enabled) (default false $legacy.enabled) -}}
{{- $primaryEnabled := default false $external.enabled -}}
{{- if and $legacyEnabled $external.loadBalancerIP $legacy.loadBalancerIP (ne $external.loadBalancerIP $legacy.loadBalancerIP) -}}
  {{- fail "logCollector.externalService.loadBalancerIP and logCollector.tcpCollector.externalService.loadBalancerIP must match for the unified syslog Service" -}}
{{- end -}}
{{- $service := $external -}}
{{- if and $legacyEnabled (not $primaryEnabled) -}}
  {{- $service = $legacy -}}
{{- end -}}
{{- $address := default "" $external.loadBalancerIP -}}
{{- if and $legacyEnabled (not $address) -}}
  {{- $address = default "" $legacy.loadBalancerIP -}}
{{- end -}}
{{- $resultPorts := list -}}
{{- $udpPort := default (dict) $ports.syslog -}}
{{- if and $primaryEnabled (eq (include "serviceradar.boolDefaultTrue" (list $udpPort "enabled")) "true") -}}
  {{- $resultPorts = append $resultPorts (dict "name" "syslog" "protocol" "UDP" "port" (default 514 $udpPort.port) "targetPort" (default 514 $udpPort.targetPort)) -}}
{{- end -}}
{{- $tcpPort := default (dict) $ports.syslogTcp -}}
{{- $tcpEnabled := and (default false $tcp.enabled) (or $legacyEnabled (and $primaryEnabled (eq (include "serviceradar.boolDefaultTrue" (list $tcpPort "enabled")) "true"))) -}}
{{- if $legacyEnabled -}}
  {{- $tcpPort = default (dict) $legacyPorts.syslog -}}
{{- end -}}
{{- if and $tcpEnabled (eq (include "serviceradar.boolDefaultTrue" (list $tcpPort "enabled")) "true") -}}
  {{- $resultPorts = append $resultPorts (dict "name" "syslog-tcp" "protocol" "TCP" "port" (default 514 $tcpPort.port) "targetPort" (default 514 $tcpPort.targetPort)) -}}
{{- end -}}
{{- toJson (dict "enabled" (and (eq (include "serviceradar.boolDefaultTrue" (list $collector "enabled")) "true") (gt (len $resultPorts) 0)) "type" (default "LoadBalancer" $service.type) "annotations" (default (dict) $service.annotations) "externalTrafficPolicy" (default "" $service.externalTrafficPolicy) "loadBalancerIP" (default "" $address) "ports" $resultPorts) -}}
{{- end -}}

{{- define "serviceradar.distributionTlsValidateOverrides" -}}
  {{- $component := .component -}}
  {{- $vals := default (dict) .values -}}
  {{- $extraEnv := default (dict) $vals.extraEnv -}}
  {{- $extraEnvValueFrom := default (dict) $vals.extraEnvValueFrom -}}
  {{- range $key := list "CLUSTER_TLS_ENABLED" "ENABLE_TLS_DIST" "SSL_DIST_OPTFILE" -}}
    {{- if hasKey $extraEnv $key -}}
      {{- fail (printf "%s.extraEnv.%s is reserved for Erlang distribution TLS" $component $key) -}}
    {{- end -}}
    {{- if hasKey $extraEnvValueFrom $key -}}
      {{- fail (printf "%s.extraEnvValueFrom.%s is reserved for Erlang distribution TLS" $component $key) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- define "serviceradar.distributionTlsEnv" -}}
- name: CLUSTER_TLS_ENABLED
  value: "true"
- name: ENABLE_TLS_DIST
  value: "true"
- name: SSL_DIST_OPTFILE
  value: "/etc/serviceradar/distribution/ssl_dist.conf"
{{- end -}}

{{- define "serviceradar.distributionTlsMount" -}}
- name: distribution-tls
  mountPath: /etc/serviceradar/distribution
  readOnly: true
{{- end -}}

{{- define "serviceradar.distributionTlsVolume" -}}
- name: distribution-tls
  configMap:
    name: serviceradar-distribution-tls
    items:
      - key: {{ printf "%s.conf" . | quote }}
        path: ssl_dist.conf
{{- end -}}

{{- define "serviceradar.extraFlowEnv" -}}
        {{- /* Exact EventWriter flow consumer subjects: concrete flows.raw.* only. */ -}}
        {{- /* flow.host-slice.* is attribution intermediate (joiner), not ocsf consumers. */ -}}
        {{- /* Whole-token wildcards that cover the raw-flow namespace fail closed. */ -}}
        {{- $extraFlowSubjects := list -}}
        {{- $fcConfig := dict -}}
        {{- if and .Values.flowCollector .Values.flowCollector.config }}
          {{- $fcConfig = .Values.flowCollector.config -}}
        {{- end }}
        {{- range (default list (get $fcConfig "stream_subjects")) }}
          {{- $subj := . | toString -}}
          {{- if $subj }}
            {{- /* Reject any whole-token wildcard filter: *.>, *.raw.>, flows.>, > all cover flows.raw.*. Binary Config::validate is the source of truth for NATS-pattern overlap. */ -}}
            {{- if regexMatch "(^|\\.)(\\*|\\>)(\\.|$)" $subj }}
              {{- fail (printf "flowCollector.config.stream_subjects entry %q uses a whole-token NATS wildcard. Use concrete flows.raw.<name> leaves; ownership filters (including *.> / flows.>) leave extensions unconsumed and can overlap events." $subj) -}}
            {{- end }}
            {{- if and (ne $subj "flows.raw.netflow") (ne $subj "flows.raw.sflow") (hasPrefix "flows.raw." $subj) }}
              {{- $extraFlowSubjects = append $extraFlowSubjects $subj -}}
            {{- end }}
          {{- end }}
        {{- end }}
        {{- range (default list (get $fcConfig "listeners")) }}
          {{- $subj := default "" .subject -}}
          {{- if $subj }}
            {{- /* Publish subjects must always be concrete — unconditional wildcard reject. */ -}}
            {{- if regexMatch "(^|\\.)(\\*|\\>)(\\.|$)" $subj }}
              {{- fail (printf "flowCollector.config.listeners subject %q uses a whole-token NATS wildcard. Listener publish subjects must be concrete." $subj) -}}
            {{- end }}
            {{- if and (ne $subj "flows.raw.netflow") (ne $subj "flows.raw.sflow") (hasPrefix "flows.raw." $subj) }}
              {{- $extraFlowSubjects = append $extraFlowSubjects $subj -}}
            {{- end }}
          {{- end }}
        {{- end }}
        {{- if $extraFlowSubjects }}
        - name: EVENT_WRITER_FLOW_EXTRA_SUBJECTS
          value: {{ $extraFlowSubjects | uniq | join "," | quote }}
        {{- end }}
{{- end -}}

{{- define "serviceradar.otelLogsSubject" -}}
{{- $name := default "logs.otel" (default dict (default dict .Values.logCollector).otlp).logsSubject -}}
{{- $badBlock := and (regexMatch "^logs[.]v1[.]b[0-9]{3}([.]|$)" $name) (not (regexMatch "^logs[.]v1[.]b(0[0-9]{2}|1[01][0-9]|12[0-7])[.]" $name)) -}}
{{- if or $badBlock (regexMatch "^logs[.](v1[.]b[0-9]{3}[.])?normalized[.]" $name) (not (regexMatch "^logs[.][a-zA-Z0-9_-]+([.][a-zA-Z0-9_-]+)*$" $name)) -}}
{{- fail "logCollector.otlp.logsSubject must be a concrete logs subject" -}}
{{- end -}}
{{- $name -}}
{{- end -}}

{{/*
Name of the GoBGP management API container port. A NetworkPolicy can name it instead
of giving its number.
*/}}
{{- define "serviceradar.gobgpApiPortName" -}}grpc{{- end -}}

{{/*
Splits a NetworkPolicy port list around the GoBGP management API port. Renders JSON
{"kept": [...]}: the entries that still admit every port the list admitted except the API
port, whether it was named by number, by a range or by the API container port's name. An
empty list and a TCP entry without a port mean every port, so they are written out as
full ranges first.
Takes (dict "ports" <list> "apiPort" <int>).
*/}}
{{- define "serviceradar.gobgpApiPortSplit" -}}
{{- $apiPort := int .apiPort -}}
{{- $apiPortName := include "serviceradar.gobgpApiPortName" . -}}
{{- $ports := .ports -}}
{{- if not $ports -}}
  {{- $ports = list (dict "protocol" "TCP" "port" 1 "endPort" 65535) (dict "protocol" "UDP" "port" 1 "endPort" 65535) (dict "protocol" "SCTP" "port" 1 "endPort" 65535) -}}
{{- end -}}
{{- $kept := list -}}
{{- range $entry := $ports -}}
  {{- $protocol := default "TCP" $entry.protocol -}}
  {{- $portText := "" -}}
  {{- if not (kindIs "invalid" $entry.port) -}}
    {{- $portText = toString $entry.port -}}
  {{- end -}}
  {{- if ne $protocol "TCP" -}}
    {{- $kept = append $kept $entry -}}
  {{- else if and $portText (not (regexMatch "^[0-9]+$" $portText)) -}}
    {{- if ne $portText $apiPortName -}}
      {{- $kept = append $kept $entry -}}
    {{- end -}}
  {{- else -}}
    {{- $first := 1 -}}
    {{- $last := 65535 -}}
    {{- if $portText -}}
      {{- $first = int $portText -}}
      {{- $last = $first -}}
      {{- if not (kindIs "invalid" $entry.endPort) -}}
        {{- $last = int $entry.endPort -}}
      {{- end -}}
    {{- end -}}
    {{- if and (le $first $apiPort) (ge $last $apiPort) -}}
      {{- if lt $first $apiPort -}}
        {{- $below := dict "protocol" "TCP" "port" $first -}}
        {{- if lt $first (sub $apiPort 1) -}}
          {{- $_ := set $below "endPort" (sub $apiPort 1) -}}
        {{- end -}}
        {{- $kept = append $kept $below -}}
      {{- end -}}
      {{- if gt $last $apiPort -}}
        {{- $above := dict "protocol" "TCP" "port" (add $apiPort 1) -}}
        {{- if gt $last (add $apiPort 1) -}}
          {{- $_ := set $above "endPort" $last -}}
        {{- end -}}
        {{- $kept = append $kept $above -}}
      {{- end -}}
    {{- else -}}
      {{- $kept = append $kept $entry -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- toJson (dict "kept" $kept) -}}
{{- end -}}

{{/*
The chart's shared NetworkPolicy ingress rules: one rule per source (the release
namespace, each allowed namespace, each allowed CIDR) admitting ports, and the ERTS rule
admitting ertsPorts from the ERTS pod selector. Renders "[]" when there is no rule.
Takes (dict "namespace" <release namespace> "allowSameNamespace" <bool> "namespaces" <list>
"cidrs" <list> "sharedRules" <bool> "hasPorts" <bool> "ports" <list> "ertsRule" <bool>
"ertsSelector" <selector> "ertsPorts" <list>).
*/}}
{{- define "serviceradar.networkPolicySharedIngressRules" -}}
{{- $ports := .ports -}}
{{- $hasPorts := .hasPorts -}}
{{- if or .sharedRules .ertsRule }}
{{- if .sharedRules }}
{{- if .allowSameNamespace }}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ .namespace | quote }}
      {{- if $hasPorts }}
      ports:
{{- include "serviceradar.networkPolicyPorts" $ports | trim | nindent 8 }}
      {{- end }}
{{- end }}
{{- range $namespace := .namespaces }}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ $namespace | quote }}
      {{- if $hasPorts }}
      ports:
{{- include "serviceradar.networkPolicyPorts" $ports | trim | nindent 8 }}
      {{- end }}
{{- end }}
{{- range $cidr := .cidrs }}
    - from:
        - ipBlock:
            cidr: {{ $cidr | quote }}
      {{- if $hasPorts }}
      ports:
{{- include "serviceradar.networkPolicyPorts" $ports | trim | nindent 8 }}
      {{- end }}
{{- end }}
{{- end }}
{{- if .ertsRule }}
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ .namespace | quote }}
          podSelector:
{{- toYaml .ertsSelector | nindent 12 }}
      ports:
{{- include "serviceradar.networkPolicyPorts" .ertsPorts | trim | nindent 8 }}
{{- end }}
{{- else }}
    []
{{- end }}
{{- end -}}
