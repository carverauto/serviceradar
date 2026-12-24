# Changelog

All notable changes to palisade are recorded here. The project follows
[Semantic Versioning](https://semver.org/).

## Unreleased

### Security & Safety Fixes

- `Palisade.ClientIP`: read the end of an oversized forwarding header, which the
  nearest proxies wrote, instead of ignoring the header. A client behind a trusted
  proxy could send a long header to be counted and logged as the proxy.

## 0.3.1

### Security & Safety Fixes

- `Palisade.OIDC.Client`:
  - Normalize `extra_params` keys to strings before merging in `authorize_url/2` so string-keyed extra parameters can never duplicate or override protected OIDC parameters (`redirect_uri`, `state`, `nonce`, `code_challenge`, etc.), and append query parameters cleanly onto endpoints that already carry a query string.
  - Enforce OIDC Core 1.0 §3.1.3.7 `azp` validation in `verify_id_token/3` (required when `aud` has multiple entries; must match `client_id` whenever present) and reject explicit `"logout+jwt"` / `"at+jwt"` header `typ` confusion unless `:typ` is explicitly overridden.
  - Enforce OIDC Back-Channel Logout 1.0 §2.4 rules in `verify_logout_token/3`: require `events["http://schemas.openid.net/event/backchannel-logout"]` to be a JSON object (map), require numeric `iat`, and enforce a configurable `:max_age_seconds` (default 600s) when `exp` is omitted.
  - Avoid logging raw error response bodies in `exchange_code/4` and `refresh_tokens/3`; log only safe RFC 6749 error fields.
- `Palisade.JWT.Verifier`:
  - Reject explicit falsy or empty `:issuer`/`:iss` and `:audience`/`:aud` options instead of silently skipping validation.
  - Add a configurable `:max_token_bytes` guard (default 16 KiB) and validate `:clock_skew_seconds` as a non-negative integer.
- `Palisade.OIDC.JWKS`:
  - Make the 60-second `force_refresh` throttle guard atomic via the cache owner process to prevent concurrent unknown-`kid` upstream stampedes.
  - Bound cached JWKS entries with configurable `:max_entries` (default `1_000`).
  - Fail closed on unknown algorithms in `select_jwk/3` and enforce JWK `key_ops` (`"verify"`) when present.
- `Palisade.NetworkAddressPolicy`:
  - Block additional special-use IPv6 SSRF ranges: NAT64 (`64:ff9b::/96`, `64:ff9b:1::/48`), 6to4 (`2002::/16`), Teredo / IETF protocol (`2001::/23`), documentation (`2001:db8::/32`), deprecated site-local (`fec0::/10`), discard (`100::/64`), SIIT (`::ffff:0:0:0/96`), and deprecated IPv4-compatible (`::/96`).
  - Fail closed on out-of-range IPv4/IPv6 tuple elements, strip trailing dots on hostnames, and reject `*.localhost` (RFC 6761) before DNS.
- `Palisade.OutboundURLPolicy` & `Palisade.OutboundFetch`:
  - Reject userinfo, fragments, backslashes, ASCII control characters, and invalid UTF-8 in outbound URLs, and share strict loopback validation + timeouts for `allow_insecure_http_local: true`.
  - Cap outbound response bodies via configurable `:max_body_bytes` (default 1 MiB) and explicitly pin `compressed: false` in `req_opts/0`.
- `Palisade.Plug.RequestGuard`:
  - Normalize paths for `:by_path` `allowed_query_params` so trailing/duplicate slashes cannot bypass query parameter restrictions, and reject duplicate `content-length` headers on `GET`/`HEAD`.
- `Palisade.RateLimit.ETS`:
  - Guard the denial decrement counter update against concurrent sweep races (`ArgumentError` / negative values).
- `Palisade.SessionCookie` & `Palisade.RedirectOrigin`:
  - Enforce RFC 6265 cookie-name token syntax and reject any explicit non-`true` `:http_only`/`:secure` option in `SessionCookie`.
  - Enforce `String.valid?/1` and reject backslashes in `RedirectOrigin` origin and redirect URI parsing.

## 0.3.0

### Added

- `Palisade.PKCE`: RFC 7636 S256 verifier generation, challenge derivation,
  format validation, and constant-time verification.
- `Palisade.Token`: CSPRNG token generation (base64url and hex), SHA-256 raw
  and hex digesting, and constant-time digest verification.
- `Palisade.RedirectOrigin`: open-redirect safe relative-path sanitization,
  normalized origin allowlist checks, and OAuth/OIDC `redirect_uri` validation
  (including opt-in RFC 8252 loopback ephemeral port support).
- `Palisade.SessionCookie`: hardened Plug cookie options builder and
  RFC 6265bis `__Host-` / `__Secure-` prefix invariant checks.
- `Palisade.OIDC.Discovery`: SSRF-safe OIDC discovery metadata fetcher and
  endpoint validator built on `Palisade.OutboundFetch` and
  `Palisade.OutboundURLPolicy`, with optional ETS TTL caching.
- `Palisade.OIDC.JWKS`: consumer-supervised ETS JWKS cache (`child_spec/1`)
  enforcing a 60-second unknown-`kid` refetch throttle and JWK selection.
- `Palisade.JWT.Verifier`: asymmetric JWT signature (`EdDSA`, `ES256`,
  `RS256` by default; rejects `alg: "none"` and `HS*`) and claims verifier
  with 60-second clock skew and throttled JWKS refresh on unknown `kid`.
- `Palisade.OIDC.Client`: config-parameterized OIDC client supporting
  `authorize_url/2`, `exchange_code/4` (with 2-attempt 150ms `:closed`
  connection retry), `refresh_tokens/3`, `verify_id_token/3`,
  `verify_logout_token/3` (Back-Channel Logout), and `extract_user_info/2`.
- `jose ~> 1.11.13`, `jason ~> 1.2`, and `ex_doc ~> 0.34` (dev) dependencies;
  `req` constraint widened to `~> 0.6 or ~> 0.7`.

### Fixed

- A JWKS refresh that fails keeps the previously cached keys.
- Link-local IPv6 checks cover the whole `fe80::/10` range.
- Redirect URI port checks read the port from the authority, so a port
  inside the path or query does not count.

## 0.2.0

### Added

- `Palisade.Plug.SecurityHeaders`: content security policy from a keyword
  list (enforce or report-only, optional report URI), HSTS on HTTPS or when
  forced, `Permissions-Policy`, `Referrer-Policy`, `X-Content-Type-Options`
  and `X-Frame-Options`, with a strict same-origin default policy.
- `Palisade.ClientIP` and `Palisade.Plug.RemoteIP`: client address
  resolution that reads `X-Forwarded-For` only from trusted proxy CIDRs,
  bounded by header bytes, address count and header count.
  `ClientIP.from_connect_info/2` resolves LiveView connect info the same way.
- `Palisade.RateLimit` behaviour, `Palisade.RateLimit.ETS` (single-node
  sliding-window counter on a bounded table that denies new keys when full)
  and `Palisade.Plug.RateLimit` (named buckets, `x-ratelimit-*` and
  `retry-after` headers, JSON or HTML 429, custom denial callback).
- `Palisade.ConnectionLimiter`: global and per-key caps on active
  connections and on admission rate, with slots released when the owning
  process exits.
- `Palisade.Plug.RequestGuard`: rejects GET and HEAD requests with a body or
  `transfer-encoding`, over-long query strings, too many headers, and query
  parameters outside an optional allow-list.
- `plug ~> 1.14` dependency.

### Changed

- `NetworkAddressPolicy.cidr_contains?/2` and `ip_in_any_cidr?/2` match an
  IPv4-mapped IPv6 address (`::ffff:10.0.0.5`) against IPv4 CIDRs, and an
  IPv4 CIDR written in mapped form against IPv4 addresses. Malformed address
  tuples and non-list CIDR arguments now return `false` instead of raising.

### Fixed

- The hex.pm "Source" link points at the GitHub repository. The published
  0.1.0 package linked to a retired host.

## 0.1.0

- `Palisade.NetworkAddressPolicy`, `Palisade.OutboundURLPolicy` and
  `Palisade.OutboundFetch`.
