## 1. Access rule

- [ ] 1.1 Make the authored dashboard and panel grant checks ignore grants while the dashboard is private.
- [ ] 1.2 Require ownership, or the edit and view-all permissions together, to change a private dashboard or its panels.
- [ ] 1.3 Require the delete permission plus ownership or view-all to archive or delete a private dashboard.
- [ ] 1.4 Make the homepage audience warning agree with the rule.

## 2. Grant writers

- [ ] 2.1 Share a private authored dashboard in the transaction that adds a user grant, and audit it.
- [ ] 2.2 Share a private authored dashboard in the transaction that adds a group grant, from the policy editor and from the dashboard.

## 3. Upgrade

- [ ] 3.1 Migrate private dashboards that have a grant to shared, with a history row for each.

## 4. Interface

- [ ] 4.1 Add the visibility control and its warning to the dashboard's Sharing settings.
- [x] 4.2 Say in the policy editor when a grant has no effect.

## 5. Documentation and verification

- [x] 5.1 Update the RBAC and self-authored dashboard guides.
- [ ] 5.2 Pass the database-backed tests in CI.
