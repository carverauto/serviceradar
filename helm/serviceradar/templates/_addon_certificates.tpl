{{/* Resolve the grants shared by the capability declaration and the inventory. */}}
{{- define "serviceradar.addonConsumerIdentities" -}}
{{- $events := eq (include "serviceradar.cameraRecordingEventsEnabled" .) "true" -}}
{{- $consumers := default (list) (default (dict) .Values.addonRecords).consumers -}}
{{- $identities := list -}}
{{- range $consumers -}}
  {{- $identities = append $identities .identity -}}
{{- end -}}
{{- if $events -}}
  {{- $identities = append $identities "serviceradar-integrity-forwarder" -}}
{{- end -}}
{{- $identities | uniq | sortAlpha | toJson -}}
{{- end -}}

{{/*
An entry projects just the public leaf of an enabled consumer. Derive the allowed
source names from the identity. Do not accept arbitrary Secret keys, paths or
additional fields. Certificate issuance and successor enrollment stay external.
*/}}
{{- define "serviceradar.addonCertificates" -}}
{{- $nats := default dict .Values.nats -}}
{{- $auth := default dict (get $nats "certificateAuthorization") -}}
{{- $entries := list -}}
{{- if hasKey $auth "addonCertificates" -}}{{- $entries = $auth.addonCertificates -}}{{- end -}}
{{- if not (kindIs "slice" $entries) -}}
  {{- fail "nats.certificateAuthorization.addonCertificates must be a list" -}}
{{- end -}}
{{- if and $entries (hasKey $nats "enabled") (not $nats.enabled) -}}
  {{- fail "addonCertificates requires nats.enabled" -}}
{{- end -}}
{{- $core := default dict .Values.core -}}
{{- if and $entries (hasKey $core "enabled") (not $core.enabled) -}}
  {{- fail "addonCertificates requires core.enabled" -}}
{{- end -}}
{{- if and $entries (ne (include "serviceradar.natsCertificateAuthorizationEnabled" .) "true") -}}
  {{- fail "addonCertificates requires nats.certificateAuthorization.enabled" -}}
{{- end -}}
{{- $granted := include "serviceradar.addonConsumerIdentities" . | fromJsonArray -}}
{{- $used := dict -}}
{{- range $i, $entry := $entries -}}
  {{- if or (not (kindIs "map" $entry)) (ne (len $entry) 3) (not (kindIs "string" $entry.identity)) (not (kindIs "string" $entry.secretName)) (not (kindIs "string" $entry.certificateKey)) -}}
    {{- fail (printf "addonCertificates[%d] requires identity, secretName and certificateKey" $i) -}}
  {{- end -}}
  {{- $id := $entry.identity -}}
  {{- if not (has $id $granted) -}}
    {{- fail (printf "addonCertificates[%d] must name an enabled consumer" $i) -}}
  {{- end -}}
  {{- $base := trimPrefix "serviceradar-" $id -}}
  {{- if or (not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $base)) (hasSuffix "-key" $base) (eq $base "root") (ne $entry.certificateKey (printf "%s.pem" $base)) -}}
    {{- fail (printf "addonCertificates[%d] must select the consumer's public certificate" $i) -}}
  {{- end -}}
  {{- if ne $entry.secretName (printf "%s-tls" $base) -}}
    {{- fail (printf "addonCertificates[%d] requires the consumer's dedicated Secret" $i) -}}
  {{- end -}}
  {{- if hasKey $used $base -}}{{- fail (printf "duplicate addonCertificates source %s" $base) -}}{{- end -}}
  {{- $_ := set $used $base true -}}
{{- end -}}
{{- $entries | toJson -}}
{{- end -}}
