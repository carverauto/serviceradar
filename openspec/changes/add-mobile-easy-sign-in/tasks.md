## 1. Confirm the boundaries

- [x] 1.1 Record the operator's choices in the proposal and reconcile any deferred sections before implementation.
- [ ] 1.2 Confirm dependency, license, platform and distribution support for offline QR rendering and scanning and maintained WebAuthn verification. Use the repository dependency workflow for approved additions.
- [ ] 1.3 Register the selected mobile actions in the parity manifest with tracked work and follow the platform feature rules. Use only invented shared scenarios. Keep unreleased actions planned until both platforms have test evidence.

## 2. Add address setup and scanning

- [ ] 2.1 Implement the shared setup read, interactive JSON endpoint, documented schema and Mobile Devices action. Derive the address from trusted configuration and check availability with the discovery policy.
- [ ] 2.2 Test the API and LiveView for identical QR text, personal and administrator views, invalid configuration, unavailable discovery and rejection of non-interactive credentials. Prove existing device grants are unchanged.
- [ ] 2.3 Add an accessible scanner to Flutter Connect on both platforms. Update camera permission descriptions, privacy disclosures and localized denial guidance. Support review, editing, cancel and manual entry.
- [ ] 2.4 Route the confirmed address through discovery and browser authorization, saving a new installation only after sign-in succeeds. Test scanner lifecycle, input rejection, app lock, saved servers, account switching, state mismatch, first-time and saved-server cancellation or token-exchange failure (confirming no new installation is persisted while Connect retains the editable address and previously saved installations stay intact), consent and secure storage in Flutter and aligned shared scenarios.
- [ ] 2.5 Verify trusted private HTTPS, untrusted connections, IP addresses, installation prefixes and SSO with synthetic test installations. Confirm the scanner makes no request before confirmation.

## 3. Add local passkeys

- [x] 3.1 Add the default-off authentication setting, Ash credential resource, challenge state, expiry cleanup and migrations in Core. Add ownership and admin policies and test atomic completion across replicas.
- [x] 3.2 Carry the authentication method through Identity, events, browser claims, OAuth approval, code exchange, refresh, session limits and device displays. Test existing password, SSO, gateway, CLI and MCP flows before enabling writes.
- [x] 3.3 Apply current local eligibility and lockout checks. Cover policy changes, provider-managed users, emergency password access and unavailable configuration. Invalidate credentials and pending enrollment on every password replacement path.
- [x] 3.4 Add shared services, interactive JSON APIs, schemas and Settings actions for policy, self-service and administrative removal. Prove permission changes take effect in an open page, verify Ash policy denials and keep narrow token scopes excluded.
- [x] 3.5 Integrate browser enrollment and sign-in with the selected library. Test fresh password proof, exact origin, user verification, replay, expiry, concurrent account changes, CSRF, rate limits, audit redaction and accessible fallback.
- [ ] 3.6 Exercise browser sign-in with ordinary web and Flutter clients. Verify consent on every mobile authorization, grant isolation, limits, refresh, revocation, password reset and unchanged provider-controlled authentication.

## 4. Add dashboard link copying

- [ ] 4.1 Offer Copy link for valid dashboard web destinations without affecting native rendering or the existing browser option.
- [ ] 4.2 Test folder context, unsupported views, off-site paths, unknown query parameters, installation changes and links without authentication material.

## 5. Verify and release the approved parts

- [ ] 5.1 Run focused Core and web-ng tests, scope and API contract checks, shared scenarios, Flutter formatting, analysis, tests and platform builds. Verify parity and UI evidence on both platforms.
- [ ] 5.2 Document operator setup, private trust prerequisites, passkey recovery, device revocation and the limits of web links. Exercise disabling and rolling back the selected parts.
- [ ] 5.3 Revalidate the change with `openspec validate add-mobile-easy-sign-in --strict`. Archive after delivery and the dependent mobile requirements.
