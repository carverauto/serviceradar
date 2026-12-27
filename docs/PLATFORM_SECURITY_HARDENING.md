# Platform Security Hardening — Operator Notes

This document covers the operator-facing surface added by the
`add-platform-security-hardening` OpenSpec change. The bulk of the
change is invisible (plugs that enforce rate limits, sanitize
uploads, hardened response headers, etc.). What follows is the part
operators need to know to roll it out, monitor it, and tune it.

## 1. Rollout order

Land + observe in this order. Each step is independently revertible.

1. **Section 1–2: shared rate limiter + plug.** Cluster-aware
   `ServiceRadar.Security.RateLimiter` is the only limiter in the
   tree; the transitional `ServiceRadarWebNGWeb.Auth.RateLimiter`
   shim that delegated to it has been removed. Watch for the
   `[:serviceradar, :security, :events, :dropped]` telemetry counter
   to confirm the event recorder is happy.
2. **Section 3: security headers in CSP report-only mode.** Already
   the default in `config/config.exs`. After at least 7 days of
   `/api/security/csp-report` reception, audit
   `Settings → Audit → Events` filtered to `kind = csp_violation` and
   resolve any genuine violations.
3. **Section 4 + 6: upload guard + event stream.** Plug exists;
   wiring onto specific routes happens during the per-controller
   migration (below). Section 5 (webhook signature plug) was dropped
   from scope — serviceradar has no inbound HTTP webhook routes;
   Falco / datasource events flow over NATS.
4. **Section 7–8: lockout machinery + RBAC capabilities.** Lockout
   triggers only fire when controllers call
   `ServiceRadar.Security.Lockouts.record_failed_login/2`, so the
   feature is dormant until the controller migration step.
5. **Section 9: Settings → Audit UI.** Visible immediately to anyone
   with `settings.audit.view`.
6. **Section 10: session cookie hardening.** **One-time forced
   sign-out at the deploy.** Communicate ahead of time.
7. **Controller migration to pipelines** (done for the in-scope
   credential paths in `migrate-controllers-to-security-pipelines`
   and finished in `migrate-dashboard-cli-to-pipelines`). The HTML
   auth routes (`POST /auth/sign-in`, `POST /auth/local/sign-in`,
   password reset), the OIDC callback, the OAuth `/token`
   inline calls, the CLI device-auth `POST /api/v1/cli/auth/device`
   endpoint, and the dashboard publish routes all route through the
   central `ServiceRadar.Security.RateLimiter`; the HTML pipelines
   also include `LockoutCheck` and emit a flash + 303 redirect on
   denial. OIDC feeds `Lockouts.record_failed_login/2` on
   validated-identity failures so cross-IP failed-SSO attempts trip
   the same lockout threshold as local password failures. The CLI
   `POST /api/v1/cli/auth/token` endpoint still calls the limiter
   inline because it must drive the RFC 8628 `slow_down`
   side-effect on the device row; that's a protocol requirement,
   not a shim holdover. The `local_sign_in` LiveView's pre-render
   display calls `ServiceRadar.Security.RateLimiter.check/3`
   directly, for the limit of its address, unless the browser sends the
   known-browser cookie (section 4).
8. **Flip CSP to enforce.** `config :serviceradar_web_ng,
   ServiceRadarWebNGWeb.Plugs.SecurityHeaders, csp_mode: :enforce`
   once report-only has been clean for ≥ 7 days. Keep the report URI
   in place — enforced CSP still emits reports for the bits the
   browser blocked.

   In report-only mode, pages with a CSP also send an enforced policy
   of `frame-ancestors 'self'; base-uri 'self'; object-src 'none'`.
   This allows same-origin framing, blocks cross-origin base URLs and
   blocks embedded objects. Enforce mode preserves the router's stricter
   `frame-ancestors 'none'` on browser and API docs pages, blocking even
   same-origin framing. In both modes, the security headers plug sends
   `X-Frame-Options: SAMEORIGIN` even on responses without a CSP.

## 2. Required env vars (release builds)

`config/prod.exs` reads these at `mix release` time. Builds will
**fail** if either salt is missing.

| Variable                  | Required | Default     | Notes |
|---------------------------|----------|-------------|-------|
| `SESSION_SIGNING_SALT`    | yes      | —           | 16+ random bytes; rotating invalidates sessions. |
| `SESSION_ENCRYPTION_SALT` | yes      | —           | 16+ random bytes; rotating invalidates sessions. |
| `SESSION_COOKIE_SECURE`   | no       | `true`      | Set to `false` only for staging served over HTTP. |

Generate fresh values with `mix phx.gen.secret 32 | head -c 24`.

## 3. Tuning rate limit buckets

Buckets live in `config :serviceradar_core, ServiceRadar.Security.RateLimiter`.
Each entry is `[limit: N, window_seconds: S]` (sliding window).
Override per environment as needed:

```elixir
# config/runtime.exs or per-env config
config :serviceradar_core, ServiceRadar.Security.RateLimiter,
  buckets: %{
    cli_device_auth: [limit: 60, window_seconds: 60]
  }
```

`config.exs` ships sensible defaults for all named buckets. No environment
variable or Helm value changes a bucket, so another number needs an image of
your own.

Sign-in buckets count failures, not people, so most offices behind one address
need no higher number. `auth_password_address` and `auth_oidc_failure` are the
two that a whole address shares: 30 wrong passwords and 100 failed callbacks a
minute. A request takes its place before the password or the identity provider is
checked and gets it back on success, so more than 30 password sign-ins, or 100
callbacks, in flight at one moment from one address can still be refused. A very
large office can reach 30 when many people sign in at once from browsers that are
not known (section 4), for example after `SECRET_KEY_BASE` has changed. They can
sign in again after at most a minute. A limit is exact on one web-ng node: a
burst spread over several nodes can fill it once on each before they learn of
each other. `auth_account_lockout` holds the number of failures, and the time
they count for, that lock an account. The
[API reference](docs/api-reference.md#sign-in-and-token-requests) lists all of
them.

## 4. Unlocking an account

Anybody who knows the name of an account can lock it with 20 wrong passwords,
also for `/auth/local` and also the emergency administrator. This does not stop
a browser that has signed in to the account with its password on a web form, or
set that password from a reset link, within the last 90 days. Such a browser has
a limit of its own, 10 wrong passwords an hour (`auth_known_browser`), and is
locked out like any other when it has used them up.

So sign in once as the emergency administrator from the browser you would use in
an emergency, and again after changing the password (unless you reset it from a
link in that browser) or the email address, which makes prior browsers unknown.
A new browser, a private window, deleted cookies and the OAuth password grant
are not covered. Keep a second administrator account, and restrict `/auth/local`
at the network.

The limit of 30 wrong passwords a minute that a whole address shares
(`auth_password_address`) does not stop a known browser either, and its wrong
passwords do not count there. While that limit is full, every other password
sign-in from the address is refused, also with the right password: browsers that
are new or have used up their 10 wrong passwords, and the OAuth password grant,
which knows no browsers. Single sign-on has a limit of its own and still works.

Behind an ingress or gateway that hides client addresses, web-ng sees one address
for everybody. Anybody on the internet can then keep that limit full, and only
known browsers can sign in with a password. Let web-ng read the real address, and
list only the proxy's own range:

| | Helm | Docker Compose (`.env`) |
| --- | --- | --- |
| Trust the header | `webNg.clientIp.trustXForwardedFor: true` | `SERVICERADAR_TRUST_X_FORWARDED_FOR=true` |
| The proxy | `webNg.clientIp.trustedProxyCidrs` | `SERVICERADAR_TRUSTED_PROXY_CIDRS` |

The Caddy of the Compose stack hides client addresses until both are set. See
[Client addresses](docs/docker-setup.md#client-addresses).

While the limit is full, `/auth/local` shows a waiting message in place of the
form. A browser that sends the cookie described below always gets the form. The
page does not look inside the cookie, so it shows nobody whether an account
exists or whether the cookie still holds.

The browser is recognised by the cookie `_serviceradar_web_ng_known_browser`. It
is encrypted with `SECRET_KEY_BASE`, `HttpOnly`, `SameSite=Lax`, limited to
`/auth`, and `Secure` when the session cookie is. It holds, for at most 5
accounts, a digest of the account name, a random browser id, a digest of the
stored password hash and the time of the last sign-in. Changing
`SECRET_KEY_BASE` makes every browser unknown. Signing out keeps the cookie. If
somebody may have copied it, set a new password: until then the copy has the same
10 attempts an hour and can use them up for the owner's browser.

A lockout is therefore no way to keep a person out, also not one without an end.
Deactivate the account or set a new password instead.

Wrong passwords of a known browser appear under `Settings → Audit → Events` as
`login_failed` with `known_browser: true` in the details. They do not count
towards a lockout.

1. `Settings → Audit → Lockouts`.
2. Confirm the actor in the table (a lockout row also lists the
   trigger reason and expiration).
3. Click **Unlock**. Requires `settings.audit.manage`.
4. A `:lockout_cleared` SecurityEvent records the admin who cleared
   it. The lockout row stays in the table with `cleared_at` /
   `cleared_by` populated for audit history. Failures from before the
   unlock no longer count.

Automatic expiration: lockouts default to a 1h `expires_at`. A lockout
added with `ServiceRadar.Security.AuthLockout.lock_actor/2` and
`expires_at: nil` stays until it is unlocked, and known browsers pass it
like any other. Accounts are compared in lower case and without surrounding
space. `lock_actor/2` stores them that way; a row an earlier release stored in
another spelling no longer locks the account and must be added again.

## 5. CSP escape hatch

If a specific route serves third-party content that violates CSP:

- Switch back to `:report_only` via runtime config without redeploying.
  The three rules in rollout step 8 still apply.
- Keep the security headers plug in the pipeline. Removing it drops
  the frame header and leaves the router's CSP in force.
- Long-term: extend `@csp` in `router.ex` with the specific
  directive (`script-src 'self' https://trusted.example`).

## Audit history

Open **Settings → Audit → History** (`/settings/audit/history`) with
`settings.audit.view` to browse the merged timeline of configured
PaperTrail resources and StatefulAlertRule mutations. Both are included
when no resource filter is selected. Filter by resource, actor identifier,
or action (`since` / `until` time-range filtering is supported at the
`AuditHistory.list_recent/1` module API level, not as page controls);
select a row to inspect **Changes** and **Action inputs**, each rendered
as pretty-printed JSON with values over 8 KB replaced by a
`(N bytes, truncated)` placeholder. **Action inputs** is blank when the
resource does not store inputs. For StatefulAlertRule, these show
changed attributes and the submitted mutation values respectively,
alongside actor attribution. StatefulAlertRule (AshEvents) rows are
gated by the shared `settings.audit.view` policy.

PaperTrail reads apply the policies defined on each version resource.
Without `settings.credentials.manage`, network credential secrets and
rules still appear in the resource filter, but selecting either returns
no rows. New credential secret versions record the actor, action and
changed public fields. They omit both the plaintext and encrypted payload.

The actor filter accepts the value shown in the **Actor** column or the
actor's id. It selects matching rows before the page is cut, for
StatefulAlertRule events and for every PaperTrail resource on the default
list. Rows that record no actor show a dash and match no actor filter.

**Origin** shows the recorded source for StatefulAlertRule events and `—`
for PaperTrail versions. Source classification is defined by
[StampEventSource](../elixir/serviceradar_core/lib/serviceradar/observability/changes/stamp_event_source.ex).
The configurable resource lists and query contract are owned by
[AuditHistory](../elixir/serviceradar_core/lib/serviceradar/security/audit_history.ex).
Operators can scope or override the default PaperTrail allow-list (e.g. to
exclude high-write-volume resources) in configuration:

```elixir
config :serviceradar_core, ServiceRadar.Security.AuditHistory,
  resources: [
    ServiceRadar.Credentials.NetworkCredentialSecret,
    ServiceRadar.Credentials.NetworkCredentialRule,
    ServiceRadar.Security.AuthLockout
  ]
```

## 6. Known follow-ups

- **Cluster-aggregated rate-limit inspection.** The
  `Settings → Audit → Rate Limits` panel is not built yet — bucket
  state lives in per-node ETS and needs an aggregated read path.
- **Per-IP progressive backoff inside the limiter.** Cross-IP account
  lockout (section 7.4) is in place; the `[1m, 5m, 30m, 24h]`
  escalation inside the sliding-window math is a separate change.
- **`mix ash.codegen` workflow rework.** The migration file
  (`20260512040000_add_security_resources.exs`) was hand-written
  with `use Ecto.Migration` to match every other migration in
  `priv/repo/migrations/`. The Ash codegen workflow described in
  `elixir/serviceradar_core/CLAUDE.md` is currently unusable
  because `priv/resource_snapshots/` was gitignored in the January
  cleanup PR. Settling that convention is tracked in GitHub
  issue [#3456](https://github.com/carverauto/serviceradar/issues/3456).
