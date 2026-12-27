## MODIFIED Requirements
### Requirement: Ansible controller admin API
The system SHALL expose authenticated JSON endpoints under `/api/admin/ansible-controllers` that list, get, create, update, enable, and disable AWX/AAP controllers, using the same authentication pipeline as `/api/admin/plugin-assignments`.

Create and update SHALL accept `name`, `base_url`, `agent_id`, purpose-specific `*_credential_secret_id` references, and sync intervals. Responses SHALL include secret ids and SHALL NOT include token plaintext. Managing these endpoints SHALL require `ansible.controllers.manage`.

Creating a controller, setting or replacing a token reference, and changing the address, agent, or TLS verification while a token reference stays bound SHALL also require `settings.credentials.manage`. Clearing an execution or callback reference SHALL NOT require that additional permission.

The API SHALL reject a blank or null `sync_credential_secret_id` on create and ignore it on update. Only a direct resource update can clear the sync reference. Such an update SHALL require `settings.credentials.manage` if clearing the reference activates a different credential in the deprecated field.

A token reference that is set or changed SHALL point to an `awx` credential, except that the sync reference or the deprecated reference MAY be set to the credential the controller already uses for sync.

#### Scenario: Operator registers an AWX controller by secret id
- **GIVEN** an authenticated caller with `ansible.controllers.manage` and `settings.credentials.manage`, and an existing `awx` secret
- **WHEN** they POST a controller with `name`, `base_url`, `agent_id`, and `sync_credential_secret_id`
- **THEN** the system SHALL persist the controller
- **AND** the response SHALL include the secret id and SHALL NOT include the token

#### Scenario: Caller without the credential permission cannot choose a token
- **GIVEN** an authenticated caller with `ansible.controllers.manage` and without `settings.credentials.manage`, and an existing `awx` secret
- **WHEN** they POST a controller with `name`, `base_url`, `agent_id`, and `sync_credential_secret_id`
- **THEN** the system SHALL respond with a validation error on `sync_credential_secret_id`
- **AND** SHALL NOT persist the controller
