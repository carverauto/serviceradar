# Change: Limit sign-ins per account, login attempt and device

## Why

Several hundred people can sit behind one office address. Today they share one
number of sign-ins for that address: 5 password sign-ins a minute, successful
ones included, 30 single sign-on callbacks, 30 `/oauth/authorize` requests, and
30 code exchanges, refreshes, revocations and back-channel logouts together. So
they block each other.

The account lockout must carry more weight once an address gets more attempts,
and it has gaps: the web forms never reach it, because it reads another
parameter name; it treats two spellings of one account as two accounts; and two
lockouts opened at the same moment cancel each other.

A lockout that works also gives a stranger a way to keep somebody out: 20 wrong
passwords for a known email address are enough, also for the emergency
administrator.

## What Changes

- Passwords: at most 5 failures a minute for one account from one address and
  30 for one address over all accounts, shared by both web forms and the OAuth
  password grant. A success uses up nothing. A known browser (below) counts for
  neither.
- Single sign-on callbacks: 5 a minute for one login attempt, and 100 a minute
  for one address that sign nobody in.
- `/oauth/authorize`: 60 a minute per user and address, 600 per address when not
  signed in.
- Refresh and revocation: 30 a minute each per grant. Code exchange: 10 a minute
  per code. Requests that name nothing known share 600 a minute per address.
  Valid back-channel logouts are not limited.
- The limiter can take a place before a slow check and return it on success, so
  requests sent at the same moment cannot pass a limit together.
- The account lockout works on both web forms, for every spelling of the
  account, and with several open lockouts. Failures count for it at once, not
  only when their events are stored.
- A browser that signed in to an account with its password on a web form is known
  for 90 days, by an encrypted cookie (the device cookies OWASP describes).
  Neither a lockout nor a full limit of its address stops it. It has its own limit
  of 10 wrong passwords an hour, and these count towards nothing else. With none
  left it is a stranger until the hour is over. Setting a password ends all
  earlier cookies of the account. A browser that deletes the cookie is a stranger
  again and gains nothing.
- While the limit of an address is full, a new browser and the OAuth password
  grant are refused there, also with the right password. Behind a proxy that hides
  client addresses this is everybody but known browsers, so such a deployment must
  let web-ng read the real address. Docker Compose can now pass the two settings.
- A client behind a trusted proxy can no longer count as the proxy by sending a
  forwarding header that is too long.
- After an administrator unlocks an account, only later failures count.
- An account without a password costs a sign-in the same work as any other, and
  a long password costs no more than a short one. Sign-in and `/oauth` bodies are
  limited to 64 KiB.
- The OAuth password grant refuses pages of other sites, which could otherwise
  use up the limits of their visitors' address.
- An IPv6 address counts as its /64 network.
- A provider that does not answer is asked at most once in 5 seconds.
- The limiter drops an entry when the window of its bucket is over, not after a
  day.
- Buckets `auth_local`, `auth_oidc_callback`, `oauth_password_grant` and
  `oauth_authorization_code` go away. **BREAKING** only for a deployment that
  overrides one of them in its configuration.

Not changed: password reset, client credentials, CLI device codes, the lockout
threshold, the lockout on the OAuth password grant, and what clients receive when they are refused.

## Impact

- Affected specs: `platform-security`
- Affected code: `ServiceRadar.Security.RateLimiter`, `Lockouts`, `AuthLockout`;
  `PasswordHash`; web-ng `RateLimit`, `LockoutCheck` and `SafeParsers` plugs,
  sign-in and OAuth controllers, the new `KnownBrowser`, `OIDCClient`, `/auth/local`;
  `Palisade.ClientIP`, whose requirement `extend-palisade-web-plugs` adds
- `remove-saml-authentication` also modifies "Pipeline-attached rate-limiting on
  auth surfaces". This change builds on its text, without SAML. Archive that
  change first.
