## ADDED Requirements

### Requirement: Server-Side Local-Login Enforcement

The system SHALL decide whether a successfully password-authenticated user may
complete a local (password) login on the **server**, at the credential acceptance
point, based on the authentication mode, a per-account flag, and an infra
break-glass switch. The decision MUST NOT depend on UI rendering.

The decision function `local_login_allowed?(user, settings)` MUST evaluate, in order:

1. If the break-glass env switch is active, allow.
2. Otherwise, if the account has no password hash, deny.
3. Otherwise, if the resolved auth mode is `password_only`, allow.
4. Otherwise, if the account's `local_login_enabled` flag is true, allow.
5. Otherwise, deny.

The bcrypt password verification MUST run **before** the policy decision so timing is
uniform and the deny path is not an account-enumeration oracle.

#### Scenario: SSO mode denies a regular account with a password
- **GIVEN** auth mode is `active_sso`
- **AND** a user with a valid password and `local_login_enabled = false`
- **WHEN** the user POSTs valid credentials to `/auth/sign-in` or `/auth/local/sign-in`
- **THEN** the server SHALL reject the local login
- **AND** show the message of a wrong password, which also names SSO as the way in for an
  organization that uses it, and redirect back to the form that was used, never on to
  `/auth/oidc` or the identity provider, because a form submission's redirect chain must
  stay on this site under `form-action 'self'`
- **AND** SHALL NOT create a session

#### Scenario: SSO mode allows an opted-in account
- **GIVEN** auth mode is `active_sso`
- **AND** a user with a valid password and `local_login_enabled = true`
- **WHEN** the user POSTs valid credentials
- **THEN** the server SHALL accept the local login and create a session

#### Scenario: Password-only mode is unchanged
- **GIVEN** auth mode is `password_only`
- **WHEN** any user with a valid password POSTs valid credentials
- **THEN** the server SHALL accept the local login and create a session

#### Scenario: Uniform timing on deny
- **WHEN** a local login is denied by policy
- **THEN** the bcrypt verification SHALL already have executed
- **AND** the response SHALL NOT reveal whether the email exists or the password matched

### Requirement: One Local-Login Rule For Every Password

Every path that turns a password into a session or a token SHALL ask
`local_login_allowed?(user, settings)` after the password was verified: both web
sign-in forms and the OAuth password grant. On each of them a refusal SHALL have the
answer, the limits, the record and the count towards an account lockout of a wrong
password. The recorded event SHALL name the refusal as its reason, for administrators.

The server SHALL give out a session or a token only if the password that was verified is
still the account's password once the session or token exists. A password grant SHALL be
recorded as a sign-in, as on the web forms.

A browser session made with a password SHALL NOT approve an app, MCP or CLI authorization,
nor create an OAuth client or give one a new secret, unless the rule permits the account at
that moment.

#### Scenario: Password grant for an account that needs SSO
- **GIVEN** auth mode is `active_sso`
- **AND** a user with a valid password and `local_login_enabled = false`
- **WHEN** the valid credentials are sent to `POST /oauth/token` with `grant_type=password`
- **THEN** the server SHALL answer `401 invalid_grant` with the body of a wrong password
- **AND** SHALL issue no token

#### Scenario: Refusals and the lockout
- **GIVEN** an account that needs SSO
- **WHEN** valid credentials are refused as often as wrong passwords lock an account
- **THEN** the next attempt SHALL get the answer of a locked account

#### Scenario: CLI approval from a password session
- **GIVEN** a browser session made with a password
- **WHEN** the account needs SSO and the person approves a CLI session
- **THEN** the server SHALL store no approval and issue no token

#### Scenario: OAuth client from a password session
- **GIVEN** a browser session made with a password
- **WHEN** the account needs SSO and the person creates an OAuth client
- **THEN** the server SHALL store no client and show no secret

### Requirement: A Password Session Ends With Its Permission

The web application SHALL ask the local-login rule on every request, page and channel of a
browser session made with a password, and for every token from the OAuth password grant. A
refusal SHALL end the session or refuse the token. When the settings cannot be read, the
session or token SHALL stay good until it runs out.

When an administrator takes local login from an account, or the installation starts to
require SSO, the open pages, channels and streams of the accounts concerned SHALL be asked
again. Those from a sign-in that the rule refuses SHALL be closed. Those from an SSO or
gateway sign-in, or opened with an API key, SHALL go on.

#### Scenario: Session of an account that needs SSO
- **GIVEN** a browser session made with a password whose token is still valid
- **WHEN** the account needs SSO and the browser sends a request
- **THEN** the server SHALL treat it as signed out

#### Scenario: Open pages when SSO becomes required
- **GIVEN** an open page and an open console from a password session
- **WHEN** an administrator changes the mode from `password_only` to `active_sso`
- **THEN** the server SHALL close both unless the account has `local_login_enabled = true`

#### Scenario: Open console of an SSO session
- **GIVEN** an open console from an SSO session
- **WHEN** an administrator takes local login from its account
- **THEN** the console SHALL go on

#### Scenario: Token from the password grant
- **GIVEN** a token from the OAuth password grant
- **WHEN** the account needs SSO
- **THEN** the server SHALL refuse the token

### Requirement: Password Sign-Ins Are Re-Checked At Renewal

The authorization server SHALL ask the local-login rule, with the present settings and
the present account, each time it issues tokens under a grant whose sign-in was made with
a password. The web application SHALL ask it each time it renews a browser session made
with a password. A refusal SHALL end the grant, with the answer `invalid_grant`, or the
session. When the settings cannot be read and the account depends on them, the server
SHALL issue nothing, leave the grant or session and its tokens unchanged, and answer a
client that it is temporarily unavailable.

Grants from SSO and from a gateway proxy SHALL NOT ask this rule. A gateway sign-in SHALL
be stored with a method other than `password`. A grant stored as `password` SHALL count as
one from a password if its account has a password, also when a gateway sign-in opened it
before gateway sign-ins had a method of their own. A password sign-in and an SSO or gateway
sign-in SHALL NOT share a grant: when one follows the other, the earlier grant SHALL end
and the new sign-in SHALL get its own.

#### Scenario: SSO becomes required
- **GIVEN** an app sign-in made with a password
- **WHEN** the account needs SSO and the app refreshes
- **THEN** the grant SHALL end

#### Scenario: A grant made under break-glass
- **GIVEN** an app sign-in made with a password while the break-glass switch was on
- **WHEN** the switch is off and the app refreshes
- **THEN** the grant SHALL end unless the rule permits the account without the switch

#### Scenario: SSO sign-in after a password sign-in
- **GIVEN** an MCP client signed in with a password
- **WHEN** the same user authorizes another MCP client from an SSO session
- **THEN** the refresh tokens of the first client SHALL be refused

#### Scenario: Password sign-in after an SSO or gateway sign-in
- **GIVEN** an MCP client signed in from an SSO or gateway session
- **WHEN** the same user authorizes an MCP client from a password session
- **THEN** the refresh tokens of the first client SHALL be refused

#### Scenario: Web session of an account that needs SSO
- **GIVEN** a browser session made with a password
- **WHEN** the account needs SSO and the session is due for renewal
- **THEN** the session SHALL end

#### Scenario: Gateway sign-in
- **GIVEN** an MCP sign-in approved from a gateway session
- **WHEN** the client refreshes
- **THEN** the server SHALL issue new tokens whether or not the account may use a password

### Requirement: A New Password Ends Earlier Sign-Ins

Setting a password, by the user, by a reset link or by an administrator, SHALL end the
user's web sessions, app and MCP grants and bearer tokens in the transaction that stores
the password. Open streams of the user, such as remote consoles, camera views and
uploads, SHALL be closed, also a camera view whose media does not run through the web
application. A stream SHALL follow the user's sign-ins before it checks its own, so that an
end between its request and its start is not missed. A browser session from before it SHALL approve nothing after it,
and a CLI approval given before it SHALL issue no token after it. A reset link
SHALL work once, and setting a password SHALL invalidate every reset link issued before.
A reset SHALL NOT sign the person in: the sign-in form decides that with the local-login
rule. A reset SHALL be recorded in the account's history with address and browser.

#### Scenario: Reset link used twice
- **WHEN** a reset link has set a password and is submitted again
- **THEN** the server SHALL refuse it and leave the password unchanged

#### Scenario: Approval from an earlier session
- **GIVEN** a browser session issued before a new password was set
- **WHEN** it approves an app, MCP or CLI authorization
- **THEN** the server SHALL store no grant and no approval

#### Scenario: Open console
- **GIVEN** an open remote console of the user
- **WHEN** a new password is set
- **THEN** the server SHALL close it

#### Scenario: Open camera view over WebRTC
- **GIVEN** an open camera view of the user over WebRTC
- **WHEN** a new password is set
- **THEN** the server SHALL end the viewer

#### Scenario: Revocations cannot be read
- **GIVEN** the record of ended sign-ins cannot be read
- **WHEN** a token is presented or a session is due for renewal
- **THEN** the server SHALL refuse the token and issue nothing
- **AND** SHALL keep the session, which works again once the record can be read

#### Scenario: Administrator sets a password
- **WHEN** an administrator sets a user's password
- **THEN** tokens and sessions issued to that user before SHALL be refused

### Requirement: Fail-Closed Auth-Settings Resolution

The system SHALL fail closed when resolving authentication settings for a local-login
decision. If settings cannot be resolved and the break-glass env switch is off, local
login SHALL be denied (treated as SSO-enforced). The system MUST NOT use a
`password_only`-on-error default to accept a local login.

#### Scenario: Settings unavailable denies a regular account
- **GIVEN** the auth settings cannot be resolved (load error)
- **AND** the break-glass env switch is off
- **AND** a user with `local_login_enabled = false`
- **WHEN** the user POSTs valid credentials
- **THEN** the server SHALL deny the local login

#### Scenario: Settings unavailable still allows an opted-in account
- **GIVEN** the auth settings cannot be resolved (load error)
- **AND** the break-glass env switch is off
- **AND** a user with `local_login_enabled = true`
- **WHEN** the user POSTs valid credentials
- **THEN** the server SHALL accept the local login

#### Scenario: No auto-fallback on IdP unreachable
- **GIVEN** auth mode is `active_sso` and the IdP is unreachable
- **WHEN** a regular user with `local_login_enabled = false` POSTs valid credentials
- **THEN** the server SHALL NOT downgrade to accepting the password

### Requirement: Per-Account Local-Login Opt-In

`ServiceRadar.Identity.User` SHALL have a `local_login_enabled` boolean attribute
(non-nullable, default `false`, public). Local-account creation actions (`:create`,
`:register_with_password`) SHALL set it `true`. SSO/JIT provisioning
(`:provision_sso_user`) SHALL leave it `false`. An admin-only action
`:set_local_login` SHALL allow toggling the flag and SHALL be authorized by the
existing auth-management policy.

#### Scenario: Local registration enables local login
- **WHEN** an account is created via `:create` or `:register_with_password`
- **THEN** `local_login_enabled` SHALL be `true`

#### Scenario: SSO provisioning leaves local login disabled
- **WHEN** an account is provisioned via `:provision_sso_user`
- **THEN** `local_login_enabled` SHALL be `false`

#### Scenario: Admin toggles the flag
- **GIVEN** an admin with the auth-management permission
- **WHEN** the admin invokes `:set_local_login` for a user
- **THEN** the user's `local_login_enabled` SHALL be updated
- **AND** a user without the permission SHALL be denied

### Requirement: Infrastructure Break-Glass Local-Login Switch

The system SHALL provide an environment switch
(`SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN`) that permits local login independent of the
database and the IdP. It MUST be checked first by the local-login decision and always
win. It is a **permit**, not a bypass: a valid password is still required. When
active, the system SHALL render the local sign-in form, log a loud WARNING at boot,
and emit an audit event on each break-glass-permitted local login. An optional
`SERVICERADAR_AUTH_DISABLE_SSO` switch SHALL hide the SSO button.

#### Scenario: Break-glass permits local login when settings are broken
- **GIVEN** `SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN` is set
- **AND** the auth settings cannot be resolved
- **WHEN** a user POSTs a valid password
- **THEN** the server SHALL accept the local login without a database settings read

#### Scenario: Break-glass still requires a valid password
- **GIVEN** `SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN` is set
- **WHEN** a user POSTs an invalid password
- **THEN** the server SHALL reject the login

#### Scenario: Break-glass is observable
- **GIVEN** `SERVICERADAR_AUTH_FORCE_LOCAL_LOGIN` is set
- **WHEN** the application boots
- **THEN** a warning SHALL be logged
- **AND** each break-glass-permitted login SHALL emit an audit event

### Requirement: Retire allow_password_fallback as a Gate

The system SHALL NOT read `AuthSettings.allow_password_fallback` for any local-login
gating decision, and the authentication settings UI SHALL NOT expose it as a toggle.
The column SHALL be retained transitionally for the upgrade backfill only.

#### Scenario: Fallback flag no longer gates login
- **GIVEN** `allow_password_fallback` is set to any value
- **WHEN** the local-login decision is made
- **THEN** the decision SHALL depend only on mode, the per-account flag, and the env switch

#### Scenario: Upgrade preserves current behavior
- **GIVEN** an existing deployment is upgraded
- **WHEN** the migration runs
- **THEN** every account with a password hash whose effective fallback was enabled
  SHALL have `local_login_enabled = true`
- **AND** SSO-only accounts (no password hash) SHALL have `local_login_enabled = false`
</content>
