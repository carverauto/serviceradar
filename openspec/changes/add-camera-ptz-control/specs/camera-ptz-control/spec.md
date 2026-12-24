## ADDED Requirements

### Requirement: PTZ capability is reported by the plugin and stored on the camera
The system SHALL store on each camera source whether it supports pan/tilt, zoom and presets, as reported by the plugin that discovered it, and every surface SHALL use that stored value to decide which PTZ controls to offer.
The system MUST NOT infer PTZ support from display names or other metadata outside the plugin.

#### Scenario: PTZ camera discovered
- **WHEN** a plugin reports a camera with pan/tilt, zoom and presets
- **THEN** the camera source stores those three capabilities

#### Scenario: Fixed camera
- **GIVEN** a camera whose plugin reports no PTZ capability
- **WHEN** an operator opens its live view
- **THEN** no PTZ controls are shown

#### Scenario: Presets only
- **GIVEN** a camera that reports presets but no pan/tilt or zoom
- **WHEN** an operator who may control it opens its live view
- **THEN** Home and presets are offered and the direction pad is not

### Requirement: PTZ requests carry no address or credential
PTZ requests to an agent SHALL identify the camera only by the discovering plugin assignment and the vendor camera id, and the agent SHALL use the credential already held by that assignment.
PTZ requests, events, audit records and logs MUST NOT contain a camera address or credential. Requests SHALL be sent only to an agent that advertises PTZ support.

#### Scenario: Control opened
- **WHEN** an operator takes control of a camera
- **THEN** the agent receives the assignment id and vendor camera id and no address, username or secret

#### Scenario: Older agent
- **GIVEN** an agent that does not advertise PTZ support
- **WHEN** an operator tries to move one of its cameras
- **THEN** nothing is sent and the operator is told the agent needs an upgrade

### Requirement: Holding a control moves the camera without persisting each move
The system SHALL move a camera while an operator holds a direction or zoom control and stop it when the control is released, sending moves over the agent's control stream without writing a database row for each move or hold confirmation.
A hold confirmation MUST NOT cause a request to the camera.

#### Scenario: Press and release
- **WHEN** an operator holds "left" for four seconds and releases it
- **THEN** the camera receives one move and one stop

#### Scenario: Change direction while holding
- **WHEN** an operator changes from "left" to "up" without releasing
- **THEN** the camera is sent the new direction without a stop in between

### Requirement: A camera on a live page is prepared for control
The system SHALL read what control of a camera needs when an operator who may move it opens its live page, and SHALL then open control without a request to the camera. Preparing MUST NOT take control, move the camera, end or delay another operator's session, or write an audit record, and SHALL require the same permission as moving the camera.
The agent SHALL prepare a camera once for all pages that show it, SHALL keep a limited number of cameras prepared, and SHALL drop what it kept some minutes after the last page asked and when the plugin assignment changes. The agent MUST NOT send a command to a camera whose identity it has not confirmed for that vendor camera id and assignment.

#### Scenario: Prepared camera
- **GIVEN** an operator opened the live page of a camera and the camera was prepared
- **WHEN** they push the stick
- **THEN** the first request the camera gets is the move

#### Scenario: Control opened while the camera is being prepared
- **WHEN** an operator pushes the stick before the preparation has finished
- **THEN** the camera is not asked twice
- **AND** it moves when the preparation has finished, if the stick is still held

#### Scenario: Viewer without PTZ permission
- **GIVEN** a user who may view a camera but not move it
- **WHEN** they open its live page
- **THEN** no preparation is sent and no presets are listed

#### Scenario: Several viewers
- **WHEN** several operators open the live page of one camera
- **THEN** the camera is read once
- **AND** nobody is shown as in control

#### Scenario: Page left
- **GIVEN** a prepared camera
- **WHEN** no page has shown it for three minutes
- **THEN** the agent keeps nothing of it, and the next open asks the camera

#### Scenario: What was kept is wrong
- **GIVEN** a prepared camera whose address now belongs to another camera
- **WHEN** an operator pushes the stick
- **THEN** the other camera does not move
- **AND** the agent finds the right camera and confirms its identity before it sends the move

#### Scenario: Agent or gateway without preparation
- **GIVEN** an agent or gateway that does not know the preparation
- **WHEN** an operator opens the live page of one of its cameras
- **THEN** nothing is sent and no error is shown
- **AND** control opens on the first press as before

### Requirement: Movement stops when confirmation stops
The agent SHALL stop a moving camera when one second passes without a move or hold confirmation from the controlling browser, when the control stream drops, when the session closes, and before the agent shuts down.
A late hold confirmation MUST NOT restart movement. The agent SHALL retry a failed stop until the camera accepts it, unless the plugin reports that the camera does not support it, and the operator SHALL be told that the camera may still be moving.

#### Scenario: Browser disappears
- **GIVEN** an operator holding "right"
- **WHEN** the browser tab is closed or loses its network
- **THEN** the agent sends the stop no later than about one second after the last confirmation

#### Scenario: Agent loses the platform
- **GIVEN** a camera moving under a hold
- **WHEN** the agent's control stream drops
- **THEN** the agent stops the camera without any instruction from core

#### Scenario: Delayed confirmations
- **GIVEN** the agent stopped a camera because confirmations stopped
- **WHEN** delayed confirmations for that hold arrive
- **THEN** the camera stays still

#### Scenario: Stop fails
- **GIVEN** the camera does not answer a stop
- **THEN** the agent retries until the camera accepts it
- **AND** the operator sees that the camera may still be moving

#### Scenario: Stop is not supported
- **GIVEN** the plugin answers a stop with `ptz_unsupported`
- **THEN** the agent does not retry that stop
- **AND** the operator is told that the stop was not confirmed

#### Scenario: Scheduled plugin runs fill the agent
- **GIVEN** scheduled plugin runs use every shared plugin slot
- **WHEN** an operator releases a control
- **THEN** the stop runs without waiting for a slot

### Requirement: An agent that restarts stops the cameras it was moving
The agent SHALL record locally that a camera is in motion before the first move of a hold, clear the record after an accepted stop, and on start stop every camera still recorded before it accepts new PTZ requests.
The record MUST NOT contain an address or credential.

#### Scenario: Agent crash during a hold
- **GIVEN** the agent process is killed while a camera is moving
- **WHEN** the agent starts again
- **THEN** it stops that camera before accepting a new PTZ session

### Requirement: One operator controls a camera at a time
The system SHALL allow at most one controlling operator per camera across the cluster, SHALL give control to the first who moves it, and SHALL release control after 15 seconds without a move, hold or preset, or when that operator leaves.
The agent SHALL accept requests only from the newest session on a camera and SHALL stop the camera when a newer session replaces an older one.

#### Scenario: Second operator
- **GIVEN** operator A is moving a camera
- **WHEN** operator B, who also has permission, tries to move it
- **THEN** B's move is refused as in use and B sees who is in control

#### Scenario: Control released
- **GIVEN** operator A has not touched the controls for 15 seconds
- **WHEN** operator B moves the camera
- **THEN** B gains control

### Requirement: The camera's own patrol and tracking settings are not changed
The system SHALL NOT enable, disable or edit a camera's patrol, guard tour or autotracking settings, and SHALL show that a patrol is running when the plugin reports it.

#### Scenario: Patrolling camera
- **GIVEN** a plugin reports a running patrol
- **WHEN** an operator opens the PTZ controls
- **THEN** the controls say a patrol is running
- **AND** using them does not change the patrol's settings

### Requirement: Operators can go to existing presets
The system SHALL let the controlling operator send a camera to its home position or to a preset that already exists on it, using the preset list read when the camera was prepared or the session opened. It SHALL list the presets to an operator who may move the camera as soon as they are known, without anyone taking control. The system SHALL NOT create, rename or delete presets.

#### Scenario: Go to a preset
- **GIVEN** a camera with a preset named "Loading dock"
- **WHEN** the operator selects it
- **THEN** the camera moves there and the audit records the preset

#### Scenario: Presets before control
- **GIVEN** a prepared camera that nobody controls
- **WHEN** an operator who may move it looks at its live page
- **THEN** its presets are listed
- **AND** choosing one takes control and moves the camera there

#### Scenario: Preset removed on the camera
- **GIVEN** a listed preset was deleted on the camera
- **WHEN** the operator selects it
- **THEN** the operator is told it no longer exists

### Requirement: Moving a camera needs its own permission
The system SHALL require `devices.cameras.ptz.control` to move a camera, separately from permission to view it, and SHALL also require that the operator may view that camera live. The permission SHALL be held fleet-wide or through a device group grant, with the same descendant group rules as camera viewing.
The system SHALL check it when control is taken and on every move, hold confirmation and preset, and SHALL stop the camera and close the session when it is lost.

#### Scenario: Viewer without PTZ permission
- **GIVEN** a user who may view a camera but not control it
- **WHEN** they open its live workspace
- **THEN** the PTZ controls are visible and disabled with the reason
- **AND** a crafted move request is refused and nothing reaches the agent

#### Scenario: Scoped operator
- **GIVEN** a user whose only PTZ permission is a grant on device group "North Lot"
- **WHEN** they move a camera in a child group of "North Lot"
- **THEN** the camera moves
- **AND** a move on a camera outside "North Lot" is refused

#### Scenario: Permission revoked during a hold
- **GIVEN** an operator holding a control
- **WHEN** their grant is removed
- **THEN** their next move or confirmation is refused, the camera stops and the session closes

### Requirement: Move rates are bounded and stops are not
The system SHALL limit an operator to 10 direction changes and one preset per second for a camera, keeping only the latest waiting move, and SHALL never limit, drop or queue a stop behind a move.

#### Scenario: Rapid direction changes
- **WHEN** an operator sweeps the pad faster than the camera answers
- **THEN** intermediate directions are skipped and the latest one is applied

#### Scenario: Release after a burst
- **GIVEN** moves are waiting for a slow camera
- **WHEN** the operator releases the control
- **THEN** the waiting moves are discarded and the stop is the next request

### Requirement: Camera control is audited
The system SHALL keep an append-only record of each time control was taken, each movement, each preset, each release and each refusal, with the user, camera and time. Each movement SHALL be one record with its start, end, strongest pan, tilt and zoom, and why it stopped.
The record that control was taken MUST be written before the first move is sent; if it cannot be written, control SHALL be refused. Other audit writes MUST NOT delay a stop.

#### Scenario: Who moved the camera
- **WHEN** an operator holds "left" and releases it
- **THEN** the audit shows who took control and one movement with its start, end and stop reason "released"

#### Scenario: Audit unavailable
- **GIVEN** the audit record cannot be written
- **WHEN** an operator tries to take control
- **THEN** control is refused and the camera does not move

### Requirement: Cameras that cannot be controlled are refused with a reason
The system SHALL refuse PTZ control before contacting the agent when the camera is retired, missing or without PTZ support, or when its agent is offline or too old, and SHALL tell the operator which applies. It SHALL stop the camera and close an open session when the camera becomes retired or missing.

#### Scenario: Missing camera
- **GIVEN** a camera marked missing
- **WHEN** an operator tries to move it
- **THEN** the request is refused with the missing state and nothing is sent to the agent

#### Scenario: Camera account may not move the camera
- **GIVEN** the stored camera account may view but not use PTZ
- **WHEN** an operator tries to move the camera
- **THEN** the operator is told the camera account lacks PTZ rights

### Requirement: PTZ controls in the workspace and on tiles
The system SHALL offer a stick for direction, a lever for zoom, and Home and preset controls in the live camera workspace, and a compact version on the one selected live tile on `/cameras`. The speed SHALL follow how far the stick or lever is pushed. The system SHALL also offer direction and zoom by keyboard. Letter keys SHALL work anywhere on the live page except while the operator types in a field or a dialog is open; arrow keys SHALL move the camera only while the PTZ controls have focus. PTZ controls SHALL NOT appear during recorded playback, on posters, or inside dashboard packages.

#### Scenario: Keyboard control
- **GIVEN** the PTZ controls have focus
- **WHEN** the operator holds the left arrow key and releases it
- **THEN** the camera pans left and stops on release

#### Scenario: Stick
- **WHEN** the operator drags the stick halfway to the left, then to its edge, and lets go
- **THEN** the camera pans left slowly, then at full speed, and stops on release

#### Scenario: Letter keys on the page
- **GIVEN** the live page of a PTZ camera, with nothing focused
- **WHEN** the operator holds `W` and releases it
- **THEN** the camera tilts up and stops on release

#### Scenario: Letter keys in a field
- **GIVEN** the operator types in the camera search field
- **WHEN** they press `W`
- **THEN** the camera does not move

#### Scenario: USB joystick
- **GIVEN** a joystick connected to the operator's computer and the live page in front
- **WHEN** the operator pushes it, and later lets go
- **THEN** the camera moves as with the stick on the page and stops on release

#### Scenario: Joystick while another window is in front
- **GIVEN** the operator holds the joystick
- **WHEN** another window comes to the front
- **THEN** the camera stops
- **AND** it does not move again until the joystick was let go and the page is in front

#### Scenario: Control is still opening
- **GIVEN** an operator took control and the camera has not answered yet
- **THEN** the controls say that they are connecting to the camera, not that the operator is in control
- **AND** a press released before the camera answers does not move it afterwards

#### Scenario: Timeline shortcuts unaffected
- **GIVEN** the timeline has focus
- **WHEN** the operator presses an arrow key
- **THEN** the camera does not move

#### Scenario: Recorded footage
- **WHEN** an operator plays recorded footage from a PTZ camera
- **THEN** no PTZ controls are shown
