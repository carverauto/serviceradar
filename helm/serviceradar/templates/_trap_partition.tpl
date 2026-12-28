{{/* Keep the NATS grant in step with snmp_trap::encode_partition_token.
     Index bytes rather than runes so UTF-8 is encoded byte for byte. */}}
{{- define "serviceradar.trapPartitionToken" -}}
{{- $name := toString . -}}
{{- range $i := until (len $name) -}}
  {{- $byte := index $name $i -}}
  {{- $char := printf "%c" $byte -}}
  {{- if regexMatch "^[a-zA-Z0-9-]$" $char -}}
    {{- $char -}}
  {{- else -}}
    {{- printf "_%02x" $byte -}}
  {{- end -}}
{{- end -}}
{{- end -}}
