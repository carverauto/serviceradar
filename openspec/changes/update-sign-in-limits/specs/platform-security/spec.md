## ADDED Requirements

### Requirement: Password sign-in limits

Every way to sign in with a password (`POST /auth/sign-in`, `POST /auth/local/sign-in` and the OAuth password grant) SHALL share two limits: 5 failures a minute for one account from one address, and 100 failures a minute from one address over all accounts. An attempt MUST count before its password is checked. A right password MUST return the attempt's place for the address and clear the account's count at that address. The account MUST be normalised as sign-in normalises it and MUST enter limiter state and rate-limit events only as a digest. An account that does not exist MUST behave like one that does in answer, limit and work, whatever the length of the password. An attempt whose password could not be checked, because the check itself failed, MUST return its places. An IPv6 address SHALL count as its /64 network in every limit of an address. The limits are exact on one node; requests at the same moment on several nodes MAY fill a limit once on each.

#### Scenario: Colleagues behind one address do not block each other
- **WHEN** more than 100 people at one address sign in within a minute with right passwords, one after another
- **THEN** none of them is refused

#### Scenario: Guessing one account is limited
- **WHEN** a sixth attempt follows five failures for one account from one address within a minute, on any of the three routes and in any upper or lower case
- **THEN** it is refused before the password is checked
- **AND** a colleague at the same address can still sign in

#### Scenario: Guessing over many accounts is limited
- **WHEN** 100 attempts from one address have failed within a minute
- **THEN** the next attempt from that address is refused, whatever the account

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

Failures SHALL count towards the lockout when they happen, whether or not their events are stored. An account with an open `AuthLockout` SHALL be refused on both web sign-in forms and on the OAuth password grant, in every spelling that sign-in accepts for it, and also when more than one lockout is open. A lockout that opens while a password is being checked MUST refuse that sign-in with the answer of a wrong password.

#### Scenario: Locked account on the web forms
- **WHEN** a locked account signs in with its right password on `POST /auth/sign-in` or `POST /auth/local/sign-in`, in upper case or with surrounding space
- **THEN** nobody is signed in and the form shows that the account is locked

#### Scenario: Events are not stored
- **WHEN** 20 sign-ins of one account fail within an hour while no event can be stored yet
- **THEN** the twentieth locks the account

#### Scenario: Two lockouts opened at the same moment
- **WHEN** two failures at the same moment each opened a lockout for one account
- **THEN** the account is locked

## MODIFIED Requirements

### Requirement: Pipeline-attached rate-limiting on auth surfaces

Every authenticated-credential surface in web-ng MUST count inbound
requests in the shared `ServiceRadar.Security.RateLimiter`. A route
that serves one kind of credential MUST do so in a named pipeline in
`router.ex`:

- `:rate_limit_auth_local` — `POST /auth/sign-in`, `POST /auth/local/sign-in`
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
  short-circuited at the pipeline boundary
