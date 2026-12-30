## ADDED Requirements

### Requirement: Downstream JetStream anomaly scoring preserves collector statelessness
The `serviceradar-gnmi-collector` daemon SHALL remain strictly decoupled from anomaly scoring state and database persistence, continuing to publish `serviceradar.metric.v1.MetricBatch` payloads exclusively to `metrics.v1.bNNN.gnmi.<p>.<c>.<d>` with `if_index` unset while downstream `serviceradar-anomaly-scorer` consumes those subjects from JetStream.

#### Scenario: Collector emits standard batches with no anomaly state or direct DB writes
- **GIVEN** a deployment with both `gnmi-collector` and `anomaly-scorer` enabled
- **WHEN** `gnmi-collector` collects interface counters from `switch-core-01` (`192.0.2.10`)
- **THEN** the collector publishes binary `serviceradar.metric.v1.MetricBatch` messages with `if_index` unset and verbatim `interface` point attributes to `metrics.v1.bNNN.gnmi.<p>.<c>.<d>`
- **AND** the collector holds no rolling anomaly baselines, issues no anomaly verdicts, and writes nothing directly to CNPG or StarRocks

#### Scenario: Collector self-telemetry remains isolated from device anomaly alerts
- **GIVEN** `gnmi-collector` publishes `gnmi.collector.*` self-telemetry metrics on the gNMI JetStream subject space
- **WHEN** `serviceradar-anomaly-scorer` consumes the stream
- **THEN** all `gnmi.collector.*` series are excluded from device interface anomaly scoring and alerting
