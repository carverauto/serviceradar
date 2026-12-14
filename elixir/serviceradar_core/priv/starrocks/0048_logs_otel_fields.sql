-- The rest of the CNPG logs row. With StarRocks enabled EventWriter writes a log
-- to the warehouse only, so a field this table does not store is lost: the
-- service instance, the instrumentation scope, the record, resource and scope
-- attributes, the trace flags and the ingest time.
-- The three attribute columns are JSON text, as in CNPG, whose columns are text
-- too, and are returned as that text. None of these is bounded in CNPG. Every
-- one arrives inside a single NATS message, which the shipped broker caps at
-- 1 MiB (max_payload default), so VARCHAR(1048576) holds whatever can arrive and
-- nothing is truncated. A value past it is dropped from its field and reported,
-- exactly as an oversized event document is (0036), so the log still lands.
-- Fresh installs get these from 0003; ALTER covers tables created earlier. A
-- row written before this file has NULL in each, as an absent field reads.
-- SchemaMigrator awaits each ADD COLUMN before the next, and skips one whose
-- column exists.
ALTER TABLE serviceradar.logs ADD COLUMN trace_flags INT NULL;
ALTER TABLE serviceradar.logs ADD COLUMN service_instance VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN scope_name VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN scope_version VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN scope_attributes VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN attributes VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN resource_attributes VARCHAR(1048576) NULL;
ALTER TABLE serviceradar.logs ADD COLUMN created_at DATETIME NULL;
