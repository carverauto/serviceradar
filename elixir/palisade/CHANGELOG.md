# Changelog

All notable changes to palisade are recorded here. The project follows
[Semantic Versioning](https://semver.org/).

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
