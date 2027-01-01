## ADDED Requirements

### Requirement: Self-hosted Compose release archive
ServiceRadar SHALL publish a checksummed, versioned archive of the full default Compose stack that runs with prebuilt images and no repository checkout.

#### Scenario: Clean extraction
- **WHEN** an operator extracts the verified archive on a supported host with registry access
- **THEN** Compose resolves all default file inputs within the extraction and pulls released images without building locally
- **AND** the stack initializes its own credentials and reaches a usable web login with a connected agent
- **AND** optional profiles remain disabled by default

#### Scenario: Incomplete package
- **WHEN** a required bootstrap script is absent or a default application image resolves to latest
- **THEN** package validation fails before publication and identifies the missing input or affected service

### Requirement: Platform installation paths
ServiceRadar SHALL provide tested installation instructions for Unraid, Synology DSM and a Linux VM on Proxmox VE, identifying supported versions, architecture, resources, storage and network prerequisites.

#### Scenario: NAS management ports in use
- **WHEN** an Unraid operator selects alternate HTTP and HTTPS ports because the host uses ports 80 and 443
- **THEN** the effective Compose project publishes only the selected ports for Caddy and preserves internal service bindings
- **AND** the operator can log in at the documented address without moving the NAS management service

#### Scenario: Proxmox guest
- **WHEN** an operator follows the Proxmox VE instructions
- **THEN** the stack runs entirely in a Linux VM and remains reachable at its guest address after a guest restart
- **AND** the installation requires no Docker runtime on the hypervisor

### Requirement: Persistent self-hosted upgrades
The package SHALL provide an upgrade and recovery procedure that preserves project identity, operator configuration, database contents and generated credentials.

#### Scenario: Upgrade an existing project
- **WHEN** an operator backs up the installation and deploys the next supported archive
- **THEN** the upgraded project reuses existing volumes and keys, accepts the existing login and retains a previously created record

#### Scenario: Restore after a failed migration
- **WHEN** an upgrade cannot complete after changing the database schema
- **THEN** the documented recovery restores the previous package with its matching backup and verifies login and the saved record

### Requirement: Synology evaluation download
Each stable release SHALL include one default x86_64 ServiceRadar stack SPK for manual installation, its SHA-256 sidecar and its digest in the signed release checksum list.

#### Scenario: Stable release
- **WHEN** a stable release is prepared
- **THEN** the SPK is built from that release's Compose archive with revision 0001, the bundled agent and a DSM-managed HTTPS portal backed by a loopback-only web listener
- **AND** the operator can install the verified download without a source checkout or a local build

#### Scenario: Incomplete package publication
- **WHEN** the stable release draft lacks the required SPK or checksum, or the uploaded package digest differs from the release plan
- **THEN** publication stops before the draft is finalized

#### Scenario: Prerelease
- **WHEN** the release version has a prerelease suffix
- **THEN** no evaluation SPK is built or required for publication

#### Scenario: Explicit prerelease
- **WHEN** a numeric version is explicitly marked as a prerelease
- **THEN** the publisher omits the evaluation SPK and its sidecar
- **AND** a draft retaining either from an earlier attempt cannot be finalized

### Requirement: Native Synology package lifecycle
The Synology distribution SHALL install through DSM Package Center and delegate the Compose project lifecycle to Container Manager.

#### Scenario: Fresh manual installation and start after stop
- **WHEN** an operator installs and starts the default trial SPK on a DSM host with Container Manager, Web Station and no existing ServiceRadar installation
- **THEN** DSM manages one project and provides a browser launch link through its HTTPS portal without SSH, a local port forward or a hand-written proxy rule
- **AND** the web project binds HTTP only to host loopback and exposes no other service by default
- **AND** stopping the package stops the project and starting it again reuses its private persistent data through service-specific bind mounts

#### Scenario: Browser login from the local network
- **WHEN** a user opens ServiceRadar from DSM using a NAS address covered by the certificate
- **THEN** the browser reaches sign-in over HTTPS and can establish a live WebSocket session
- **AND** no installer step requires a terminal, a public DNS record or an Internet-facing listener

#### Scenario: Portal lifecycle
- **WHEN** the operator stops or removes a portal-enabled package
- **THEN** DSM stops routing requests to the application and removes the package registration on uninstall
- **AND** the package does not alter other portals or silently expose a private installation during an upgrade

#### Scenario: Set the administrator password during installation
- **WHEN** the operator starts a fresh manual installation
- **THEN** Package Center requests a masked password and confirmation for root@localhost and rejects missing, invalid or mismatched values
- **AND** the first successful bootstrap uses the selected password without printing credentials or embedding them in project configuration
- **AND** subsequent starts and upgrades preserve the existing administrator login

#### Scenario: Uninstall and preserve data
- **WHEN** an operator uninstalls ServiceRadar without explicitly choosing permanent data removal
- **THEN** Package Center removes the project and preserves its data for reinstallation
- **AND** upgrades, canceled uninstalls and missing or invalid selections never trigger data removal

#### Scenario: Uninstall and remove package data
- **WHEN** the operator selects the initially unchecked permanent deletion option after seeing what will be lost and confirms uninstall
- **THEN** the package hands only the private ServiceRadar data directory to DSM for removal and reports any failure to stage it
- **AND** unrelated files and existing Docker volumes remain intact
- **AND** a successful removal permits a fresh installation with a new administrator password

#### Scenario: Opt in to remote agent onboarding
- **WHEN** a DSM operator supplies the NAS LAN address and enrollment DNS name and configures the trusted HTTPS reverse proxy
- **THEN** onboarding uses the HTTPS origin and advertises the reachable gateway on TCP 50052 with certificate verification
- **AND** a separate host can enroll, receive configuration and report new telemetry through the gateway
- **AND** enrollment does not require exposing the internal storage or messaging services
