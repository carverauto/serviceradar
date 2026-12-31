## ADDED Requirements

### Requirement: Standard Hardware, Sensor, and Optical SNMP MIB Polling
The SNMP discovery and polling stack SHALL support table-walk polling of `HOST-RESOURCES-MIB` (`hrProcessorLoad`, `hrStorageTable`), `ENTITY-MIB` (`entPhysicalTable`), `ENTITY-SENSOR-MIB` (`entSensorValueTable`), and vendor environmental/DOM/TCAM MIBs (Cisco, Juniper, Arista) using unified CNPG SNMP credentials and seeded built-in templates.
All collected counter and gauge samples MUST be published to NATS JetStream rather than written directly to CNPG or StarRocks.

#### Scenario: Table-walk template discovers and polls environmental sensors
- **GIVEN** a network device responding to `ENTITY-MIB` and `ENTITY-SENSOR-MIB` with temperature and fan sensors
- **WHEN** SNMP discovery and polling execute under an enabled environmental template
- **THEN** discovered sensors are registered in `platform.device_sensors` and periodic sensor samples flow over JetStream into the active telemetry store
