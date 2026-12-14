## ADDED Requirements

### Requirement: Endpoint Package Queries Scale With Distinct Packages

SRQL SHALL apply package and CVE filters of `in:endpoint_packages` to distinct
package versions before it finds the hosts that have them. The entity SHALL keep
its present fields and filters.

#### Scenario: Find every host with a package

- **GIVEN** 10,000 hosts with 2,000 installed packages each
- **WHEN** an operator searches the fleet for one package name and version
- **THEN** SRQL SHALL return every host that has it, including offline hosts
- **AND** the query SHALL NOT expand the package lists of hosts that do not have it

#### Scenario: List the packages of one host

- **WHEN** an operator lists the packages of one host
- **THEN** SRQL SHALL return one row per installed package version with the present fields

### Requirement: Possible Matches Remain Queryable

SRQL SHALL return possible vulnerability matches of a host from the package
verdicts, in the same entity as confirmed ones.

#### Scenario: Query candidates of a host

- **GIVEN** a host has a package with a possible match that was never confirmed
- **WHEN** an operator queries `in:endpoint_vulnerability_assessments` for that host with `assessment:candidate`
- **THEN** SRQL SHALL return the match with its reason
