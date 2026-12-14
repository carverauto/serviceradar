## ADDED Requirements

### Requirement: Endpoint Package Queries Scale With Distinct Packages

SRQL SHALL apply package and CVE filters of `in:endpoint_packages` to distinct
package versions before it finds the hosts that have them. The entity SHALL keep
its present fields and filters.

Raw purl, supplier, license, source, evidence and component metadata SHALL be
those of the package version and no longer those of the single host. Where hosts
reported different values, the value that core stored last SHALL be returned.
Library paths SHALL be those of the host's scan. The row id SHALL be derived from
the scan and the package.

#### Scenario: Find every host with a package

- **GIVEN** 10,000 hosts with 2,000 installed packages each
- **WHEN** an operator searches the fleet for one package name and version
- **THEN** SRQL SHALL return every host that has it, including offline hosts
- **AND** the query SHALL NOT expand the package lists of hosts that do not have it

#### Scenario: List the packages of one host

- **WHEN** an operator lists the packages of one host
- **THEN** SRQL SHALL return one row per installed package version with the present fields
- **AND** the same query on an unchanged scan SHALL return the same row ids

#### Scenario: Hosts report different descriptive values

- **GIVEN** two hosts reported the same package version with different suppliers
- **WHEN** an operator lists the packages of either host
- **THEN** SRQL SHALL return the supplier that core stored last

### Requirement: Endpoint Package History Reads The Written Store

SRQL SHALL answer `rollup_stats:package_counts_hourly` and
`rollup_stats:cpe_counts_hourly` of `in:endpoint_packages`, and their aliases, from
StarRocks when StarRocks is enabled and from CNPG otherwise. Filters and result
fields SHALL be the same in both cases.

The counts SHALL be those recorded once per hour. The highest and the lowest count
of an hour SHALL therefore be the same value.

#### Scenario: Hourly counts with StarRocks

- **GIVEN** StarRocks is enabled
- **WHEN** an operator queries `in:endpoint_packages rollup_stats:package_counts_hourly`
- **THEN** SRQL SHALL read the counts from StarRocks and SHALL NOT read the CNPG history

#### Scenario: Hourly counts without StarRocks

- **GIVEN** StarRocks is not enabled
- **WHEN** an operator queries `in:endpoint_packages rollup_stats:cpe_counts_hourly`
- **THEN** SRQL SHALL read the counts from CNPG

### Requirement: Possible Matches Remain Queryable

SRQL SHALL return possible vulnerability matches of a host from the package
verdicts, in the same entity as confirmed ones. SRQL and the UI SHALL read them
from the same database view, which applies the host result that core stored.

There SHALL be one row per device, package identity and CVE. A stored assessment
SHALL win over a derived row. A derived row SHALL be a candidate, its first-seen
time SHALL be the creation time of its verdict, and its last-seen time SHALL be the
last evaluation of the host.

A fixed or not affected verdict SHALL give no row, except where the host result
marks the package as only possible. There it SHALL give a candidate with the reason
of the host result.

The filters `advisory_ref`, `coordinate_type`, `coordinate_value`, `cpe` and
`confidence` SHALL read the evidence of the verdict. The field and filter
`inventory_package_ref` SHALL be removed.

#### Scenario: Query candidates of a host

- **GIVEN** a host has a package with a possible match that was never confirmed
- **WHEN** an operator queries `in:endpoint_vulnerability_assessments` for that host with `assessment:candidate`
- **THEN** SRQL SHALL return the match with its reason

#### Scenario: Match that does not apply to the host

- **GIVEN** a Linux host with a package whose NVD match applies only on Windows
- **WHEN** an operator queries the candidates of that host
- **THEN** SRQL SHALL NOT return that match

#### Scenario: Overridden match on a host with contradicting evidence

- **GIVEN** a package of another distribution than the one its host reports
- **AND** a fixed or not affected verdict that overrides a generic CPE match of that package
- **WHEN** an operator queries the candidates of that host
- **THEN** SRQL SHALL return the match with the contradicting evidence as its reason

#### Scenario: Stored assessment became a candidate

- **GIVEN** an assessment that was confirmed on a host and is now a candidate
- **WHEN** an operator queries the assessments of that host
- **THEN** SRQL SHALL return it once, with its stored id and first-seen time

#### Scenario: Filter by evidence

- **GIVEN** a host with a possible match that is based on a CPE
- **WHEN** an operator filters `in:endpoint_vulnerability_assessments` by that `cpe`
- **THEN** SRQL SHALL return the match
