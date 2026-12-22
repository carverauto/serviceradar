## ADDED Requirements

### Requirement: Detector-specific evidence
The system SHALL separate spike and drift episodes, reject expired seasonal inputs and show independent opening and recovery evidence.

#### Scenario: Detector-specific evidence
- **WHEN** a heartbeat or recovery arrives
- **THEN** the original trigger remains available or is marked unavailable and the chart covers the selected transition

#### Scenario: Concurrent detector lifecycles
- **WHEN** a spike clears while drift on the same series remains open
- **THEN** the spike alone closes and both opening records retain their detector

#### Scenario: Seasonal evidence expires
- **WHEN** a weekly slot is more than eight days old or the delivered profile has expired
- **THEN** the expired evidence is ineligible for seasonal detection and deseasonalized drift

## MODIFIED Requirements

### Requirement: Recurring bursts within a series' recent envelope do not reopen spike episodes
The edge detector SHALL support a per-class burst envelope: when a series' lagged raw history holds at least the configured minimum samples, a sample above the individual signal center at or below `multiplier x quantile(lagged raw history, q)` SHALL NOT breach regardless of its rolling or seasonal z-score, and the verdict reason SHALL state that the sample was within the recent burst envelope. The envelope SHALL be enabled by default only for interface counter rates, SHALL NOT affect downward breaches or CUSUM drift, and SHALL be overridable per metric class through the existing settings projection.

#### Scenario: A periodic bulk transfer opens once and stays silent
- **GIVEN** an interface byte-rate series with a ~14 KB/s median and a 2-sample ~700 KB/s burst every 20 samples
- **WHEN** the detector has warmed up and observes ten further bursts
- **THEN** at most one spike episode opens and no burst after the first reopens it

#### Scenario: A burst larger than the recent envelope still breaches
- **GIVEN** the same series in steady state
- **WHEN** a burst three times the recent burst magnitude arrives for confirm_slots samples
- **THEN** a spike episode opens

#### Scenario: Traffic disappearing still breaches
- **GIVEN** the same series in steady state
- **WHEN** the rate drops far below the rolling center
- **THEN** the envelope does not suppress the downward breach

#### Scenario: Rolling and seasonal directions differ
- **WHEN** a sample below the rolling center is above the seasonal center within the recent envelope
- **THEN** only the upward seasonal breach is suppressed and a downward rolling breach remains actionable
