## 1. Relay
- [ ] 1.1 `go/cmd/push-relay`: register, rotate, delete, send; attestation checks; rate limits; store.
- [ ] 1.2 APNs and FCM clients with fakes; dead-token reporting.
- [ ] 1.3 Tests: a wrong secret, unknown handle, oversized body and replayed attestation are refused; logs hold no token, secret or body.
- [ ] 1.4 Fuzz request parsing; image, gitops deployment, metrics and alerts.

## 2. Installation
- [ ] 2.1 Device registration resource with encrypted key and secret; API in the `mobile` allowlist.
- [ ] 2.2 `mobile_push` transport: recipients, authorization at dispatch, encryption, per-phone outcomes.
- [ ] 2.2a Providers state whether their messages can carry action links; the mobile push provider states no, and `ActionLinks` issues nothing for such a provider whatever its `provider_type`. Test: a push delivery leaves no row in `notification_action_tokens` and its template gets no links.
- [ ] 2.3 Settings: enable, relay URL, channel recipients, test send, registered phones.
- [ ] 2.4 Shared encryption test vectors in `contracts/mobile/`.

## 3. Apps (both platforms)
- [ ] 3.1 Permission request with explanation, registration, token rotation.
- [ ] 3.2 Decrypt, display, group by incident, replace on update, clear on resolve.
- [ ] 3.3 Deep links across several saved installations; acknowledge and snooze actions through `/api/mobile/v1/alerts`.
- [ ] 3.4 Session-expiry warnings.
- [ ] 3.5 Property tests: any payload encrypted by one implementation decrypts in the others, and any altered byte is rejected. Fuzz the envelope parser.

## 4. End to end
- [ ] 4.1 Physical iPhone and Android phone, apps closed: alert fired, received, acknowledged from the notification.
- [ ] 4.2 Repeat with the relay unreachable and confirm the fallback channel fires.
- [ ] 4.3 Docs: what the relay sees, firewall rules, running your own.
