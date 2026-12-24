## ADDED Requirements

### Requirement: FieldSurvey is part of the iOS app
The iOS app SHALL include FieldSurvey capture, review and upload, using the signed-in session, and SHALL offer it only on devices that support capture and to users permitted to survey.

#### Scenario: SSO user
- **GIVEN** a user signed in through SSO on a supported iPhone
- **WHEN** they start and upload a survey
- **THEN** no further ServiceRadar sign-in is requested

#### Scenario: Unsupported device
- **WHEN** the app runs on a device without the required sensors
- **THEN** capture is not offered and saved surveys can still be reviewed

### Requirement: Survey data is not lost
The app SHALL keep a captured survey on the device until the installation confirms every part, across app termination, lost connections and session expiry.

#### Scenario: Interrupted upload
- **WHEN** the connection drops midway through an upload
- **THEN** the upload resumes later without missing or duplicate observations

#### Scenario: Session expired in the field
- **GIVEN** a survey captured after the session expired
- **WHEN** the user signs in again to the same installation
- **THEN** the survey uploads

### Requirement: Survey permissions are requested when needed
The app SHALL request camera, location and local network access for surveys only when the user starts a survey.

#### Scenario: User who never surveys
- **WHEN** a user signs in and uses dashboards only
- **THEN** no survey permission is requested

### Requirement: Existing surveys carry over
The standalone app's saved surveys SHALL be importable into the ServiceRadar app before the standalone app is retired.

#### Scenario: Import
- **WHEN** a user exports a survey from the standalone app and opens it in the new one
- **THEN** it can be reviewed and uploaded
