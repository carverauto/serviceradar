## ADDED Requirements

### Requirement: Emergencies stand above critical alerts
The app SHALL order the alerts that nobody has by severity, emergency before critical, and by age only within one severity.
This order SHALL decide which alerts have a place in the red band, which one the red bar on other tabs shows, and which one Home names when it names a single alert.

#### Scenario: New emergency behind older critical alerts
- **GIVEN** three critical alerts raised one hour ago and an emergency raised now, and nobody has any of them
- **WHEN** the user opens Alerts
- **THEN** the emergency is the first alert in the red band

### Requirement: Resolved alerts are listed by their end
The app SHALL list resolved alerts with the last one resolved first, SHALL NOT leave one out because of when it was raised, and SHALL count the same alerts in the number beside the list.

#### Scenario: End of a long outage
- **GIVEN** an alert raised 10 days ago
- **WHEN** a user resolves it and opens Resolved
- **THEN** it is the first row and is part of the number

### Requirement: Place comes from the device tags site and room
The app SHALL take the site of a device from its tag `site` and the room from its tag `room`, and MUST NOT guess a place from a name or an address.
A camera SHALL take both from the device it belongs to.

#### Scenario: Camera in the room of a failed device
- **GIVEN** a failed device and a camera whose devices both have `site` SITE01 and `room` "Server room"
- **WHEN** a user who may view that camera opens the alert
- **THEN** the alert shows a picture of that camera with its time

#### Scenario: No room tag
- **GIVEN** a failed device without the tag `room`
- **WHEN** the user opens the alert
- **THEN** no camera picture is shown, also when the site has cameras
