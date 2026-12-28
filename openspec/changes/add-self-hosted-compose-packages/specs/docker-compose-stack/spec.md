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

### Requirement: Native Synology package lifecycle
The Synology distribution SHALL install through DSM Package Center and delegate the Compose project lifecycle to Container Manager.

#### Scenario: Fresh manual installation and start after stop
- **WHEN** an operator installs and starts the trial SPK on a DSM host with Container Manager and no existing ServiceRadar installation
- **THEN** DSM manages one project and the web login is reachable through the only published port, bound to host loopback
- **AND** stopping the package stops the project and starting it again reuses its data volumes

#### Scenario: Set the administrator password during installation
- **WHEN** the operator starts a fresh manual installation
- **THEN** Package Center requests a masked password and confirmation for root@localhost and rejects missing, invalid or mismatched values
- **AND** the first successful bootstrap uses the selected password without printing credentials or embedding them in project configuration
- **AND** subsequent starts and upgrades preserve the existing administrator login
