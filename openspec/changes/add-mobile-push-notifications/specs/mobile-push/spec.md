## ADDED Requirements

### Requirement: Mobile push is a notification channel
The system SHALL provide a mobile push channel type in the notification platform whose recipients are users and role profiles, subject to the same routing, escalation, suppression, test-send and delivery-log behaviour as other channels.

#### Scenario: Alert routed to phones
- **GIVEN** a route to a mobile push channel naming a role profile
- **WHEN** a matching alert fires
- **THEN** each registered phone of each recipient receives one notification
- **AND** the delivery log shows the outcome per phone

#### Scenario: Recipient without a phone
- **WHEN** a recipient has no registered phone
- **THEN** the delivery log says so

### Requirement: Only authorized recipients receive an alert
The system SHALL check at dispatch that each recipient is active and may view the alert, and MUST NOT send to those who may not.

#### Scenario: Access removed
- **GIVEN** a recipient whose access was removed after they registered a phone
- **WHEN** an alert fires
- **THEN** their phone receives nothing

### Requirement: Push content is end-to-end encrypted
The installation SHALL encrypt notification content with a key known only to that installation and that phone, so the relay, Apple and Google cannot read it.
The payload MUST NOT contain credentials or signed action links.

#### Scenario: Relay inspection
- **WHEN** a message passes through the relay
- **THEN** the relay handles ciphertext and a handle, and stores no content

#### Scenario: Content cannot be decrypted
- **WHEN** the phone cannot decrypt a message
- **THEN** it shows a generic notification that opens the app

### Requirement: Mobile push deliveries carry no action tokens
A provider SHALL state whether its messages can carry action links, and the mobile push provider SHALL state that they cannot.
For such a provider the system MUST NOT create, store, send or offer to the message template any action link or action token, whatever its provider type is.

#### Scenario: Push delivery leaves no token
- **WHEN** an alert is delivered through a mobile push channel
- **THEN** no row is added to `notification_action_tokens` for that delivery
- **AND** the message template receives no action links

### Requirement: The relay accepts only enrolled senders
The push relay SHALL deliver a message only when it carries the send secret issued for that handle, SHALL register handles only for attested app builds, and SHALL rate-limit senders.
It MUST NOT require or record the identity of the installation's operator or the phone's user.

#### Scenario: Unknown sender
- **WHEN** a request names a valid handle with a wrong secret
- **THEN** the relay refuses it and sends nothing

### Requirement: Registration follows the mobile session
The system SHALL bind a phone's registration to its mobile grant and SHALL delete it when the grant is revoked, the user is deactivated or the platform reports the token invalid.

#### Scenario: Lost phone
- **WHEN** a user revokes a lost phone
- **THEN** that phone receives no further notifications

#### Scenario: Session about to expire
- **WHEN** a session nears its limit
- **THEN** the app tells the user that notifications will stop unless they sign in again

### Requirement: Users can act from a notification
The app SHALL open the alert on the installation that sent it and SHALL offer acknowledge and snooze to permitted users after device authentication, acting through `POST /api/mobile/v1/alerts/:id/{acknowledge,snooze}` with the user's session.

#### Scenario: Notification from another installation
- **GIVEN** two saved installations with the first active
- **WHEN** the user opens a notification from the second
- **THEN** the app switches to the second and shows that alert

#### Scenario: Action fails
- **WHEN** acknowledging from the notification does not reach the server
- **THEN** the app notifies the user that the alert is still unacknowledged

### Requirement: Push is optional
An administrator SHALL be able to enable or disable mobile push and set the relay address, stored in the database, and the system MUST NOT contact the relay while push is disabled.
Push SHALL be disabled by default on self-hosted installations.

#### Scenario: New self-hosted installation
- **WHEN** a self-hosted installation is set up and no administrator has enabled push
- **THEN** push is off and the relay is not contacted

#### Scenario: Air-gapped installation
- **GIVEN** push is disabled
- **WHEN** alerts fire
- **THEN** no connection to the relay is attempted and the app says push is off for this installation
