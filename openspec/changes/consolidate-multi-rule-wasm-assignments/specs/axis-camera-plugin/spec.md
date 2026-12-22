# axis-camera-plugin Specification (Delta)

## ADDED Requirements

### Requirement: Per-Target Rule Binding Resolution for Inventory and Streaming
The `axis-camera` and `axis-camera-stream` plugins SHALL support consolidated multi-rule envelopes by overlaying `template.rule_bindings[target.credential_rule_id]` onto each target's effective configuration (credentials, scheme, HTTP/RTSP ports, TLS verification, and event/MQTT settings), while falling back to top-level `template` fields when `rule_bindings` or `credential_rule_id` is absent.

#### Scenario: One axis-camera assignment polls cameras with distinct per-rule credentials concurrently
- **GIVEN** a single consolidated `axis-camera` assignment with three cameras (`192.0.2.10`, `192.0.2.11`, `192.0.2.12`) referencing three distinct entries in `template.rule_bindings` with different VAPIX passwords
- **WHEN** `run_check` executes using `http_request_batch` and SHA-256/MD5 Digest authentication
- **THEN** each camera authenticates with its own rule binding's username and password without cross-contaminating Digest HA1 state
- **AND** all three cameras emit healthy inventory descriptors and summary results from the single assignment

#### Scenario: One axis-camera-stream assignment resolves RTSP sources across multiple credential rules
- **GIVEN** a single consolidated `axis-camera-stream` assignment covering cameras matched by different entries in `template.rule_bindings`
- **WHEN** the agent invokes camera source resolution for a specific `vendor_camera_id`
- **THEN** `selectAxisTarget` applies that target's `rule_bindings[credential_rule_id]` overlay before querying VAPIX and returns an RTSP URL authenticated with that camera's rule credentials

#### Scenario: stream_camera resolves the relay camera inside a consolidated assignment
- **GIVEN** a consolidated `axis-camera-stream` assignment whose targets are delivered inline or through `get_target_page`
- **WHEN** `stream_camera` starts with a relay source URL naming one of those cameras
- **THEN** the stream uses that camera's `rule_bindings[credential_rule_id]` credentials
- **AND** when no target or binding matches the relay host, `stream_camera` stops without contacting any camera

#### Scenario: Missing rule binding fails only the affected target
- **GIVEN** a consolidated `axis-camera` assignment where one target references an unknown `credential_rule_id` and two targets reference valid entries in `template.rule_bindings`
- **WHEN** `run_check` executes
- **THEN** the target with the missing binding reports a non-secret configuration error while the two valid targets complete discovery normally
