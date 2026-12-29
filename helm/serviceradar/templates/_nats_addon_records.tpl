{{- /*
The add-on record streams' NATS boundary (openspec changes
add-addon-media-digest-and-record-relay D5 and add-addon-record-returns D4).

ADDON_RECORDS carries the opaque records native add-ons relay
(addons.records.<addon_id>.v1) and ADDON_RETURNS the messages consumers send
back to one add-on instance (addons.returns.<addon_id>.v1). Core owns both.

serviceradar.natsStaticUsers is the complete static user list: the built-in
identities (serviceradar.natsBuiltinUsers) and one user per
addonRecords.consumers entry. Its guarantees cover these static users only;
edge leaf credentials, which core mints, are outside it.

  * Recording events and the recording reader's inbox are excluded from
    wildcard built-in subscriptions, even when publication is paused.

  * Only core publishes recording catalog events (camera.recording.>). Every
    other built-in identity whose publish allow patterns reach the namespace,
    the operator tools pod and the legacy certificate included, is denied it.
    JetStream requests on CAMERA_RECORDING_EVENTS are left to core, the tools
    pod (stream maintenance) and the recording reader's scoped grant; the
    legacy certificate is denied them as the guarded identities are.

  * Recording event replay requests (camera.rpc.recording.replay.v1) are
    sent only by the recording reader and received only by core. Every other
    built-in identity whose allow patterns reach the subject is denied it.

  * The guard keeps built-in identities from operating on ADDON_RECORDS and
    ADDON_RETURNS through the JetStream API (creating, deleting, pulling from
    or acking consumers, purging, reading stored messages, managing either
    stream) and from sending returns. A built-in identity one of whose publish
    allow patterns, literal or wildcard, intersects a guarded subject is
    denied all of them; one that cannot reach them keeps its permissions
    unchanged. Core, the operator tools pod and the legacy organization-wide
    O=ServiceRadar certificate are exempt from this add-on stream guard.
    The guard does not hide records from ServiceRadar's
    own services that already observe broad subject spaces (the gateway's ">"
    subscription, "_INBOX.>" subscribers) or that may manage other streams.
  * A consumer entry names a client certificate CN (`identity`), rendered with
    the chart's subject template like the built-in identities, and the add-on
    IDs it may read (`addons`). For each add-on it may create, inspect, pull
    from, ack and delete exactly one consumer, named <identity>_<addon_id> and
    filtered to that add-on's subject. Identities hold no underscore, so the
    name is unambiguous and no entry can reach another entry's consumer. With
    `returns: true` it may also publish addons.returns.<addon_id>.v1 for those
    add-ons. Its replies arrive under its own inbox prefix,
    _INBOX.<identity>, which the consumer's NATS client must use and which no
    built-in identity's inbox may overlap.
  * Core pulls returns into _INBOX.addon_returns, which only core, the operator
    tools pod and the legacy certificate may subscribe to: a return's payload is
    for one add-on instance, not for every "_INBOX.>" subscriber.

*/ -}}
{{- define "serviceradar.natsSubjectSuffix" -}}
,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US
{{- end -}}

{{- /*
serviceradar.natsSubjectsIntersect renders "true" when some subject matches
both NATS patterns in the two-element list it is given: `>` matches the rest,
`*` matches one token, and literals must be equal.
*/ -}}
{{- define "serviceradar.natsSubjectsIntersect" -}}
{{- $a := splitList "." (index . 0) -}}
{{- $b := splitList "." (index . 1) -}}
{{- $result := "" -}}
{{- $done := false -}}
{{- range $i := until (max (len $a) (len $b) | int) -}}
  {{- if not $done -}}
    {{- if or (ge $i (len $a)) (ge $i (len $b)) -}}
      {{- $done = true -}}
    {{- else -}}
      {{- $x := index $a $i -}}
      {{- $y := index $b $i -}}
      {{- if or (eq $x ">") (eq $y ">") -}}
        {{- $result = "true" -}}
        {{- $done = true -}}
      {{- else if and (ne $x "*") (ne $y "*") (ne $x $y) -}}
        {{- $done = true -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- if not $done -}}
  {{- $result = "true" -}}
{{- end -}}
{{- $result -}}
{{- end -}}

{{- define "serviceradar.natsStaticUsers" -}}
{{- $suffix := include "serviceradar.natsSubjectSuffix" . -}}
{{- $builtin := include "serviceradar.natsBuiltinUsers" . | fromYamlArray -}}
{{- $unguarded := list (printf "CN=serviceradar-core%s" $suffix) (printf "CN=serviceradar-tools%s" $suffix) "O=ServiceRadar" -}}
{{- $guard := list -}}
{{- $recordingStreamApi := list -}}
{{- $auditStreamApi := list -}}
{{- range $stream := list "ADDON_RECORDS" "ADDON_RETURNS" "VANTAGE_STREAM_METADATA" "CAMERA_RECORDING_EVENTS" "AUDIT_CHANGE_EVENTS" -}}
  {{- $streamGuard := list
        (printf "$JS.API.STREAM.*.%s" $stream)
        (printf "$JS.API.STREAM.*.*.%s" $stream)
        (printf "$JS.API.CONSUMER.*.%s" $stream)
        (printf "$JS.API.CONSUMER.*.%s.>" $stream)
        (printf "$JS.API.CONSUMER.*.*.%s" $stream)
        (printf "$JS.API.CONSUMER.*.*.%s.>" $stream)
        (printf "$JS.API.DIRECT.GET.%s" $stream)
        (printf "$JS.API.DIRECT.GET.%s.>" $stream)
        (printf "$JS.ACK.%s.>" $stream)
        (printf "$JS.ACK.*.*.%s.>" $stream) -}}
  {{- $guard = concat $guard $streamGuard -}}
  {{- if eq $stream "CAMERA_RECORDING_EVENTS" -}}
    {{- $recordingStreamApi = $streamGuard -}}
  {{- else if eq $stream "AUDIT_CHANGE_EVENTS" -}}
    {{- $auditStreamApi = $streamGuard -}}
  {{- end -}}
{{- end -}}
{{- $guard = append $guard "addons.returns.>" -}}
{{- $gnmiCollectorInboxPrefix := printf "%s.>" (include "serviceradar.gnmiCollectorNatsInboxPrefix" .) -}}
{{- $reservedInboxes := list "_INBOX.serviceradar.>" "_INBOX.integrity-export.>" (printf "%s.>" (include "serviceradar.mediaWorkerNatsInboxPrefix" .)) $gnmiCollectorInboxPrefix -}}
{{- $users := list -}}
{{- $evidence := eq (include "serviceradar.recordingEvidenceEnabled" .) "true" -}}
{{- $evidenceExport := eq (include "serviceradar.recordingEvidenceExportEnabled" .) "true" -}}
{{- $request := "integrity.rpc.evidence.capabilities.v1" -}}
{{- $response := "integrity.replies.coverage.v1.*" -}}
{{- $bundleRequest := "integrity.rpc.evidence.bundle.v1" -}}
{{- $bundleResponse := "_INBOX.integrity-export.*" -}}
{{- $replay := "camera.rpc.recording.replay.v1" -}}
{{- $gnmiRedeem := "serviceradar.control.gnmi.credentials.redeem" -}}
{{- $core := printf "CN=serviceradar-core%s" $suffix -}}
{{- $gnmiCollectorUser := printf "CN=serviceradar-gnmi-collector%s" $suffix -}}
{{- range $user := $builtin -}}
  {{- /* Only core answers recording event replay requests and only the
         recording reader sends them. A wildcard subscriber could otherwise
         answer a request with a forged reply. */ -}}
  {{- if ne $user.user $core -}}
    {{- range $grant := list $user.publish $user.subscribe -}}
      {{- range $allow := default (list) $grant.allow -}}
        {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $replay) -}}
          {{- $_ := set $grant "deny" (uniq (append (default (list) $grant.deny) $replay)) -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
    {{- range $allow := default (list) (default (dict) $user.subscribe).allow -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $gnmiRedeem) -}}
        {{- $_ := set $user.subscribe "deny" (uniq (append (default (list) $user.subscribe.deny) $gnmiRedeem)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if ne $user.user $gnmiCollectorUser -}}
    {{- range $allow := default (list) (default (dict) $user.subscribe).allow -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $gnmiCollectorInboxPrefix) -}}
        {{- $_ := set $user.subscribe "deny" (uniq (append (default (list) $user.subscribe.deny) $gnmiCollectorInboxPrefix)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- /* Only web-ng and the scoped reader participate in receipt and export queries.
         Exclude broad built-in grants in both directions. */ -}}
  {{- if and $evidence (ne $user.user (printf "CN=serviceradar-web-ng%s" $suffix)) -}}
    {{- $evidenceSubjects := list $request $response -}}
    {{- if $evidenceExport -}}
      {{- $evidenceSubjects = concat $evidenceSubjects (list $bundleRequest $bundleResponse) -}}
    {{- end -}}
    {{- range $grant := list $user.publish $user.subscribe -}}
      {{- range $allow := default (list) $grant.allow -}}
        {{- range $subject := $evidenceSubjects -}}
          {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $subject) -}}
            {{- $_ := set $grant "deny" (uniq (append (default (list) $grant.deny) $subject)) -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- /* Wildcard gateway and general reply subscriptions must not observe
         live recordings, audit change events, or replies addressed to the scoped reader. */ -}}
  {{- $sub := default (dict) $user.subscribe -}}
  {{- $recordings := "camera.recording.>" -}}
  {{- $auditEvents := "audit.>" -}}
  {{- $forwarderInbox := "_INBOX.serviceradar-integrity-forwarder.>" -}}
  {{- range $allow := default (list) $sub.allow -}}
    {{- /* Pull deliveries can carry the original subject to an inbox subscriber. */ -}}
    {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $forwarderInbox) -}}
      {{- $_ := set $sub "deny" (uniq (concat (default (list) $sub.deny) (list $recordings $auditEvents $forwarderInbox))) -}}
    {{- else -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $recordings) -}}
        {{- $_ := set $sub "deny" (uniq (append (default (list) $sub.deny) $recordings)) -}}
      {{- end -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $auditEvents) -}}
        {{- $_ := set $sub "deny" (uniq (append (default (list) $sub.deny) $auditEvents)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- /* Only core publishes recording catalog events and audit change events. */ -}}
  {{- if ne $user.user (printf "CN=serviceradar-core%s" $suffix) -}}
    {{- range $allow := default (list) (default (dict) $user.publish).allow -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $recordings) -}}
        {{- $_ := set $user.publish "deny" (uniq (append (default (list) $user.publish.deny) $recordings)) -}}
      {{- end -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $auditEvents) -}}
        {{- $_ := set $user.publish "deny" (uniq (append (default (list) $user.publish.deny) $auditEvents)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if not (has $user.user $unguarded) -}}
    {{- $returnsInbox := "_INBOX.addon_returns.>" -}}
    {{- $returnsSubject := "addons.returns.>" -}}
    {{- range $allow := default (list) $sub.allow -}}
      {{- /* JetStream pull deliveries can carry the stored subject on the wire. */ -}}
      {{- if or (include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $returnsInbox)) (include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $returnsSubject)) -}}
        {{- $_ := set $sub "deny" (uniq (concat (default (list) $sub.deny) (list $returnsInbox $returnsSubject))) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- $publish := default (dict) $user.publish -}}
  {{- $reaches := false -}}
  {{- range $allow := default (list) $publish.allow -}}
    {{- range $denied := $guard -}}
      {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $denied) -}}
        {{- $reaches = true -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- if and $reaches (not (has $user.user $unguarded)) -}}
    {{- $_ := set $publish "deny" (concat (default (list) $publish.deny) $guard) -}}
    {{- $_ := set $user "publish" $publish -}}
  {{- end -}}
  {{- /* The guard above already covers the recording and audit event streams for guarded
         identities; the otherwise unguarded legacy certificate is denied the
         same requests, leaving them to core and the operator tools pod. */ -}}
  {{- if eq $user.user "O=ServiceRadar" -}}
    {{- range $allow := default (list) $publish.allow -}}
      {{- range $denied := concat $recordingStreamApi $auditStreamApi -}}
        {{- if include "serviceradar.natsSubjectsIntersect" (list (toString $allow) $denied) -}}
          {{- $_ := set $publish "deny" (uniq (append (default (list) $publish.deny) $denied)) -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- range $allow := default (list) (default (dict) $user.subscribe).allow -}}
    {{- if and (hasPrefix "_INBOX." (toString $allow)) (ne (toString $allow) "_INBOX.>") -}}
      {{- $reservedInboxes = append $reservedInboxes (toString $allow) -}}
    {{- end -}}
  {{- end -}}
  {{- $users = append $users $user -}}
{{- end -}}
{{- $taken := dict -}}
{{- range $user := $users -}}
  {{- $_ := set $taken $user.user true -}}
{{- end -}}
{{- range $cn := list "serviceradar-nats" "serviceradar-cnpg-client" -}}
  {{- $_ := set $taken (printf "CN=%s%s" $cn $suffix) true -}}
{{- end -}}
{{- $records := default (dict) .Values.addonRecords -}}
{{- $consumers := $records.consumers -}}
{{- if kindIs "invalid" $consumers -}}
  {{- $consumers = list -}}
{{- end -}}
{{- if not (kindIs "slice" $consumers) -}}
  {{- fail "addonRecords.consumers must be a list" -}}
{{- end -}}
{{- range $i, $entry := $consumers -}}
  {{- $identity := $entry.identity -}}
  {{- if not (and (kindIs "string" $identity) (le (len $identity) 64) (regexMatch `^[a-z0-9][a-z0-9-]*$` $identity)) -}}
    {{- fail (printf "addonRecords.consumers[%d].identity %v must be a certificate CN of at most 64 lowercase letters, digits and hyphens" $i $identity) -}}
  {{- end -}}
  {{- $subject := printf "CN=%s%s" $identity $suffix -}}
  {{- if hasKey $taken $subject -}}
    {{- fail (printf "addonRecords.consumers[%d].identity %q is already a NATS identity or certificate of this chart" $i $identity) -}}
  {{- end -}}
  {{- $_ := set $taken $subject true -}}
  {{- $inbox := printf "_INBOX.%s" $identity -}}
  {{- range $reserved := $reservedInboxes -}}
    {{- if include "serviceradar.natsSubjectsIntersect" (list (printf "%s.>" $inbox) $reserved) -}}
      {{- fail (printf "addonRecords.consumers[%d].identity %q would share the inbox %s of a built-in identity" $i $identity $reserved) -}}
    {{- end -}}
  {{- end -}}
  {{- $addons := $entry.addons -}}
  {{- if not (and (kindIs "slice" $addons) $addons) -}}
    {{- fail (printf "addonRecords.consumers[%d].addons must list at least one add-on ID" $i) -}}
  {{- end -}}
  {{- $returns := false -}}
  {{- if hasKey $entry "returns" -}}
    {{- if not (kindIs "bool" $entry.returns) -}}
      {{- fail (printf "addonRecords.consumers[%d].returns must be true or false" $i) -}}
    {{- end -}}
    {{- $returns = $entry.returns -}}
  {{- end -}}
  {{- $publish := list -}}
  {{- if hasKey $entry "streamMetadata" -}}
    {{- if not (kindIs "bool" $entry.streamMetadata) -}}
      {{- fail (printf "addonRecords.consumers[%d].streamMetadata must be true or false" $i) -}}
    {{- end -}}
    {{- if $entry.streamMetadata -}}
      {{- $publish = concat $publish (list
            "$JS.API.STREAM.INFO.VANTAGE_STREAM_METADATA"
            "$JS.API.STREAM.MSG.GET.VANTAGE_STREAM_METADATA") -}}
    {{- end -}}
  {{- end -}}
  {{- range $addon := $addons -}}
    {{- if not (and (kindIs "string" $addon) (le (len $addon) 128) (regexMatch `^[a-z0-9][a-z0-9_-]*$` $addon)) -}}
      {{- fail (printf "addonRecords.consumers[%d].addons entry %v is not an add-on ID of at most 128 characters" $i $addon) -}}
    {{- end -}}
    {{- $consumer := printf "%s_%s" $identity $addon -}}
    {{- $publish = concat $publish (list
          (printf "$JS.API.CONSUMER.CREATE.ADDON_RECORDS.%s.addons.records.%s.v1" $consumer $addon)
          (printf "$JS.API.CONSUMER.INFO.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.API.CONSUMER.MSG.NEXT.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.API.CONSUMER.DELETE.ADDON_RECORDS.%s" $consumer)
          (printf "$JS.ACK.ADDON_RECORDS.%s.>" $consumer)
          (printf "$JS.ACK.*.*.ADDON_RECORDS.%s.>" $consumer)) -}}
    {{- if $returns -}}
      {{- $publish = append $publish (printf "addons.returns.%s.v1" $addon) -}}
    {{- end -}}
  {{- end -}}
  {{- $users = append $users (dict
        "user" $subject
        "publish" (dict "allow" (uniq $publish))
        "subscribe" (dict "allow" (list (printf "%s.>" $inbox)))) -}}
{{- end -}}
{{- $recordingEventsOn := eq (include "serviceradar.cameraRecordingEventsEnabled" .) "true" -}}
{{- $auditEventsOn := eq (include "serviceradar.auditEventsEnabled" .) "true" -}}
{{- if or $recordingEventsOn $auditEventsOn -}}
  {{- /* Reuse the same mTLS identity when also enrolled for an add-on.
       The forwarder reads by sequence with STREAM.MSG.GET, or uses a pull consumer. */ -}}
  {{- $subject := printf "CN=serviceradar-integrity-forwarder%s" $suffix -}}
  {{- $reader := dict "user" $subject "publish" (dict "allow" (list)) "subscribe" (dict "allow" (list "_INBOX.serviceradar-integrity-forwarder.>")) -}}
  {{- if hasKey $taken $subject -}}
    {{- range $user := $users -}}
      {{- if eq $user.user $subject -}}{{- $reader = $user -}}{{- end -}}
    {{- end -}}
  {{- else -}}
    {{- $users = append $users $reader -}}
  {{- end -}}
  {{- if $evidence -}}
    {{- $_ := set $reader.subscribe "allow" (append $reader.subscribe.allow $request) -}}
    {{- $_ := set $reader.publish "allow" (append $reader.publish.allow $response) -}}
  {{- end -}}
  {{- if $evidenceExport -}}
    {{- $_ := set $reader.subscribe "allow" (append $reader.subscribe.allow $bundleRequest) -}}
    {{- $_ := set $reader.publish "allow" (append $reader.publish.allow $bundleResponse) -}}
  {{- end -}}
  {{- if $recordingEventsOn -}}
    {{- $_ := set $reader.publish "allow" (concat $reader.publish.allow (list
      $replay
      "$JS.API.STREAM.INFO.CAMERA_RECORDING_EVENTS"
      "$JS.API.STREAM.MSG.GET.CAMERA_RECORDING_EVENTS"
      "$JS.API.CONSUMER.CREATE.CAMERA_RECORDING_EVENTS.>"
      "$JS.API.CONSUMER.INFO.CAMERA_RECORDING_EVENTS.>"
      "$JS.API.CONSUMER.MSG.NEXT.CAMERA_RECORDING_EVENTS.>"
      "$JS.ACK.CAMERA_RECORDING_EVENTS.>"
      "$JS.ACK.*.*.CAMERA_RECORDING_EVENTS.>")) -}}
  {{- end -}}
  {{- if $auditEventsOn -}}
    {{- $_ := set $reader.publish "allow" (concat $reader.publish.allow (list
      "$JS.API.STREAM.INFO.AUDIT_CHANGE_EVENTS"
      "$JS.API.STREAM.MSG.GET.AUDIT_CHANGE_EVENTS"
      "$JS.API.CONSUMER.CREATE.AUDIT_CHANGE_EVENTS.>"
      "$JS.API.CONSUMER.INFO.AUDIT_CHANGE_EVENTS.>"
      "$JS.API.CONSUMER.MSG.NEXT.AUDIT_CHANGE_EVENTS.>"
      "$JS.ACK.AUDIT_CHANGE_EVENTS.>"
      "$JS.ACK.*.*.AUDIT_CHANGE_EVENTS.>")) -}}
  {{- end -}}
{{- end -}}
{{- toYaml $users -}}
{{- end -}}
