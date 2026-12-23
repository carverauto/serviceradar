# Change: Push notifications for the mobile apps

## Why

A monitoring app has to reach people when it is closed. iOS and Android deliver
pushes only through Apple (APNs) and Google (FCM), and only from a sender that
holds the app publisher's credentials. A self-hosted installation cannot hold
them: publishing ServiceRadar's keys to every installation would let anyone push
to every user.

## What Changes

- **Push relay.** A small service operated by ServiceRadar holds the APNs and
  FCM credentials and forwards encrypted messages. It cannot read them, keeps no
  message content, and does not need an account for each installation.
- **Mobile push channel.** A new `:native` provider in the notification
  platform. Routing, escalation, suppression and the delivery log apply as they
  do to Slack or email. The mobile push provider states that its messages
  cannot carry action links, so `ServiceRadar.Notifications.ActionLinks` issues
  no action link or action token for its deliveries, whatever its
  `provider_type` is.
- **Device registration**, per user and installation, tied to the mobile grant.
- **In the apps:** categories, deep links to the alert, and acknowledge or
  snooze from the notification. A tap opens the alert in the app, and the
  signed-in user acts through `POST /api/mobile/v1/alerts/:id/...`.
- Self-hosted operators can turn push off, or run their own relay with their own
  app build.

## Impact

- Affected specs: new `mobile-push`.
- Affected code: `ServiceRadar.Notifications.Transports`,
  `ServiceRadar.Notifications.ActionLinks`, provider seeding, new
  device registration resource, notification settings UI, new
  `go/cmd/push-relay`, `mobile/`, gitops deployment for the relay.
- `add-notification-platform` lists "mobile push with retry-until-acknowledged"
  as a non-goal. That stands: this change adds a delivery transport. Repeats
  still come from escalation policies, and PagerDuty or Opsgenie remain the
  answer for on-call rotation.
- New outbound dependency: installations with push enabled connect to the relay
  over HTTPS.
- Depends on: `add-mobile-oauth-and-api`, `add-mobile-app-foundation`,
  `add-mobile-dashboards-and-observability`.
