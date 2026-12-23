## 1. Limiter
- [x] 1.1 Take places in several limits at once, or in none, and return them
- [x] 1.2 New named buckets; remove the four that nothing uses
- [x] 1.3 Drop entries when the window of their bucket is over

## 2. Sign-in
- [x] 2.1 Password limits shared by both web forms and the OAuth password grant
- [x] 2.2 Limits per login attempt and per address for single sign-on callbacks
- [x] 2.3 Limits for `/oauth/authorize`, refresh, code exchange, revocation and
      back-channel logout
- [x] 2.4 `/auth/local` shows its waiting message for the address limit only, and never
      to a browser that sends the known-browser cookie
- [x] 2.5 Bound the password length, the body size and requests to a provider that is down
- [x] 2.6 Refuse the password grant to pages of other sites; count IPv6 by /64 network

## 3. Lockout
- [x] 3.1 Read the account from the web forms and show the message
- [x] 3.2 One key for every spelling of an account, long names included
- [x] 3.3 Several open lockouts still lock
- [x] 3.4 Count failures at once, before their events are stored
- [x] 3.5 Let known browsers through a lockout and a full address limit, with their own
      limit on wrong passwords
- [x] 3.6 Count only failures after the last unlock
- [x] 3.7 Keep attempts of the same second apart when a node joins

## 4. Checks
- [x] 4.1 Tests without a database for the limiter, the pipelines, `/auth/local`
      and the known-browser cookie
- [ ] 4.2 Database tests for the lockout, known browsers and the OAuth token endpoints pass in CI
- [x] 4.3 API reference and hardening guide
