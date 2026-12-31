## ADDED Requirements

### Requirement: Billing, 95th-Percentile, and Power Telemetry SRQL Entities
SRQL SHALL expose `in:billing_accounts`, `in:billing_periods`, `in:power_topology`, and `in:power_metrics` entities with filtering, sorting, and catalog metadata so operators and Dashboard SDK packages can query traffic/power commitments, finalized periods, and datacenter power metrics consistently.

#### Scenario: Query billing accounts exceeding commitment threshold
- **GIVEN** active traffic and power billing accounts with computed current-period usage
- **WHEN** a client executes `in:billing_periods overage_bps:>0 sort:overage_bps:desc`
- **THEN** SRQL returns billing periods exceeding committed capacity with `account_name`, `p95_billable_bps`, `commitment_bps`, and `overage_bps`
