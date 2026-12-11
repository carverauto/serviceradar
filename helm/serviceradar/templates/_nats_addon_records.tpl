{{- /*
The add-on record streams' NATS boundary (openspec changes
add-addon-media-digest-and-record-relay D5 and add-addon-record-returns D4).

ADDON_RECORDS carries the opaque records native add-ons relay
(addons.records.<addon_id>.v1) and ADDON_RETURNS the messages consumers send
back to one add-on instance (addons.returns.<addon_id>.v1). Core owns both.

serviceradar.natsStaticUsers is the complete static user list: the built-in
identities (serviceradar.natsBuiltinUsers) and one user per
addonRecords.consumers entry.

  * Every built-in identity except core whose publish grants hold a wildcard
    that could reach the streams (">", "*", or one under $JS or addons) is
    denied the JetStream API and acks of both streams and publishing returns.
    Most built-ins hold "$JS.API.>" for their own streams, which would
    otherwise let them create a consumer on, or read messages from, any
    stream. The operator tools pod and the legacy organization-wide
    certificate stay open by design, as they are for every other subject.
  * A consumer entry names a client certificate CN (`identity`), rendered with
    the chart's subject template like the built-in identities, and the add-on
    IDs it may read (`addons`). For each add-on it may create, inspect, pull
    from, ack and delete exactly one consumer, named <identity>_<addon_id> and
    filtered to that add-on's subject. Identities hold no underscore, so the
    name is unambiguous and no entry can reach another entry's consumer. With
    `returns: true` it may also publish addons.returns.<addon_id>.v1 for those
    add-ons. Its replies arrive under its own inbox prefix,
    _INBOX.<identity>, which the consumer's NATS client must use.

With no entries nobody but core can consume either stream or publish a return.
*/ -}}
{{- define "serviceradar.natsSubjectSuffix" -}}
,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US
{{- end -}}

{{- define "serviceradar.natsStaticUsers" -}}
{{- $suffix := include "serviceradar.natsSubjectSuffix" . -}}
{{- $builtin := include "serviceradar.natsBuiltinUsers" . | fromYamlArray -}}
{{- $unguarded := list (printf "CN=serviceradar-core%s" $suffix) (printf "CN=serviceradar-tools%s" $suffix) "O=ServiceRadar" -}}
{{- $guard := list -}}
{{- range $stream := list "ADDON_RECORDS" "ADDON_RETURNS" -}}
  {{- $guard = concat $guard (list
        (printf "$JS.API.*.%s" $stream)
        (printf "$JS.API.*.%s.>" $stream)
        (printf "$JS.API.*.*.%s" $stream)
        (printf "$JS.API.*.*.%s.>" $stream)
        (printf "$JS.API.*.*.*.%s" $stream)
        (printf "$JS.API.*.*.*.%s.>" $stream)
        (printf "$JS.ACK.%s.>" $stream)) -}}
{{- end -}}
{{- $guard = append $guard "addons.returns.>" -}}
{{- $users := list -}}
{{- range $user := $builtin -}}
  {{- $publish := default (dict) $user.publish -}}
  {{- /* Only a wildcard under $JS or addons, or a bare wildcard, can reach the guarded subjects. */ -}}
  {{- $reaches := false -}}
  {{- range $allow := default (list) $publish.allow -}}
    {{- $tokens := splitList "." (toString $allow) -}}
    {{- if and (has (first $tokens) (list ">" "*" "$JS" "addons")) (or (has "*" $tokens) (has ">" $tokens)) -}}
      {{- $reaches = true -}}
    {{- end -}}
  {{- end -}}
  {{- if and $reaches (not (has $user.user $unguarded)) -}}
    {{- $_ := set $publish "deny" (concat (default (list) $publish.deny) $guard) -}}
    {{- $_ := set $user "publish" $publish -}}
  {{- end -}}
  {{- $users = append $users $user -}}
{{- end -}}
{{- $taken := dict -}}
{{- range $user := $users -}}
  {{- $_ := set $taken $user.user true -}}
{{- end -}}
{{- $records := default (dict) .Values.addonRecords -}}
{{- range $i, $entry := default (list) $records.consumers -}}
  {{- $identity := toString (default "" $entry.identity) -}}
  {{- if not (regexMatch `^[a-z0-9][a-z0-9-]*$` $identity) -}}
    {{- fail (printf "addonRecords.consumers[%d].identity %q must be a certificate CN of lowercase letters, digits and hyphens" $i $identity) -}}
  {{- end -}}
  {{- $subject := printf "CN=%s%s" $identity $suffix -}}
  {{- if hasKey $taken $subject -}}
    {{- fail (printf "addonRecords.consumers[%d].identity %q is already a NATS identity of this chart" $i $identity) -}}
  {{- end -}}
  {{- $_ := set $taken $subject true -}}
  {{- $addons := default (list) $entry.addons -}}
  {{- if not $addons -}}
    {{- fail (printf "addonRecords.consumers[%d].addons must list at least one add-on ID" $i) -}}
  {{- end -}}
  {{- $inbox := printf "_INBOX.%s" $identity -}}
  {{- $publish := list "$JS.API.INFO" "$JS.API.STREAM.INFO.ADDON_RECORDS" -}}
  {{- range $addon := $addons -}}
    {{- $addon = toString $addon -}}
    {{- if not (regexMatch `^[a-z0-9][a-z0-9_-]*$` $addon) -}}
      {{- fail (printf "addonRecords.consumers[%d].addons entry %q is not an add-on ID" $i $addon) -}}
    {{- end -}}
    {{- $consumer := printf "%s_%s" $identity $addon -}}
    {{- $publish = concat $publish (list
          (printf "$JS.API.CONSUMER.CREATE.ADDON_RECORDS.%s.addons.records.%s.v1" $consumer $addon)
          (printf "$JS.API.CONSUMER.INFO.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.API.CONSUMER.MSG.NEXT.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.API.CONSUMER.DELETE.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.ACK.ADDON_RECORDS.%s.>" $consumer)) -}}
    {{- if $entry.returns -}}
      {{- $publish = append $publish (printf "addons.returns.%s.v1" $addon) -}}
    {{- end -}}
  {{- end -}}
  {{- $users = append $users (dict
        "user" $subject
        "publish" (dict "allow" (uniq $publish))
        "subscribe" (dict "allow" (list (printf "%s.>" $inbox)))) -}}
{{- end -}}
{{- toYaml $users -}}
{{- end -}}
