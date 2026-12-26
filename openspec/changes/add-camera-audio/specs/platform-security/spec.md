## MODIFIED Requirements

### Requirement: Hardened response headers

The system SHALL apply a defense-in-depth response-header policy via `ServiceRadarWebNGWeb.Plugs.SecurityHeaders`. The policy MUST include a Content Security Policy (initially shipped in report-only mode), HSTS when the request scheme is `https`, `Referrer-Policy: strict-origin-when-cross-origin`, a Permissions-Policy that by default denies camera/geolocation/payment and allows the microphone for ServiceRadar's own origin only (`microphone=(self)`), and `X-Permitted-Cross-Domain-Policies: none`. The CSP MUST be switchable between report-only and enforced via runtime configuration without redeploy. Individual routes MAY opt out of CSP for documented reasons via a plug option.

The microphone allowance MUST apply site-wide, not only to camera pages: a browser keeps the policy of the first document it loaded, and LiveView navigation does not load a new one, so a camera page reached from another page would otherwise be denied. The header grants no access by itself; the browser still asks the person before a page can use the microphone.

In both modes, the plug MUST send `X-Frame-Options: SAMEORIGIN` even on responses without a CSP. On responses with a CSP, the browser MUST receive an enforced policy covering `frame-ancestors`, `base-uri` and `object-src`.

#### Scenario: Report-only mode enforces three directives
- **WHEN** a route supplies a CSP in report-only mode
- **THEN** the response includes the full policy with its configured `report-uri` in `content-security-policy-report-only`, which reports violations without blocking anything
- **AND** a separate `content-security-policy` header enforces only `frame-ancestors 'self'; base-uri 'self'; object-src 'none'`

#### Scenario: Report-only mode blocks cross-origin framing
- **WHEN** another origin tries to frame a page served with a CSP in report-only mode
- **THEN** the browser refuses to display the page in the frame

#### Scenario: Enforce mode blocks violating content
- **WHEN** CSP is flipped to enforce via runtime config
- **THEN** the browser enforces the full policy in a single `content-security-policy` header
- **AND** the plug adds only missing directives from the three enforced in report-only mode, matching names case-insensitively and preserving existing values such as `frame-ancestors 'none'`

#### Scenario: CSP violation reports land in the security event stream
- **WHEN** a browser posts a CSP violation report to `/api/security/csp-report`
- **THEN** a `SecurityEvent` of kind `:csp_violation` is recorded with the violation details

#### Scenario: HTTPS gets HSTS, plain HTTP does not
- **WHEN** the request scheme is `https`
- **THEN** the response includes a `strict-transport-security` header with `max-age` ≥ 6 months
- **AND WHEN** the request scheme is `http`
- **THEN** no `strict-transport-security` header is set (to avoid pinning before TLS is in place)

#### Scenario: Microphone is limited to ServiceRadar's own origin
- **WHEN** any page is served with the default policy
- **THEN** its `permissions-policy` header contains `microphone=(self)` and names no other origin for the microphone
- **AND** it contains `camera=()`, `geolocation=()` and `payment=()`

#### Scenario: Camera page reached by LiveView navigation
- **GIVEN** a user whose first page was not a camera page
- **WHEN** they navigate to a camera without a full page load and press talk for the first time
- **THEN** the policy does not block the request
- **AND** the browser asks them for microphone permission
