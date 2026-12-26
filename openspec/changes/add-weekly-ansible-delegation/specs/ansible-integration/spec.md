## ADDED Requirements

### Requirement: Weekly owner delegation
ServiceRadar SHALL allow an authorized user to delegate a bounded weekly run against exact reviewed group members including descendants, with current owner permissions and live binding checks.

#### Scenario: Authority contracts
- **WHEN** the owner loses permission or the binding or device membership changes
- **THEN** the schedule pauses without dispatch pending new review

#### Scenario: Previous operation unresolved
- **WHEN** the next weekly slot arrives without evidence of previous success
- **THEN** the system refuses overlapping execution

#### Scenario: Concurrent weekly maintenance
- **WHEN** weekly launches of the same playbook share any reviewed device across owners or groups, including nested groups
- **THEN** only one may proceed while the other is active or unresolved
- **AND** disjoint device sets or different playbooks may proceed independently

#### Scenario: Deferred launch
- **WHEN** a weekly command is dispatched initially or during recovery
- **THEN** it must match the recorded operation and current owner, permissions, binding, inventory host IDs, names and addresses within the original 15-minute window
- **AND** the evaluator handles a bounded batch of individually claimed slots per tick

### Requirement: Restricted package maintenance approval
Binding review SHALL default to one hour and cap approval at 24 hours except for explicit extended approval of the reviewed upgrade-linux-packages.yml template.

#### Scenario: Extended review
- **WHEN** approval exceeds 24 hours
- **THEN** prepare and create require fresh controller management, schedule management and launch authority and a maximum of 30 days
- **AND** no inputs, callbacks or survey fields beyond mandatory dispatcher markers are allowed
- **AND** package launches require an explicit Ansible address for each target
