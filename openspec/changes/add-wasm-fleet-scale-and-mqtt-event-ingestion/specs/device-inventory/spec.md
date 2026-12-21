# device-inventory Specification (Delta)

## ADDED Requirements

### Requirement: High-Scale Bulk Camera and Device Import with SRQL Credential Rule Reconciliation
The system SHALL support bulk importing thousands of camera or device records (via CSV/JSON upload in Web-NG and matching API/CLI endpoints) using chunked background upserts, supporting camera-relevant attributes (`ip`, `hostname`, `mac`, `vendor_name`, `model`, `type`, `zone`, `partition`, `tags`), previewing matching SRQL-scoped credential rules, and automatically triggering credential rule reconciliation upon completion.

#### Scenario: Bulk CSV import of 8,000 cameras links automatically to an SRQL credential rule
- **GIVEN** an operator has created an AXIS credential rule at `/settings/networks/credentials` scoped by SRQL target query `in:devices tags.vendor:axis zone:site-alpha`
- **WHEN** the operator uploads a CSV containing 8,000 synthetic camera rows tagged `vendor=axis` in `site-alpha`
- **THEN** the system processes the import in bounded background chunks with progress and per-row error reporting
- **AND** previews that the batch matches the existing SRQL credential rule
- **AND** enqueues a single coalesced `PluginCredentialRuleReconcileWorker` run upon completion so the imported cameras are materialized onto the matching edge agents automatically

#### Scenario: Unmatched bulk camera import offers direct SRQL rule creation
- **GIVEN** an operator bulk-imports cameras tagged `vendor=axis` in `site-beta` with no matching credential rule yet
- **WHEN** the import preview or summary renders
- **THEN** the UI reports zero matching credential rules
- **AND** provides a direct action to `/settings/networks/credentials` pre-populated with the matching SRQL target query for the imported batch

#### Scenario: Bulk import via serviceradar-cli from JSON or CSV
- **GIVEN** an operator prepares a JSON or CSV camera manifest file with host/IP, display name, site/zone, tags, and optional MAC or vendor metadata
- **WHEN** the operator runs `serviceradar-cli devices import --file cameras.json` (or `cameras.csv`) against an authenticated ServiceRadar endpoint
- **THEN** the CLI submits the batch to the bulk import API, prints progress and per-row validation results, reports matching SRQL credential rules, and triggers reconciliation automatically
