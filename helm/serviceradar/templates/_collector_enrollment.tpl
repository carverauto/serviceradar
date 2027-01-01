{{- /*
Reusable helpers for unified zero-touch Kubernetes collector enrollment
(openspec/changes/unify-collector-enrollment).

When collectors.enrollment.mode is "legacy_static" (transition opt-out), all
helpers emit nothing or false so existing static-Secret templates render unchanged.
When collectors.enrollment.mode is "enrolled" (default), collector pods mount only
public root.pem, a memory-backed emptyDir at /etc/serviceradar/certs, and a projected
ServiceAccount token, enrolling via initContainer and renewing via a Kubernetes
native sidecar.
*/ -}}

{{- define "serviceradar.collectorEnrollmentMode" -}}
{{- $collectors := default (dict) .Values.collectors -}}
{{- $enrollment := default (dict) $collectors.enrollment -}}
{{- $mode := default "enrolled" $enrollment.mode -}}
{{- if not (has $mode (list "legacy_static" "enrolled")) -}}
{{- fail (printf "collectors.enrollment.mode must be \"legacy_static\" or \"enrolled\", got %q" $mode) -}}
{{- end -}}
{{- $mode -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentEnabled" -}}
{{- ternary "true" "false" (eq (include "serviceradar.collectorEnrollmentMode" .) "enrolled") -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentTlsPort" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- printf "%d" (int64 (default 4004 $enrollment.tlsPort)) -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentAudience" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- default "serviceradar-collector-enrollment" $enrollment.audience -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentTokenExpirationSeconds" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- $exp := default 600 $enrollment.tokenExpirationSeconds -}}
{{- printf "%d" (int64 $exp) -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentCertificateTtl" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- default "24h" $enrollment.certificateTtl -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentCoreUrl" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- $url := default "" $enrollment.coreUrl -}}
{{- if $url -}}
{{- $url -}}
{{- else -}}
{{- printf "https://serviceradar-web-ng.%s.svc.cluster.local:%s" .Release.Namespace (include "serviceradar.collectorEnrollmentTlsPort" .) -}}
{{- end -}}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentCliImage" -}}
{{- $enrollment := default (dict) (default (dict) .Values.collectors).enrollment -}}
{{- $cliImage := default (dict) $enrollment.cliImage -}}
{{- $repo := default "" $cliImage.repository -}}
{{- $tag := default "" $cliImage.tag -}}
{{- if $repo -}}
  {{- if $tag -}}
    {{- printf "%s:%s" $repo $tag -}}
  {{- else -}}
    {{- printf "%s:%s" $repo (include "serviceradar.imageTag" .) -}}
  {{- end -}}
{{- else if $tag -}}
  {{- printf "%s:%s" (include "serviceradar.imageRepository" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-tools")) $tag -}}
{{- else -}}
  {{- include "serviceradar.imageRef" (dict "Values" .Values "Chart" .Chart "name" "serviceradar-tools" "service" "tools") -}}
{{- end -}}
{{- end -}}

{{- /*
Single source of truth for enrolled Kubernetes collector NATS common names.
When collectors.enrollment.mode is "enrolled", these identities are excluded
from static NATS users, chart identity inventory, and runtime cert generation.
*/ -}}
{{- define "serviceradar.enrolledCollectorIdentityCNs" -}}
- serviceradar-flow-collector
- serviceradar-log-collector
- serviceradar-trapd
- serviceradar-bmp-collector
- serviceradar-k8s-inventory
- serviceradar-trivy-sidecar
{{- end -}}

{{- /*
Legacy certificate/user aliases for enrolled collectors, excluded from static
NATS users when collectors.enrollment.mode is "enrolled".
*/ -}}
{{- define "serviceradar.enrolledCollectorLegacyAliasCNs" -}}
- serviceradar-netflow-collector
- serviceradar-otel
{{- end -}}

{{- /*
Emit env var for core and web-ng pointing to the collector attestation policy.
*/ -}}
{{- define "serviceradar.collectorAttestationPolicyEnv" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: SERVICERADAR_COLLECTOR_ATTESTATION_POLICY_FILE
  value: "/etc/serviceradar/attestation/collector-attestation-policy.yaml"
{{- end }}
{{- end -}}

{{- define "serviceradar.collectorAttestationPolicyVolumeMount" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: collector-attestation-policy
  mountPath: /etc/serviceradar/attestation
  readOnly: true
{{- end }}
{{- end -}}

{{- define "serviceradar.collectorAttestationPolicyVolume" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: collector-attestation-policy
  configMap:
    name: serviceradar-collector-attestation-policy
{{- end }}
{{- end -}}

{{- /*
Emit env vars configuring web-ng's internal HTTPS + optional-mTLS collector
enrollment listener and CA signing key paths.
*/ -}}
{{- define "serviceradar.collectorEnrollmentTlsEnv" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: SERVICERADAR_COLLECTOR_ENROLLMENT_TLS_ENABLED
  value: "true"
- name: SERVICERADAR_COLLECTOR_ENROLLMENT_TLS_PORT
  value: {{ include "serviceradar.collectorEnrollmentTlsPort" . | quote }}
- name: SERVICERADAR_COLLECTOR_ENROLLMENT_TLS_CERT_FILE
  value: "/etc/serviceradar/certs/web.pem"
- name: SERVICERADAR_COLLECTOR_ENROLLMENT_TLS_KEY_FILE
  value: "/etc/serviceradar/certs/web-key.pem"
- name: SERVICERADAR_COLLECTOR_ENROLLMENT_TLS_CA_FILE
  value: "/etc/serviceradar/certs/root.pem"
- name: COLLECTOR_CA_CERT_FILE
  value: "/etc/serviceradar/issuer/root.pem"
- name: COLLECTOR_CA_KEY_FILE
  value: "/etc/serviceradar/issuer/root-key.pem"
{{- end }}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentIssuerVolumeMount" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: issuer-ca
  mountPath: /etc/serviceradar/issuer
  readOnly: true
{{- end }}
{{- end -}}

{{- define "serviceradar.collectorEnrollmentIssuerVolume" -}}
{{- if eq "true" (include "serviceradar.collectorEnrollmentEnabled" .) }}
- name: issuer-ca
  secret:
    secretName: {{ include "serviceradar.runtimeIssuerSecretName" . | quote }}
    items:
{{ include "serviceradar.runtimeCertItems" (list "root.pem" "root-key.pem") | indent 6 }}
{{- end }}
{{- end -}}

{{- /*
Downward API env vars shared by enroll-collector and renew-collector containers.
*/ -}}
{{- define "serviceradar.collectorEnrollmentDownwardEnv" -}}
- name: POD_UID
  valueFrom:
    fieldRef:
      fieldPath: metadata.uid
- name: POD_NAME
  valueFrom:
    fieldRef:
      fieldPath: metadata.name
- name: POD_NAMESPACE
  valueFrom:
    fieldRef:
      fieldPath: metadata.namespace
- name: NODE_NAME
  valueFrom:
    fieldRef:
      fieldPath: spec.nodeName
- name: POD_IP
  valueFrom:
    fieldRef:
      fieldPath: status.podIP
- name: HOST_IP
  valueFrom:
    fieldRef:
      fieldPath: status.hostIP
{{- end -}}

{{- /*
Render enroll-collector initContainer and renew-collector native sidecar for a
collector Deployment when collectors.enrollment.mode is "enrolled".
Expects dict: {root: ., collectorType: "flow_collector", certName: "flow-collector"}.
*/ -}}
{{- define "serviceradar.collectorEnrollmentInitContainers" -}}
{{- $root := .root -}}
{{- $collectorType := .collectorType -}}
{{- $certName := .certName -}}
{{- $image := include "serviceradar.collectorEnrollmentCliImage" $root -}}
{{- $pullPolicy := include "serviceradar.imagePullPolicy" $root -}}
{{- $coreUrl := include "serviceradar.collectorEnrollmentCoreUrl" $root -}}
- name: enroll-collector
  image: {{ $image }}
  imagePullPolicy: {{ $pullPolicy }}
  {{- include "serviceradar.nonRootContainerSecurityContext" $root | nindent 2 }}
  command: ["/usr/local/bin/serviceradar-cli"]
  args:
  - collector
  - enroll
  - --mode
  - kubernetes
  - --collector-type
  - {{ $collectorType | quote }}
  - --core-url
  - {{ $coreUrl | quote }}
  - --token-file
  - /var/run/secrets/serviceradar/enrollment/token
  - --ca-file
  - /etc/serviceradar/root-ca/root.pem
  - --output-dir
  - /etc/serviceradar/certs
  - --cert-name
  - {{ $certName | quote }}
  - --pod-ip
  - $(POD_IP)
  - --host-ip
  - $(HOST_IP)
  env:
  {{- include "serviceradar.collectorEnrollmentDownwardEnv" $root | nindent 2 }}
  volumeMounts:
  - name: cert-data
    mountPath: /etc/serviceradar/certs
  - name: root-ca
    mountPath: /etc/serviceradar/root-ca
    readOnly: true
  - name: enrollment-token
    mountPath: /var/run/secrets/serviceradar/enrollment
    readOnly: true
  resources:
    requests:
      cpu: 10m
      memory: 32Mi
    limits:
      cpu: 100m
      memory: 128Mi
- name: renew-collector
  restartPolicy: Always
  image: {{ $image }}
  imagePullPolicy: {{ $pullPolicy }}
  {{- include "serviceradar.nonRootContainerSecurityContext" $root | nindent 2 }}
  command: ["/usr/local/bin/serviceradar-cli"]
  args:
  - collector
  - renew
  - --collector-type
  - {{ $collectorType | quote }}
  - --core-url
  - {{ $coreUrl | quote }}
  - --token-file
  - /var/run/secrets/serviceradar/enrollment/token
  - --ca-file
  - /etc/serviceradar/root-ca/root.pem
  - --output-dir
  - /etc/serviceradar/certs
  - --cert-name
  - {{ $certName | quote }}
  - --pod-ip
  - $(POD_IP)
  - --host-ip
  - $(HOST_IP)
  env:
  {{- include "serviceradar.collectorEnrollmentDownwardEnv" $root | nindent 2 }}
  volumeMounts:
  - name: cert-data
    mountPath: /etc/serviceradar/certs
  - name: root-ca
    mountPath: /etc/serviceradar/root-ca
    readOnly: true
  - name: enrollment-token
    mountPath: /var/run/secrets/serviceradar/enrollment
    readOnly: true
  resources:
    requests:
      cpu: 10m
      memory: 32Mi
    limits:
      cpu: 100m
      memory: 128Mi
{{- end -}}

{{- /*
Render memory-backed cert emptyDir, public root-ca Secret projection (NO private
keys), and projected ServiceAccount token volume for enrolled collectors.
*/ -}}
{{- define "serviceradar.collectorEnrollmentVolumes" -}}
- name: cert-data
  emptyDir:
    medium: Memory
- name: root-ca
  secret:
    secretName: {{ include "serviceradar.runtimeCertsSecretName" . | quote }}
    items:
{{ include "serviceradar.runtimeCertItems" (list "root.pem") | indent 6 }}
- name: enrollment-token
  projected:
    sources:
    - serviceAccountToken:
        audience: {{ include "serviceradar.collectorEnrollmentAudience" . | quote }}
        expirationSeconds: {{ include "serviceradar.collectorEnrollmentTokenExpirationSeconds" . }}
        path: token
{{- end -}}
