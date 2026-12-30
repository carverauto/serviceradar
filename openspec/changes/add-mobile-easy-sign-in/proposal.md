# Change: Make mobile sign-in easier with server QR codes and local passkeys

## Why

Entering an installation address on a phone is awkward, especially when it
includes a port or base path. People with a long local password should be able
to use a passkey in the same browser that already handles mobile sign-in.
A dashboard that needs a browser should also be easy to send to a computer.

## What Changes

- In Settings > Mobile Devices, **Add a phone** shows the installation's
  HTTPS address as text and a QR code. On iOS and Android, **Scan a code**
  fills in Connect. The user checks the address and chooses **Connect**.
  The QR carries no authority to sign in. Typing the address still works.
- Connect uses existing discovery and opens the system browser once, saving a
  new installation only after sign-in succeeds so cancelled or failed
  first-time attempts remain unsaved (reconciling `add-mobile-app-foundation`
  with current Flutter behavior). Local users may choose an enrolled passkey
  or their existing password. SSO users follow the provider's normal sign-in
  and second-factor policy. Every mobile authorization still asks for consent
  on the phone.
- Add opt-in WebAuthn for eligible local accounts on the shared web sign-in
  page. Users manage their own passkeys in Settings > Profile. Administrators
  can enable the feature and clear a user's passkeys. Shared services and
  authenticated JSON APIs enforce the same decisions as Settings.
- Keep supported dashboards in Flutter. Offer **Copy link** beside existing
  web destinations so a person can open them on a computer. A browser may
  require its own login. The link carries no mobile credentials.

## Approved decisions

On 2026-12-30 the operator approved all four choices for implementation.

1. **QR scope** - Use address entry only, with the usual mobile
   browser and consent. A person without a passkey, password manager or SSO
   session may still need to type a password. Signing in solely by approving
   the phone on another computer would require a separate grant proposal.
2. **Private deployments** - Require verified HTTPS in each client, including
   the browser. A private CA must already be trusted where used. Keep manual
   entry and clear recovery instructions for sites that cannot use a code.
3. **Passkeys** - Allow administrators to opt in for eligible local accounts.
   Keep password recovery, clear all passkeys on password change or reset, and
   keep device sign-out a separate, clearly linked action. This adds another
   sign-in method. Requiring a second factor for every local login is separate.
4. **Dashboard links** - Add copying as a choice and preserve explicit web
   navigation. The app never transfers its session to the browser.

The address shortcut and dashboard action can ship independently. The
shortcut also works when a deployment leaves passkeys disabled.

## Impact

- This affects `mobile-app`, `mobile-api`, `ash-authentication`,
  `platform-security` and `mobile-observability`. The `mobile-app` delta
  modifies `Users connect to any installation by URL` from
  `add-mobile-app-foundation` to save new installations only after sign-in
  succeeds and adds QR scanning, authorization and trust requirements; the
  remaining deltas add requirements.
- The implementation targets `mobile/flutter` on both platforms, mobile
  parity records and scenarios, Core Identity, web-ng Settings, authentication,
  OAuth, API schemas and tests. Passkeys require persistent credential records,
  short-lived challenge state and an authentication setting. This proposal
  changes no production code, dependencies, manifests or schema.
- Coordinate with `add-mobile-app-foundation`, `add-mobile-oauth-and-api`,
  `add-mobile-state-and-place`, `add-server-side-local-login-policy`,
  `update-sign-in-limits`, `add-mobile-dashboards-and-observability` and
  `add-dashboard-sdk-mobile-views`. Archive `add-mobile-app-foundation` and
  the other underlying requirements first; this change modifies a requirement
  `add-mobile-app-foundation` adds. Preserve the existing mobile API level and
  grant contract.
