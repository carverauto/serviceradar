## ADDED Requirements

### Requirement: Password sign-in limits

Every way to sign in with a password (`POST /auth/sign-in`, `POST /auth/local/sign-in` and the OAuth password grant) SHALL share two limits: 5 failures a minute for one account from one address, and 30 failures a minute from one address over all accounts. Neither limit applies to a known browser, and its wrong passwords MUST NOT count for either (see "Known browsers"). An attempt MUST count before its password is checked. A right password MUST return the attempt's place for the address and clear the account's count at that address. The account MUST be normalised as sign-in normalises it and MUST enter limiter state and rate-limit events only as a digest. An account that does not exist MUST behave like one that does in answer, limit and work, whatever the length of the password. An attempt whose password could not be checked, because the check itself failed, MUST return its places. An IPv6 address SHALL count as its /64 network in every limit of an address. The limits are exact on one node; requests at the same moment on several nodes MAY fill a limit once on each. A node that joins MUST NOT free places: attempts in the same second still count one by one.

#### Scenario: Colleagues behind one address do not block each other
- **WHEN** more than 100 people at one address sign in within a minute with right passwords, one after another
- **THEN** none of them is refused

#### Scenario: Guessing one account is limited
- **WHEN** a sixth attempt follows five failures for one account from one address within a minute, on any of the three routes and in any upper or lower case
- **THEN** it is refused before the password is checked
- **AND** a colleague at the same address can still sign in

#### Scenario: Guessing over many accounts is limited
- **WHEN** 30 attempts from one address have failed within a minute
- **THEN** the next attempt from that address is refused, whatever the account, also with the right password and also on the OAuth password grant
- **AND** only a known browser with an attempt left can still sign in from there with a password

#### Scenario: Attempts at the same moment
- **WHEN** more attempts than a limit allows arrive before any password has been checked
- **THEN** only as many as the limit allows are checked on each node

#### Scenario: The database fails during a sign-in
- **WHEN** the database fails before a password was compared
- **THEN** the attempt uses up nothing

#### Scenario: Page of another site
- **WHEN** a browser sends the OAuth password grant with the `Origin` of another site
- **THEN** the request is refused, counts nowhere and records no failed login

### Requirement: Single sign-on callback limits

The system SHALL allow 5 callbacks a minute for one login attempt, named by the digest of its state, and 100 callbacks a minute from one address that sign nobody in. Both MUST be checked before the server asks the identity provider. A callback that signs somebody in MUST use up nothing of the address limit.

#### Scenario: Successful sign-ins do not add up
- **WHEN** more than 100 people at one address sign in through the identity provider within a minute, one after another
- **THEN** none of them is refused

#### Scenario: Endless new login attempts
- **WHEN** 100 callbacks from one address have signed nobody in within a minute
- **THEN** the next callback is refused and the identity provider is not asked

### Requirement: OAuth endpoint limits

The system SHALL limit `/oauth/authorize` to 60 requests a minute for one user at one address, and to 600 for one address when nobody is signed in. Refreshes SHALL be limited to 30 a minute for one grant, revocations to 30 for one grant and apart from its refreshes, and code exchanges to 10 for one code. Requests whose token or code the server does not know, and invalid back-channel logout tokens, SHALL share 600 a minute for one address. A full address limit MUST NOT refuse a known grant, a known code or a valid logout token. Finding the grant MUST NOT change the checks of the refresh itself. While the identity provider does not answer, requests that need its metadata or keys MUST NOT each ask it: after a failure one request in 5 seconds asks and the others fail at once.

#### Scenario: One device does not block another
- **WHEN** one device has used up its 30 refreshes
- **THEN** its next refresh receives HTTP 429 with `error: "slow_down"` and `retry-after`
- **AND** another device at the same address can refresh
- **AND** the first device can still revoke its grant

#### Scenario: Many people sign out together
- **WHEN** the identity provider sends more than 600 valid logout tokens within a minute from its one address
- **THEN** none of them is refused

#### Scenario: Bad logout tokens while the provider is down
- **WHEN** many bad logout tokens arrive after the provider has failed to answer
- **THEN** at most one of them in 5 seconds starts a request to the provider

### Requirement: Account lockout covers every password route

Failures SHALL count towards the lockout when they happen, whether or not their events are stored. An account with an open `AuthLockout` SHALL be refused on both web sign-in forms and on the OAuth password grant, in every spelling that sign-in accepts for it, and also when more than one lockout is open. The only exception is a known browser on a web form (see "Known browsers"). After an administrator unlocks an account, failures from before the unlock MUST NOT count towards a new lockout. A lockout that opens while a password is being checked MUST refuse that sign-in with the answer of a wrong password.

#### Scenario: Locked account on the web forms
- **WHEN** a locked account signs in with its right password on `POST /auth/sign-in` or `POST /auth/local/sign-in`, in upper case or with surrounding space
- **THEN** nobody is signed in and the form shows that the account is locked

#### Scenario: Events are not stored
- **WHEN** 20 sign-ins of one account fail within an hour while no event can be stored yet
- **THEN** the twentieth locks the account

#### Scenario: Two lockouts opened at the same moment
- **WHEN** two failures at the same moment each opened a lockout for one account
- **THEN** the account is locked

#### Scenario: One more failure after an unlock
- **WHEN** 20 failures locked an account, an administrator unlocks it, and another sign-in fails
- **THEN** the account stays unlocked

### Requirement: Known browsers

A successful password sign-in on a web form SHALL give the browser a cookie that makes it known for that account. Setting the account's password from a reset link SHALL give one too. Nothing else may give one: not single sign-on, not the OAuth password grant. The cookie MUST be encrypted and authenticated with the endpoint's secret, MUST be `HttpOnly` and `SameSite=Lax`, MUST be `Secure` when the session cookie is, and MUST NOT show an account in its name or value. It MUST hold for one account, one random browser id and the account's present password, and end 90 days after the last sign-in to that account. One browser SHALL be known for at most the 5 accounts it signed in to last. A cookie that is missing, unreadable, too old, for another account or from before the last password change MUST have the same effect as none and MUST NOT cause an error. The account MUST be read only for a cookie that names it. A form that carries no password MUST be treated as one of an unknown browser, so that its answer shows nobody whether an old cookie still holds.

A lockout MUST NOT stop a known browser on `POST /auth/sign-in` and `POST /auth/local/sign-in`; every other rule of signing in still applies. A known browser SHALL have 10 wrong passwords an hour, counted by its browser id before the password is checked, in place of the limit for account and address and the limit of the address. A lockout added by hand has the same exception. Its wrong passwords MUST NOT count towards the lockout, and each MUST be recorded as a security event. With no attempt left, the browser MUST be treated as unknown until the hour is over, also after a successful sign-in.

While the limit of an address is full, `/auth/local` SHALL show a waiting message in place of its form, except to a browser that sends the cookie. The page MUST decide this from the presence of the cookie alone, so that it shows nobody whether an account exists or whether the cookie still holds.

#### Scenario: A stranger locks an account
- **WHEN** a stranger has locked an account, and its owner signs in with the right password from a browser that signed in to it before
- **THEN** the owner is signed in
- **AND** every other browser still receives the answer for a locked account

#### Scenario: Reset while the account is locked
- **WHEN** an account is locked and its owner sets a new password from a reset link
- **THEN** that browser can sign in with the new password
- **AND** every other browser still receives the answer for a locked account

#### Scenario: Cookies are deleted
- **WHEN** a browser deletes the cookie
- **THEN** it is unknown: the lockout and both limits on failed passwords apply to it, and its wrong passwords count towards the lockout

#### Scenario: Guessing from a known browser
- **WHEN** a known browser has sent 10 wrong passwords within an hour while the account is locked
- **THEN** its next attempt is refused as locked, even with the right password

#### Scenario: Others at the same address
- **WHEN** others at the same address have used up the 5 failures of the account or the 30 of the address
- **THEN** a known browser can still sign in

#### Scenario: No attempt left at a full address
- **WHEN** a known browser has sent 10 wrong passwords within an hour and the limit of its address is full
- **THEN** its next attempt is refused, even with the right password

#### Scenario: Waiting message
- **WHEN** the limit of an address is full and a browser there opens `/auth/local`
- **THEN** it sees the waiting message without a form
- **AND** a browser that sends the cookie sees the form, also when the cookie is damaged or too old

#### Scenario: Somebody who knew an old password
- **WHEN** the password of an account is set again, even to the same value
- **THEN** cookies from before no longer make any browser known

## MODIFIED Requirements

### Requirement: Pipeline-attached rate-limiting on auth surfaces

Every authenticated-credential surface in web-ng MUST count inbound
requests in the shared `ServiceRadar.Security.RateLimiter`. A route
that serves one kind of credential MUST do so in a named pipeline in
`router.ex`:

- `:rate_limit_auth_local` — `POST /auth/sign-in`, `POST /auth/local/sign-in`;
  `KnownBrowser` runs first in it
- `:rate_limit_password_reset` — password reset request + reset routes
- `:rate_limit_auth_oidc` — `GET /auth/oidc/callback`

The OAuth endpoints MUST do so in the controller through the
`RateLimit` plug's `take/2` or the limiter itself, because only the
request's parameters say which grant, code or account it counts for.

The CLI device-auth endpoints (`/api/v1/cli/auth/*`) are
**excluded** from this requirement because their existing 429 JSON
shape is consumed by CLI clients that parse the legacy
`{code, error, message}` format. Aligning that shape is a
separate change.

#### Scenario: One check per request
- **WHEN** a route has a named rate-limit pipeline
- **THEN** its controller does not count the request a second time

#### Scenario: LockoutCheck is wired onto password-credential pipelines
- **WHEN** a web form accepts a password
- **THEN** its pipeline includes `LockoutCheck` with the
  `actor_id_param` path the form sends, so locked actors are
  short-circuited at the pipeline boundary, unless the browser is known

### Requirement: Auth lockout with progressive backoff

The system SHALL provide brute-force lockout on top of the rate limiter. Per-IP buckets that hit their limit MUST escalate through a progressive backoff schedule of `[1m, 5m, 30m, 24h]` before resetting after an hour of inactivity. When failed-login events for a single actor exceed a configured threshold (default 20) within a 1-hour window, the system MUST create a `ServiceRadar.Security.AuthLockout` row that short-circuits subsequent auth attempts for that actor, except those of a known browser on a web sign-in form (see "Known browsers"). Unlock MUST require the `:security_admin` capability and MUST emit a `SecurityEvent` of kind `:lockout_cleared`.

#### Scenario: Repeated denials escalate the backoff window
- **WHEN** a key is denied successively without recovery
- **THEN** the denial window grows along the schedule until the maximum is reached

#### Scenario: Cross-IP failed logins lock the actor
- **WHEN** failed-login events for an actor exceed the configured threshold within 1 hour across any combination of source IPs
- **THEN** an `AuthLockout` row is created and subsequent auth attempts for that actor are short-circuited with a generic message, except those of a known browser on a web sign-in form

#### Scenario: Unlock requires admin capability
- **WHEN** a user without `:security_admin` attempts to clear a lockout
- **THEN** the action is denied and a `SecurityEvent` of kind `:policy_denied` is recorded
- **AND WHEN** a user with `:security_admin` clears the lockout
- **THEN** the row is updated, a `SecurityEvent` of kind `:lockout_cleared` is recorded, and the actor can authenticate again

### Requirement: Plug pipeline ordering

The web-ng router and endpoint pipelines SHALL apply security plugs in the following order so that subject attribution and short-circuiting work correctly: `accepts` → `fetch_session` (browser) → `protect_from_forgery` (browser) → `SecurityHeaders` → `KnownBrowser` (web password sign-in forms) → `RateLimit` → `LockoutCheck` (where credential paths exist) → route-specific plugs (`UploadGuard`). New web routes that accept user-supplied payloads MUST opt into a named rate-limit bucket; routes that accept binary uploads MUST opt into `UploadGuard`; routes that accept credentials MUST opt into the `LockoutCheck` plug with an appropriate `:actor_id_param` or `:actor_id_assign`.

#### Scenario: SecurityHeaders runs before any controller writes a response
- **WHEN** a controller writes a response on any pipeline that includes SecurityHeaders
- **THEN** the response carries the configured security headers

#### Scenario: RateLimit halts before controller work
- **WHEN** RateLimit denies a request
- **THEN** the controller body does not execute and no downstream Ash actions are invoked

#### Scenario: LockoutCheck halts before the credential check runs
- **WHEN** a request hits a credential route, the actor is currently locked, `LockoutCheck` is wired into the pipeline, and the request does not come from a known browser on a web sign-in form
- **THEN** the controller does not see the request and the response is the configured locked-account message (HTTP 423 JSON or 303 HTML redirect, depending on Accept)

#### Scenario: KnownBrowser runs before the checks it affects
- **WHEN** a known browser with an attempt left posts a web sign-in form for a locked account
- **THEN** `RateLimit` and `LockoutCheck` let the request through and the controller checks the password
