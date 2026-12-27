## 1. Implementation
- [x] 1.1 Apply the stored-credential permission rule to controller create and update
- [x] 1.2 Check that a reference that is set or changed points to an AWX credential
- [x] 1.3 Save controllers from `/settings/ansible` as the signed-in user
- [x] 1.4 Keep the sync and deprecated references equal on atomic updates
- [x] 1.5 Treat clearing the sync reference as a credential change when the deprecated reference differs
- [x] 1.6 Skip the AWX check for the credential already in use for sync

## 2. Tests
- [x] 2.1 Core database tests for the permission, the two sync references, and the AWX check
- [x] 2.2 Page tests for creating and renaming controllers with and without the permission
- [ ] 2.3 Core and web-ng database lanes pass in CI

## 3. Documentation
- [x] 3.1 Update the credentials, Ansible, and provisioning API pages
