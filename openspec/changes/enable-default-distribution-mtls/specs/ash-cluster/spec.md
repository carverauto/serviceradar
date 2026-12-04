## ADDED Requirements

### Requirement: Default distribution mTLS in packaged deployments

Helm and production Docker Compose deployments SHALL enable mutual TLS
for Erlang distribution by default using deployment-managed credentials
or the installation's existing managed peer certificate policy. When a
packaged release requires distribution TLS, it MUST fail startup if its
required TLS options file is missing, unreadable, or empty.

#### Scenario: Default Helm installation starts an encrypted cluster

- **WHEN** an installation uses the default Helm values
- **THEN** Core, Web-NG, and Agent Gateway establish distribution peers over mutual TLS

#### Scenario: Helm upgrades a running plaintext cluster

- **GIVEN** the release has running TCP distribution peers
- **WHEN** an operator upgrades the release with default values
- **THEN** required upgrade hooks run with Core available
- **AND** all old distribution Pods terminate before the new TLS peers begin serving
- **AND** the three roles return at their configured replica counts with NATS and CNPG available throughout

#### Scenario: Helm upgrades a cluster already using mutual TLS

- **GIVEN** the deployment uses mutual TLS, including an existing managed certificate policy
- **WHEN** the chart is upgraded
- **THEN** the peer authentication policy remains active
- **AND** the upgrade proceeds without a plaintext-to-TLS restart

#### Scenario: Production Compose starts or upgrades a deployment

- **WHEN** an operator brings up or upgrades the production Compose stack
- **THEN** Core, Web-NG, and Agent Gateway communicate over mutual TLS using each role's configured options and credentials

#### Scenario: The required distribution TLS options file is missing

- **WHEN** a packaged release starts with required distribution TLS and cannot read a nonempty options file
- **THEN** it fails startup before accepting any Erlang distribution peer
