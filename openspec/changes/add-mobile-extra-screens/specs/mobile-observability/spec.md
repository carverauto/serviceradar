## ADDED Requirements

### Requirement: A device shows its availability of 90 days
The app SHALL show for a device the outages of the last 90 days on one line, their number, and the share of the known time in which the device was online.
Time without a record SHALL be drawn as unknown, MUST NOT count as online or offline, and MUST NOT be hidden.
When a part of the 90 days is unknown, the app SHALL say for how long the state is known.
The app SHALL follow `next_cursor` until it has all changes of the 90 days, and MUST NOT draw the line from a part of them.
The app MUST NOT show 100% for a device that had an outage.

#### Scenario: Two outages
- **GIVEN** a device that was offline twice in the last 90 days and online the rest of the time
- **WHEN** the user opens it
- **THEN** the line shows both outages, and the heading gives the share and "2 outages"

#### Scenario: Young history
- **GIVEN** an installation whose records of the device began 30 days ago
- **WHEN** the user opens the device
- **THEN** the heading names the known 30 days instead of 90 days
- **AND** the time before that day is drawn as unknown

#### Scenario: More changes than one page holds
- **GIVEN** a device with 600 changes in 90 days and pages of 500 changes
- **WHEN** the user opens it
- **THEN** the app asks for the second page with `next_cursor`
- **AND** the line and the heading show all 600 changes

#### Scenario: One short outage
- **GIVEN** a device that was offline for one minute in 90 days
- **WHEN** the user opens it
- **THEN** the share is below 100%

### Requirement: A port shows its busiest hour
The app SHALL name, while the traffic chart of a port shows 24 hours, the whole hour with the highest mean traffic in and the one with the highest mean traffic out, in the time zone of the phone, each with its mean.
The app MUST NOT call this value a peak, MUST leave out hours that are not complete, and MUST show nothing instead of 0 when a port has no measured traffic.

#### Scenario: Busy morning
- **GIVEN** a port with its highest hourly mean in between 09:00 and 10:00
- **WHEN** the user opens the port
- **THEN** the app names 09:00 to 10:00 with the mean of that hour

#### Scenario: Hour with a missing measurement
- **GIVEN** an hour for which a part of the measurements is missing
- **WHEN** the app looks for the busiest hour
- **THEN** that hour is not chosen

#### Scenario: Running hour
- **GIVEN** a chart of the last 24 hours that ends at 10:50
- **WHEN** the app looks for the busiest hour
- **THEN** the hour from 10:00 is not chosen, however high its mean is

#### Scenario: Port that nobody measures
- **WHEN** the user opens a port without traffic counters
- **THEN** no busiest hour is shown

### Requirement: The calm Home shows the outages of 24 hours
For a user who may see devices and alerts, the app SHALL show the recorded outages of the last 24 hours on Home while no device is offline or unknown and no alert is open, with their time, their length and the number of devices, by site when the devices have the tag `site`.
The app SHALL follow `next_cursor` until it has all outages of the 24 hours, and SHALL ask for the tags of the devices in as many requests of 200 devices as needed.
Until all pages and tags are there, the app MUST NOT show the lines; it MUST NOT show a part of the outages as the whole.
The app SHALL name at most 4 sites, and SHALL show the outages of all other sites on one last line "Other sites".
A failure of this part MUST NOT change or delay the rest of Home.

#### Scenario: Outage in the night
- **GIVEN** 12 devices of SITE01 that were offline from 00:34 to 01:40, and all devices are online now
- **WHEN** the user opens Home at 08:00
- **THEN** the line of SITE01 has a block for that time that names 12 devices and 1 h 6 min

#### Scenario: More outages than one page holds
- **GIVEN** 800 outages of 300 devices at 6 sites in the last 24 hours, and pages of 500 outages
- **WHEN** the user opens Home while all devices are online
- **THEN** the app follows `next_cursor` once and asks for the tags in two requests
- **AND** 4 sites have a line with their name, and the outages of the other 2 sites are on the line "Other sites"
- **AND** every one of the 800 outages is on a line

#### Scenario: A page fails
- **GIVEN** 800 outages in the last 24 hours, and the request for the second page fails
- **WHEN** the user opens Home while all devices are online
- **THEN** Home shows no lines, and the rest of Home is as without this part

#### Scenario: Quiet day
- **GIVEN** no recorded outage in the last 24 hours
- **WHEN** the user opens Home while all devices are online
- **THEN** Home says that no outage was recorded in 24 hours

#### Scenario: No site tags
- **GIVEN** devices without the tag `site`
- **WHEN** one of them was offline and is online again
- **THEN** Home shows the outage on one line without the name of a site

#### Scenario: A device fails now
- **GIVEN** Home with the lines of the last 24 hours
- **WHEN** a device goes offline
- **THEN** Home shows that outage in place of the lines

### Requirement: The device list shows the reply time
The app SHALL show in the device list, for an online device whose last hour holds at least two reply times at most 15 minutes apart, the newest mean reply time and a line of the last hour, and SHALL keep the length of the present state for all other devices.
The app MUST NOT show a value that is older than 15 minutes as the present one, and SHALL leave gaps in the line by the same rule as in the chart of the reply time on the page of the device.
The list SHALL appear without waiting for these values, and the app MUST NOT ask for them when the user may not view metrics.

#### Scenario: Pinged device
- **GIVEN** an online device that answered its last pings in 2 ms
- **WHEN** the user opens the device list
- **THEN** its row shows 2 ms and a line of the last hour

#### Scenario: Pings stopped
- **GIVEN** an online device whose last reply time is 30 minutes old
- **WHEN** the user opens the device list
- **THEN** its row says how long the device is online and shows no reply time

#### Scenario: Device swept once an hour
- **GIVEN** an online device that is measured only by a sweep once an hour
- **WHEN** the user opens the device list 2 minutes after the sweep, and again 30 minutes after it
- **THEN** both times its row says how long the device is online and shows no reply time

#### Scenario: User without metrics
- **GIVEN** a user who may view devices but not metrics
- **WHEN** the user opens the device list
- **THEN** the list is complete without reply times and shows no error
