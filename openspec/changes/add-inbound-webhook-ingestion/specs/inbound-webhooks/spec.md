## ADDED Requirements

### Requirement: Authorized webhook administration
The system SHALL expose endpoint setup, editing, disablement, rotation, deletion and sanitized delivery history at /settings/integrations/webhooks with authorization enforced in navigation, routes, LiveView actions, management APIs and Ash policies.

#### Scenario: Read-only operator
- **GIVEN** an operator with settings.webhooks.view only
- **WHEN** they inspect configuration and try to change it or fetch delivery history directly
- **THEN** they see redacted configuration and health, and both privileged operations are denied
- **AND** mutations require settings.webhooks.manage and history requires settings.webhooks.deliveries.view

#### Scenario: Configure GitHub
- **WHEN** an authorized operator chooses GitHub and a receiver, binds an authorized credential, sets repository and organization scope, subscriptions, source CIDRs, body size and rate limits and enables the endpoint
- **THEN** setup displays the HTTPS URL, JSON configuration instructions and verified ping status
- **AND** administration emits redacted audit records with actor, endpoint, action and result
- **AND** credential creation or rotation requires settings.credentials.manage independently of endpoint management

### Requirement: Verified GitHub ingress
The receiver SHALL require HTTPS and a valid X-Hub-Signature-256 HMAC over the exact request bytes before processing GitHub JSON, compare in constant time and enforce the endpoint's configured restrictions.

#### Scenario: Deny unauthorized or oversized input
- **WHEN** the endpoint is disabled, verification fails, the signed repository is outside scope, the source is disallowed or a request exceeds configured limits
- **THEN** the receiver rejects the request without publishing an event or recording a successful ping
- **AND** neither a known URL nor an authenticated browser session bypasses verification

#### Scenario: Rotate a credential
- **WHEN** an operator replaces a signing credential with a bounded overlap
- **THEN** only the new key verifies after expiry
- **AND** all active bindings appear in unified credential usage with navigation to the endpoint and prevent deletion via restrictive foreign keys and guarded deletion
- **AND** keys remain encrypted in platform.network_credential_secrets with no endpoint-local secret copy

#### Scenario: Ping and filtering
- **WHEN** a verified in-scope ping or unsubscribed event arrives
- **THEN** the receiver returns success with a distinct ping or filtered disposition and emits no operational event

### Requirement: Durable delivery and observable GitHub events
The system SHALL route subscribed GitHub events through JetStream and EventWriter with stable endpoint-scoped delivery identity and expose normalized fields in Events, SRQL and stateful event evaluation.

#### Scenario: Central publication fails or times out
- **WHEN** web-ng cannot confirm publication within the GitHub response budget
- **THEN** it returns 503, shows a sanitized failure with redelivery guidance and leaves the delivery retryable

#### Scenario: Redelivery after success
- **WHEN** the same endpoint receives the same verified delivery ID twice within 24 hours including concurrent requests
- **THEN** central acceptance requires a JetStream acknowledgement and only one logical event and one rule evaluation result per rule survive
- **AND** the same delivery ID on another endpoint is independent

#### Scenario: Investigate a deployment
- **WHEN** an authorized operator follows a persisted deployment_status delivery into Events
- **THEN** they can filter by provider, repository, endpoint, event type and outcome and see environment and revision when supplied
- **AND** EventWriter stores telemetry only in StarRocks when enabled and otherwise only in CNPG
- **AND** diagnostics expose time, delivery ID, result and status without raw payloads, authentication headers or secrets
