## Decisions

### D1. A relay, because the platforms require one

Home Assistant and Mattermost solve the same problem the same way. Alternatives:

- Ship the credentials with the product: rejected, they would be public.
- Each installation builds its own app: rejected as the default, supported as an
  option through the relay URL setting.
- Background polling: iOS does not run it on a dependable schedule, so alerts
  would arrive late or never.

### D2. The phone registers with the relay, not the installation

1. The app gets its APNs or FCM token and registers it with the relay, proving
   it is a genuine build with App Attest or Play Integrity.
2. The relay returns an opaque handle and a send secret for that handle.
3. The app gives the handle, send secret and a message key to the installation
   over its normal authenticated API.

An installation can push only to phones that enrolled with it, and the relay
never learns which user or organization a handle belongs to. It does see source
IP addresses and message timing, which the documentation says plainly. Each
saved installation gets its own handle.

Attestation limits abuse but is not available everywhere, for example on Android
without Google services. Those devices have no push, and the app says so.

### D3. End-to-end encryption

The app creates a random 256-bit key per installation. The installation encrypts
each payload with AES-256-GCM, with the handle as associated data. The key
exists only on the phone and, encrypted at rest, on the installation. On iOS a
Notification Service Extension decrypts; on Android the message service does. If
decryption fails, the phone shows "New ServiceRadar alert" with no detail.

Payloads carry identifiers, severity, title and a short summary within the 4 KB
platform limit. They never carry signed action links: the app acts through its
own session.

### D3a. No action tokens for mobile push

Today `ServiceRadar.Notifications.ActionLinks` mints and stores a token in
`notification_action_tokens` for every delivery whose provider type is
`:native`, `:declarative` or `:wasm_plugin`, and offers the links to the message
template. A token that is never sent is still a live capability in the
database, so not sending it is not enough.

A provider therefore states whether its messages can carry action links. The
mobile push provider states no. `ActionLinks` issues nothing for such a
provider, whatever its `provider_type` is: no token is created or stored, and
the template gets no links. The provider stays `:native`; it is not disguised
as `:stream` to avoid the minting. A tap opens the alert in the app, where the
signed-in user acts through
`POST /api/mobile/v1/alerts/:id/{acknowledge,snooze,unsnooze,resolve}`.

### D4. A channel in the notification platform

A mobile push channel names recipients (users and role profiles). At dispatch it
resolves their registered phones and drops any user who can no longer view the
alert. The delivery row keeps its meaning, and each phone's outcome is recorded
under it: a channel is delivered when the relay accepted at least one phone. A
user without a registered phone is recorded as such, so "why was I not paged?"
has an answer.

A platform reply that a token is dead removes the registration. Relay outage is
a retryable failure, and the channel's existing fallback applies.

### D5. Registration follows the grant

Revoking the grant deletes the registration. An expired session does not
silently stop pages: the app warns before the session limit and again, by
notification, when sign-in is needed.

### D6. Interruption levels

Critical alerts request time-sensitive delivery on iOS and a high-importance
channel on Android. Apple's critical-alert entitlement, which breaks through
mute, needs Apple's approval and is not assumed.

### D7. Relay shape

A stateless Go service with a small store: handle, platform token, hash of the
send secret, last use. Rate limits apply per handle and per source. Handles
unused for 90 days expire. No message content is stored or logged. It deploys
through gitops, separately from any installation.

## Cost

One small always-on service with a database, reached by every installation that
uses push. If it is down, no phone is notified, so it needs monitoring and an
on-call owner. This is the only part of the mobile work that ServiceRadar must
operate for self-hosted users.

## Risks / Trade-offs

- Self-hosted users depend on a ServiceRadar service for push. It is optional,
  its code is public, and it cannot read messages.
- Delivery by Apple and Google is best effort. The UI must not present push as
  guaranteed paging.

## Owner decisions (2026-12-21)

- ServiceRadar operates the relay.
- Push is off on self-hosted installations until an administrator enables it.

## Open Questions

- Relay hostname. `push.serviceradar.cloud` is the working name. Installations
  read it from a setting, but operators will put it in firewall rules, so it
  should be final before the first release.
