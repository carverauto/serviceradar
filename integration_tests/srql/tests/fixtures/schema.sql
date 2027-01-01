-- Deterministic CNPG schema subset for SRQL API tests.
-- The harness drops tables before creation so each test starts cleanly.

DROP TABLE IF EXISTS device_agent_availability;
DROP TABLE IF EXISTS endpoint_vulnerability_device_evaluations;
DROP TABLE IF EXISTS endpoint_vulnerability_assessments;
DROP TABLE IF EXISTS endpoint_inventory_packages;
DROP TABLE IF EXISTS endpoint_packages;
DROP TABLE IF EXISTS endpoint_inventory_scans;
DROP TABLE IF EXISTS endpoint_inventory_current_package_counts;
DROP TABLE IF EXISTS endpoint_inventory_current_cpe_counts;
DROP TABLE IF EXISTS endpoint_inventory_package_counts_hourly;
DROP TABLE IF EXISTS endpoint_inventory_cpe_counts_hourly;
-- CASCADE: the virtualization_* tables (dropped further below) hold FKs to
-- ocsf_devices, and seeding retries re-run this file over a populated schema.
DROP TABLE IF EXISTS public.ocsf_devices CASCADE;

CREATE TABLE public.ocsf_devices (
    -- OCSF Core Identity
    uid                 TEXT        PRIMARY KEY,
    type_id             INT         NOT NULL DEFAULT 0,
    type                TEXT,
    name                TEXT,
    hostname            TEXT,
    ip                  TEXT,
    mac                 TEXT,
    -- OCSF Extended Identity
    uid_alt             TEXT,
    vendor_name         TEXT,
    model               TEXT,
    domain              TEXT,
    zone                TEXT,
    subnet_uid          TEXT,
    vlan_uid            TEXT,
    region              TEXT,
    -- OCSF Temporal
    first_seen_time     TIMESTAMPTZ,
    last_seen_time      TIMESTAMPTZ,
    created_time        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    modified_time       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- OCSF Risk and Compliance
    risk_level_id       INT,
    risk_level          TEXT,
    risk_score          INT,
    is_managed          BOOLEAN,
    is_compliant        BOOLEAN,
    is_trusted          BOOLEAN,
    -- OCSF Nested Objects (JSONB)
    os                  JSONB,
    hw_info             JSONB,
    network_interfaces  JSONB,
    owner               JSONB,
    org                 JSONB,
    groups              JSONB,
    agent_list          JSONB,
    -- ServiceRadar-specific fields
    gateway_id           TEXT,
    agent_id            TEXT,
    availability_source_agent_id TEXT,
    discovery_sources   TEXT[],
    is_available        BOOLEAN,
    -- Canonical merged availability (add-merged-device-availability). is_available stays
    -- the last decided boolean; only availability_state reports unknown.
    availability_state      TEXT        NOT NULL DEFAULT 'unknown',
    availability_decided_by JSONB,
    availability_changed_at TIMESTAMP,
    availability_conflict   BOOLEAN     NOT NULL DEFAULT FALSE,
    availability_agents     JSONB,
    is_active           BOOLEAN     NOT NULL DEFAULT TRUE,
    metadata            JSONB,
    tags                JSONB,
    deleted_at          TIMESTAMPTZ,
    deleted_by          TEXT,
    deleted_reason      TEXT,
    partition           TEXT        NOT NULL DEFAULT 'default',
    switch_port_attachment JSONB,
    uptime_seconds      BIGINT,
    last_reboot_at      TIMESTAMP,
    -- Set while a live record is marked source_retired. Device queries select it and hide
    -- a marked record unless asked, so every device query fails without this column.
    source_retired_at   TIMESTAMPTZ
);

-- The SRQL engine schema-qualifies device-identity correlation lookups as
-- platform.ocsf_devices (the production schema); expose the fixture table
-- under that name as well. The DROP ... CASCADE above removes this view on
-- re-runs, so it is recreated here right after the table.
CREATE SCHEMA IF NOT EXISTS platform;
CREATE OR REPLACE VIEW platform.ocsf_devices AS SELECT * FROM public.ocsf_devices;

CREATE TABLE device_agent_availability (
    id                  UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    device_uid          TEXT        NOT NULL REFERENCES public.ocsf_devices(uid) ON DELETE CASCADE,
    agent_id            TEXT        NOT NULL,
    agent_name          TEXT,
    is_available        BOOLEAN     NOT NULL,
    checked_at          TIMESTAMPTZ NOT NULL,
    response_time_ms    BIGINT,
    open_ports          INT[]       NOT NULL DEFAULT '{}',
    sweep_modes_results JSONB       NOT NULL DEFAULT '{}',
    sweep_group_id      UUID,
    execution_id        UUID,
    metadata            JSONB       NOT NULL DEFAULT '{}',
    inserted_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (device_uid, agent_id)
);

CREATE TABLE endpoint_inventory_scans (
    id                          UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    device_uid                  TEXT,
    agent_id                    TEXT        NOT NULL,
    scan_id                     TEXT        NOT NULL,
    collector_name              TEXT,
    collector_version           TEXT,
    state                       TEXT        NOT NULL DEFAULT 'not_scanned',
    coverage_state              TEXT        NOT NULL DEFAULT 'not_scanned',
    package_count               INT         NOT NULL DEFAULT 0,
    enabled_sources             TEXT[]      NOT NULL DEFAULT '{}',
    manager_counts              JSONB       NOT NULL DEFAULT '{}',
    source_summaries            JSONB[]     NOT NULL DEFAULT '{}',
    artifact_count              INT         NOT NULL DEFAULT 0,
    current                     BOOLEAN     NOT NULL DEFAULT FALSE,
    last_successful_scan_at     TIMESTAMPTZ,
    last_scan_at                TIMESTAMPTZ,
    last_changed_scan_at        TIMESTAMPTZ,
    ingested_at                 TIMESTAMPTZ,
    package_set_hash            TEXT,
    artifact_hash               TEXT,
    hash_algorithm              TEXT,
    upload_reason               TEXT,
    server_package_set_hash     TEXT,
    package_set_hash_mismatch   BOOLEAN     NOT NULL DEFAULT FALSE,
    unchanged_scan_count        INT         NOT NULL DEFAULT 0,
    reconcile_floor_due         BOOLEAN     NOT NULL DEFAULT FALSE,
    metadata                    JSONB       NOT NULL DEFAULT '{}',
    inserted_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE endpoint_packages (
    id                  UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    coordinate_key      TEXT        NOT NULL UNIQUE,
    purl_canonical      TEXT,
    primary_cpe         TEXT,
    cpes                TEXT[]      NOT NULL DEFAULT '{}',
    package_manager     TEXT        NOT NULL,
    name                TEXT        NOT NULL,
    version             TEXT,
    architecture        TEXT,
    ecosystem           TEXT,
    source_scope        TEXT        NOT NULL DEFAULT 'host',
    metadata            JSONB       NOT NULL DEFAULT '{}',
    inserted_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE endpoint_inventory_packages (
    id                  UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    scan_ref            UUID        NOT NULL DEFAULT gen_random_uuid(),
    device_uid          TEXT,
    agent_id            TEXT        NOT NULL,
    name                TEXT        NOT NULL,
    version             TEXT,
    architecture        TEXT,
    package_manager     TEXT        NOT NULL,
    ecosystem           TEXT,
    purl                TEXT,
    purl_canonical      TEXT        NOT NULL,
    endpoint_package_ref UUID       NOT NULL REFERENCES endpoint_packages(id),
    cpes                TEXT[]      NOT NULL DEFAULT '{}',
    supplier            TEXT,
    license             TEXT,
    source              TEXT,
    evidence            JSONB       NOT NULL DEFAULT '{}',
    current             BOOLEAN     NOT NULL DEFAULT FALSE,
    metadata            JSONB       NOT NULL DEFAULT '{}',
    inserted_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE endpoint_vulnerability_device_evaluations (
    device_uid              TEXT        PRIMARY KEY,
    evaluated_at            TIMESTAMPTZ NOT NULL
);

CREATE INDEX endpoint_vuln_device_evaluations_evaluated_at_idx
    ON endpoint_vulnerability_device_evaluations (evaluated_at DESC, device_uid);

CREATE TABLE endpoint_vulnerability_assessments (
    id                      UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    device_uid              TEXT        NOT NULL,
    package_identity_key    TEXT        NOT NULL,
    source_scope            TEXT        NOT NULL DEFAULT 'host',
    agent_id                TEXT,
    scan_ref                UUID,
    inventory_package_ref   UUID,
    endpoint_package_ref    UUID        NOT NULL REFERENCES endpoint_packages(id),
    cve_id                  TEXT        NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'active',
    assessment              TEXT        NOT NULL DEFAULT 'candidate',
    disposition             TEXT        NOT NULL DEFAULT 'unknown',
    authority               TEXT,
    applicability_reason    TEXT        NOT NULL,
    authority_generation    BIGINT,
    authority_as_of         TIMESTAMPTZ,
    freshness               TEXT        NOT NULL DEFAULT 'unknown',
    provider                TEXT,
    feed_key                TEXT,
    advisory_id             TEXT,
    package_type            TEXT,
    package_manager         TEXT,
    ecosystem               TEXT,
    package_namespace       TEXT,
    package_release         TEXT,
    package_name            TEXT,
    package_purl            TEXT,
    installed_version       TEXT,
    source_package          TEXT,
    source_version          TEXT,
    binary_package          TEXT,
    architecture            TEXT,
    version_scheme          TEXT,
    fixed_version           TEXT,
    severity                TEXT,
    cvss_score              DOUBLE PRECISION,
    cvss_vector             TEXT,
    kev                     BOOLEAN     NOT NULL DEFAULT FALSE,
    exploit_available       BOOLEAN     NOT NULL DEFAULT FALSE,
    evidence                JSONB       NOT NULL DEFAULT '{}',
    transition_reason       TEXT,
    metadata                JSONB       NOT NULL DEFAULT '{}',
    first_seen_at           TIMESTAMPTZ NOT NULL,
    last_seen_at            TIMESTAMPTZ NOT NULL,
    resolved_at             TIMESTAMPTZ,
    inserted_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX endpoint_vuln_assessments_identity_uidx
    ON endpoint_vulnerability_assessments (device_uid, package_identity_key, cve_id);
CREATE INDEX endpoint_vuln_assessments_last_seen_idx
    ON endpoint_vulnerability_assessments (last_seen_at);
CREATE INDEX endpoint_vuln_assessments_last_confirmed_idx
    ON endpoint_vulnerability_assessments ((metadata ->> 'last_confirmed_at'));

CREATE TABLE endpoint_inventory_current_package_counts (
    coordinate_hash     TEXT        PRIMARY KEY,
    package_manager     TEXT        NOT NULL,
    ecosystem           TEXT,
    name                TEXT        NOT NULL,
    version             TEXT,
    architecture        TEXT,
    purl_canonical      TEXT,
    cpes                TEXT[]      NOT NULL DEFAULT '{}',
    host_count          INT         NOT NULL DEFAULT 0,
    first_seen_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_seen_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE endpoint_inventory_current_cpe_counts (
    cpe                 TEXT        PRIMARY KEY,
    host_count          INT         NOT NULL DEFAULT 0,
    first_seen_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_seen_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE endpoint_inventory_package_counts_hourly (
    bucket              TIMESTAMPTZ NOT NULL,
    coordinate_hash     TEXT        NOT NULL,
    package_manager     TEXT        NOT NULL,
    ecosystem           TEXT        NOT NULL DEFAULT '',
    name                TEXT        NOT NULL,
    version             TEXT        NOT NULL DEFAULT '',
    architecture        TEXT        NOT NULL DEFAULT '',
    purl_canonical      TEXT        NOT NULL DEFAULT '',
    max_host_count      INT         NOT NULL DEFAULT 0,
    min_host_count      INT         NOT NULL DEFAULT 0,
    net_count_delta     INT         NOT NULL DEFAULT 0,
    sample_count        BIGINT      NOT NULL DEFAULT 0
);

CREATE TABLE endpoint_inventory_cpe_counts_hourly (
    bucket              TIMESTAMPTZ NOT NULL,
    cpe                 TEXT        NOT NULL,
    max_host_count      INT         NOT NULL DEFAULT 0,
    min_host_count      INT         NOT NULL DEFAULT 0,
    net_count_delta     INT         NOT NULL DEFAULT 0,
    sample_count        BIGINT      NOT NULL DEFAULT 0
);

DROP TABLE IF EXISTS gateways;
CREATE TABLE gateways (
    gateway_id           TEXT        PRIMARY KEY,
    component_id        TEXT,
    registration_source TEXT,
    status              TEXT,
    spiffe_identity     TEXT,
    first_registered    TIMESTAMPTZ,
    first_seen          TIMESTAMPTZ,
    last_seen           TIMESTAMPTZ,
    metadata            JSONB,
    created_by          TEXT,
    is_healthy          BOOLEAN,
    agent_count         INT,
    checker_count       INT,
    updated_at          TIMESTAMPTZ,
    partition_id        UUID
);

DROP TABLE IF EXISTS events;
CREATE TABLE events (
    event_timestamp TIMESTAMPTZ NOT NULL,
    specversion     TEXT,
    id              TEXT        NOT NULL,
    source          TEXT,
    type            TEXT,
    datacontenttype TEXT,
    subject         TEXT,
    remote_addr     TEXT,
    host            TEXT,
    level           INT,
    severity        TEXT,
    short_message   TEXT,
    version         TEXT,
    raw_data        TEXT,
    created_at      TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (event_timestamp, id)
);

DROP TABLE IF EXISTS ocsf_events;
CREATE TABLE ocsf_events (
    time          TIMESTAMPTZ NOT NULL,
    id            UUID        NOT NULL,
    class_uid     INT         NOT NULL,
    category_uid  INT         NOT NULL,
    type_uid      INT         NOT NULL,
    activity_id   INT         NOT NULL,
    activity_name TEXT,
    severity_id   INT,
    severity      TEXT,
    message       TEXT,
    status_id     INT,
    status        TEXT,
    status_code   TEXT,
    status_detail TEXT,
    metadata      JSONB       NOT NULL DEFAULT '{}'::jsonb,
    observables   JSONB       NOT NULL DEFAULT '[]'::jsonb,
    trace_id      TEXT,
    span_id       TEXT,
    actor         JSONB       NOT NULL DEFAULT '{}'::jsonb,
    device        JSONB       NOT NULL DEFAULT '{}'::jsonb,
    src_endpoint  JSONB       NOT NULL DEFAULT '{}'::jsonb,
    dst_endpoint  JSONB       NOT NULL DEFAULT '{}'::jsonb,
    log_name      TEXT,
    log_provider  TEXT,
    log_level     TEXT,
    log_version   TEXT,
    unmapped      JSONB       NOT NULL DEFAULT '{}'::jsonb,
    raw_data      TEXT,
    created_at    TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (time, id)
);

DROP TABLE IF EXISTS logs;
CREATE TABLE logs (
    timestamp           TIMESTAMPTZ NOT NULL,
    observed_timestamp  TIMESTAMPTZ,
    id                  UUID NOT NULL DEFAULT gen_random_uuid(),
    trace_id            TEXT,
    span_id             TEXT,
    trace_flags         INT,
    severity_text       TEXT,
    severity_number     INT,
    body                TEXT,
    event_name          TEXT,
    source              TEXT,
    service_name        TEXT,
    service_version     TEXT,
    service_instance    TEXT,
    scope_name          TEXT,
    scope_version       TEXT,
    scope_attributes    TEXT,
    attributes          TEXT,
    resource_attributes TEXT,
    created_at          TIMESTAMPTZ NOT NULL,
    ingest_identity      TEXT NOT NULL DEFAULT '',
    ingest_agent_id      TEXT NOT NULL DEFAULT '',
    ingest_partition     TEXT NOT NULL DEFAULT '',
    source_ip            TEXT,
    PRIMARY KEY (timestamp, id)
);

DROP TABLE IF EXISTS service_status;
CREATE TABLE service_status (
    timestamp    TIMESTAMPTZ NOT NULL,
    gateway_id    TEXT        NOT NULL,
    agent_id     TEXT,
    service_id   UUID,
    service_name TEXT        NOT NULL,
    service_type TEXT,
    available    BOOLEAN     NOT NULL,
    message      TEXT,
    details      TEXT,
    partition    TEXT,
    created_at   TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, gateway_id, service_name)
);

-- Plain-table stand-ins for the services/traces continuous aggregates. SRQL
-- reads them only through rollup_stats, so the fixture seeds buckets directly.
DROP TABLE IF EXISTS services_availability_5m;
CREATE TABLE services_availability_5m (
    bucket            TIMESTAMPTZ NOT NULL,
    gateway_id        TEXT        NOT NULL,
    agent_id          TEXT,
    service_name      TEXT        NOT NULL,
    service_type      TEXT,
    total_count       BIGINT      NOT NULL,
    available_count   BIGINT      NOT NULL,
    unavailable_count BIGINT      NOT NULL
);

DROP TABLE IF EXISTS traces_stats_5m;
CREATE TABLE traces_stats_5m (
    bucket          TIMESTAMPTZ      NOT NULL,
    service_name    TEXT             NOT NULL,
    total_count     BIGINT           NOT NULL,
    error_count     BIGINT           NOT NULL,
    avg_duration_ms DOUBLE PRECISION,
    p95_duration_ms DOUBLE PRECISION
);

DROP TABLE IF EXISTS spans_red_1h;
CREATE TABLE spans_red_1h (
    bucket                 TIMESTAMPTZ      NOT NULL,
    service_name           TEXT             NOT NULL,
    service_namespace      TEXT,
    deployment_environment TEXT,
    total_count            BIGINT           NOT NULL,
    error_count            BIGINT           NOT NULL,
    slow_count             BIGINT           NOT NULL,
    avg_duration_ms        DOUBLE PRECISION,
    p50_duration_ms        DOUBLE PRECISION,
    p95_duration_ms        DOUBLE PRECISION,
    max_duration_ms        DOUBLE PRECISION
);

DROP TABLE IF EXISTS logs_severity_stats_5m;
CREATE TABLE logs_severity_stats_5m (
    bucket         TIMESTAMPTZ NOT NULL,
    service_name   TEXT        NOT NULL,
    total_count    BIGINT      NOT NULL,
    fatal_count    BIGINT      NOT NULL,
    error_count    BIGINT      NOT NULL,
    warning_count  BIGINT      NOT NULL,
    info_count     BIGINT      NOT NULL,
    debug_count    BIGINT      NOT NULL
);

-- CASCADE: platform.discovered_interfaces (created at the end of this file) is a
-- view over this table, and seeding retries re-run this file over a populated schema.
DROP TABLE IF EXISTS discovered_interfaces CASCADE;
CREATE TABLE discovered_interfaces (
    timestamp       TIMESTAMPTZ NOT NULL,
    agent_id        TEXT,
    gateway_id       TEXT,
    device_ip       TEXT,
    device_id       TEXT,
    interface_uid   TEXT        NOT NULL,
    if_index        INT,
    if_name         TEXT,
    if_descr        TEXT,
    if_alias        TEXT,
    if_speed        BIGINT,
    speed_bps       BIGINT,
    mtu             INT,
    duplex          TEXT,
    if_type         INT,
    if_type_name    TEXT,
    interface_kind  TEXT,
    if_phys_address TEXT,
    ip_addresses    TEXT[],
    if_admin_status INT,
    if_oper_status  INT,
    metadata        JSONB,
    available_metrics JSONB,
    created_at      TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, device_id, interface_uid)
);

DROP TABLE IF EXISTS device_transceivers;
CREATE TABLE device_transceivers (
    id                      UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    device_uid              TEXT NOT NULL,
    if_index                INT,
    if_name                 TEXT NOT NULL,
    component_name          TEXT,
    form_factor             TEXT,
    vendor                  TEXT,
    part_number             TEXT,
    serial_number           TEXT,
    wavelength_nm           DOUBLE PRECISION,
    health                  TEXT NOT NULL DEFAULT 'no_readings',
    rx_power_dbm            DOUBLE PRECISION,
    tx_power_dbm            DOUBLE PRECISION,
    bias_ma                 DOUBLE PRECISION,
    temp_c                  DOUBLE PRECISION,
    voltage_v               DOUBLE PRECISION,
    pre_fec_ber             DOUBLE PRECISION,
    post_fec_uncorrectable  BIGINT,
    rx_low_alarm_dbm        DOUBLE PRECISION,
    rx_low_warn_dbm         DOUBLE PRECISION,
    rx_high_warn_dbm        DOUBLE PRECISION,
    rx_high_alarm_dbm       DOUBLE PRECISION,
    tx_low_alarm_dbm        DOUBLE PRECISION,
    tx_low_warn_dbm         DOUBLE PRECISION,
    tx_high_warn_dbm        DOUBLE PRECISION,
    tx_high_alarm_dbm       DOUBLE PRECISION,
    temp_high_warn_c        DOUBLE PRECISION,
    temp_high_alarm_c       DOUBLE PRECISION,
    rx_margin_db            DOUBLE PRECISION,
    tx_margin_db            DOUBLE PRECISION,
    rx_low_margin           BOOLEAN NOT NULL DEFAULT FALSE,
    rx_high_margin          BOOLEAN NOT NULL DEFAULT FALSE,
    tx_low_margin           BOOLEAN NOT NULL DEFAULT FALSE,
    tx_high_margin          BOOLEAN NOT NULL DEFAULT FALSE,
    margin_flags            TEXT[] NOT NULL DEFAULT '{}',
    lane_readings           JSONB NOT NULL DEFAULT '{}',
    source                  TEXT NOT NULL DEFAULT 'snmp',
    last_observed_at        TIMESTAMP,
    inserted_at             TIMESTAMP NOT NULL DEFAULT now(),
    updated_at              TIMESTAMP NOT NULL DEFAULT now(),
    UNIQUE (device_uid, if_name)
);

DROP TABLE IF EXISTS otel_traces;
CREATE TABLE otel_traces (
    timestamp            TIMESTAMPTZ NOT NULL,
    trace_id             TEXT,
    span_id              TEXT        NOT NULL,
    parent_span_id       TEXT,
    trace_state          TEXT,
    name                 TEXT,
    kind                 INT,
    start_time_unix_nano BIGINT,
    end_time_unix_nano   BIGINT,
    service_name         TEXT,
    service_version      TEXT,
    service_instance     TEXT,
    service_namespace    TEXT NOT NULL DEFAULT '',
    deployment_environment TEXT NOT NULL DEFAULT '',
    scope_name           TEXT,
    scope_version        TEXT,
    scope_attributes     TEXT,
    status_code          INT,
    status_message       TEXT,
    attributes           TEXT,
    resource_attributes  TEXT,
    events               TEXT,
    links                TEXT,
    dropped_attributes_count INT NOT NULL DEFAULT 0,
    dropped_events_count INT NOT NULL DEFAULT 0,
    dropped_links_count  INT NOT NULL DEFAULT 0,
    created_at           TIMESTAMPTZ NOT NULL,
    ingest_identity      TEXT NOT NULL DEFAULT '',
    ingest_agent_id      TEXT NOT NULL DEFAULT '',
    ingest_partition     TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (timestamp, trace_id, span_id)
);

DROP TABLE IF EXISTS mtr_traces;
CREATE TABLE mtr_traces (
    id              UUID        NOT NULL DEFAULT gen_random_uuid(),
    time            TIMESTAMPTZ NOT NULL,
    agent_id        TEXT        NOT NULL,
    gateway_id      TEXT,
    check_id        TEXT,
    check_name      TEXT,
    device_id       TEXT,
    target          TEXT        NOT NULL,
    target_ip       TEXT        NOT NULL,
    target_reached  BOOLEAN     NOT NULL DEFAULT FALSE,
    total_hops      INTEGER     NOT NULL DEFAULT 0,
    protocol        TEXT        NOT NULL DEFAULT 'icmp',
    ip_version      INTEGER     NOT NULL DEFAULT 4,
    packet_size     INTEGER,
    partition       TEXT,
    error           TEXT,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- TCP SYN handshake diagnostics; NULL means not reported.
    tcp_handshake_ttl        INTEGER,
    tcp_handshake_attempts   INTEGER,
    tcp_syn_sent             INTEGER,
    tcp_synack_received      INTEGER,
    tcp_rst_received         INTEGER,
    tcp_syn_unanswered       INTEGER,
    tcp_syn_drop_pct         DOUBLE PRECISION,
    tcp_syn_retransmits      INTEGER,
    tcp_answered_after_retx  INTEGER,
    tcp_ack_mismatch         INTEGER,
    tcp_synack_duplicates    INTEGER,
    tcp_handshake_rtt_min_us BIGINT,
    tcp_handshake_rtt_avg_us BIGINT,
    tcp_handshake_rtt_max_us BIGINT,
    tcp_server_response_us   BIGINT,
    PRIMARY KEY (time, id)
);

DROP TABLE IF EXISTS otel_metrics;
CREATE TABLE otel_metrics (
    timestamp        TIMESTAMPTZ NOT NULL,
    trace_id         TEXT,
    span_id          TEXT,
    service_name     TEXT,
    span_name        TEXT,
    span_kind        TEXT,
    duration_ms      FLOAT8,
    duration_seconds FLOAT8,
    metric_type      TEXT,
    http_method      TEXT,
    http_route       TEXT,
    http_status_code TEXT,
    grpc_service     TEXT,
    grpc_method      TEXT,
    grpc_status_code TEXT,
    is_slow          BOOLEAN,
    component        TEXT,
    level            TEXT,
    unit             TEXT,
    created_at       TIMESTAMPTZ NOT NULL,
    ingest_identity      TEXT NOT NULL DEFAULT '',
    ingest_agent_id      TEXT NOT NULL DEFAULT '',
    ingest_partition     TEXT NOT NULL DEFAULT '',
    PRIMARY KEY (timestamp, span_name, service_name, span_id)
);

DROP TABLE IF EXISTS timeseries_metrics;
CREATE TABLE timeseries_metrics (
    timestamp        TIMESTAMPTZ NOT NULL,
    gateway_id        TEXT        NOT NULL,
    agent_id         TEXT,
    series_key       TEXT        NOT NULL,
    metric_name      TEXT        NOT NULL,
    metric_type      TEXT        NOT NULL,
    device_id        TEXT,
    value            FLOAT8      NOT NULL,
    unit             TEXT,
    tags             JSONB,
    partition        TEXT,
    scale            FLOAT8,
    is_delta         BOOLEAN,
    target_device_ip TEXT,
    if_index         INT,
    metadata         JSONB,
    created_at       TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, gateway_id, series_key)
);

DROP TABLE IF EXISTS timeseries_metrics_hourly;
CREATE TABLE timeseries_metrics_hourly (
    bucket       TIMESTAMPTZ NOT NULL,
    device_id    TEXT,
    metric_type  TEXT        NOT NULL,
    metric_name  TEXT        NOT NULL,
    avg_value    FLOAT8,
    min_value    FLOAT8,
    max_value    FLOAT8,
    sample_count BIGINT      NOT NULL,
    PRIMARY KEY (bucket, device_id, metric_type, metric_name)
);

DROP TABLE IF EXISTS cpu_metrics;
CREATE TABLE cpu_metrics (
    timestamp     TIMESTAMPTZ NOT NULL,
    gateway_id     TEXT        NOT NULL,
    agent_id      TEXT,
    host_id       TEXT,
    core_id       INT,
    usage_percent FLOAT8,
    frequency_hz  FLOAT8,
    label         TEXT,
    cluster       TEXT,
    device_id     TEXT,
    partition     TEXT,
    created_at    TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, gateway_id, core_id)
);

DROP TABLE IF EXISTS disk_metrics;
CREATE TABLE disk_metrics (
    timestamp       TIMESTAMPTZ NOT NULL,
    gateway_id       TEXT,
    agent_id        TEXT,
    host_id         TEXT,
    mount_point     TEXT,
    device_name     TEXT,
    total_bytes     BIGINT,
    used_bytes      BIGINT,
    available_bytes BIGINT,
    usage_percent   FLOAT8,
    device_id       TEXT,
    partition       TEXT,
    created_at      TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, gateway_id, mount_point)
);

DROP TABLE IF EXISTS memory_metrics;
CREATE TABLE memory_metrics (
    timestamp       TIMESTAMPTZ NOT NULL,
    gateway_id       TEXT,
    agent_id        TEXT,
    host_id         TEXT,
    total_bytes     BIGINT,
    used_bytes      BIGINT,
    available_bytes BIGINT,
    usage_percent   FLOAT8,
    device_id       TEXT,
    partition       TEXT,
    created_at      TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (timestamp, gateway_id)
);

DROP TABLE IF EXISTS alerts;
CREATE TABLE alerts (
    id                   UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    title                TEXT        NOT NULL,
    description          TEXT,
    severity             TEXT        NOT NULL DEFAULT 'warning',
    status               TEXT        NOT NULL DEFAULT 'pending',
    source_type          TEXT,
    source_id            TEXT,
    service_check_id     UUID,
    device_uid           TEXT,
    agent_uid            TEXT,
    event_id             UUID,
    event_time           TIMESTAMPTZ,
    metric_name          TEXT,
    metric_value         FLOAT8,
    threshold_value      FLOAT8,
    comparison           TEXT,
    triggered_at         TIMESTAMPTZ,
    acknowledged_at      TIMESTAMPTZ,
    acknowledged_by      TEXT,
    resolved_at          TIMESTAMPTZ,
    resolved_by          TEXT,
    resolution_note      TEXT,
    escalated_at         TIMESTAMPTZ,
    escalation_level     BIGINT      DEFAULT 0,
    escalation_reason    TEXT,
    notification_count   BIGINT      DEFAULT 0,
    last_notification_at TIMESTAMPTZ,
    suppressed_until     TIMESTAMPTZ,
    snooze_until         TIMESTAMPTZ,
    metadata             JSONB       DEFAULT '{}',
    tags                 TEXT[]      DEFAULT '{}',
    created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

DROP TABLE IF EXISTS virtualization_identity_aliases;
DROP TABLE IF EXISTS virtualization_storage_systems;
DROP TABLE IF EXISTS virtualization_network_interfaces;
DROP TABLE IF EXISTS virtualization_host_disks;
DROP TABLE IF EXISTS virtualization_datastores;
DROP TABLE IF EXISTS virtualization_guests;
DROP TABLE IF EXISTS virtualization_hosts;
DROP TABLE IF EXISTS virtualization_clusters;

CREATE TABLE virtualization_clusters (
    id           UUID        PRIMARY KEY,
    provider     TEXT        NOT NULL,
    provider_ref TEXT        NOT NULL,
    name         TEXT        NOT NULL,
    status       TEXT,
    version      TEXT,
    metadata     JSONB       NOT NULL DEFAULT '{}',
    observed_at  TIMESTAMPTZ,
    inserted_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_hosts (
    id                 UUID        PRIMARY KEY,
    provider           TEXT        NOT NULL,
    provider_ref       TEXT        NOT NULL,
    cluster_id         UUID        REFERENCES virtualization_clusters(id),
    device_uid         TEXT        REFERENCES public.ocsf_devices(uid),
    name               TEXT        NOT NULL,
    status             TEXT,
    version            TEXT,
    cpu_ratio          FLOAT8,
    memory_used_bytes  BIGINT,
    memory_total_bytes BIGINT,
    uptime_seconds     BIGINT,
    metadata           JSONB       NOT NULL DEFAULT '{}',
    observed_at        TIMESTAMPTZ,
    inserted_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_guests (
    id                 UUID        PRIMARY KEY,
    provider           TEXT        NOT NULL,
    provider_ref       TEXT        NOT NULL,
    host_id            UUID        REFERENCES virtualization_hosts(id),
    device_uid         TEXT        REFERENCES public.ocsf_devices(uid),
    name               TEXT,
    guest_type         TEXT        NOT NULL,
    vmid               BIGINT,
    status             TEXT,
    cpu_ratio          FLOAT8,
    memory_used_bytes  BIGINT,
    memory_total_bytes BIGINT,
    disk_used_bytes    BIGINT,
    disk_total_bytes   BIGINT,
    uptime_seconds     BIGINT,
    metadata           JSONB       NOT NULL DEFAULT '{}',
    observed_at        TIMESTAMPTZ,
    inserted_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_datastores (
    id              UUID        PRIMARY KEY,
    provider        TEXT        NOT NULL,
    provider_ref    TEXT        NOT NULL,
    cluster_id      UUID        REFERENCES virtualization_clusters(id),
    host_id         UUID        REFERENCES virtualization_hosts(id),
    name            TEXT        NOT NULL,
    storage_type    TEXT,
    content         TEXT,
    active          BOOLEAN,
    enabled         BOOLEAN,
    shared          BOOLEAN,
    used_bytes      BIGINT,
    available_bytes BIGINT,
    total_bytes     BIGINT,
    metadata        JSONB       NOT NULL DEFAULT '{}',
    observed_at     TIMESTAMPTZ,
    inserted_at     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_host_disks (
    id           UUID        PRIMARY KEY,
    provider     TEXT        NOT NULL,
    provider_ref TEXT        NOT NULL,
    host_id      UUID        NOT NULL REFERENCES virtualization_hosts(id),
    device_uid   TEXT        REFERENCES public.ocsf_devices(uid),
    path         TEXT,
    by_id        TEXT,
    disk_type    TEXT,
    vendor       TEXT,
    model        TEXT,
    health       TEXT,
    size_bytes   BIGINT,
    wearout      INT,
    usage        TEXT,
    metadata     JSONB       NOT NULL DEFAULT '{}',
    observed_at  TIMESTAMPTZ,
    inserted_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_network_interfaces (
    id             UUID        PRIMARY KEY,
    provider       TEXT        NOT NULL,
    provider_ref   TEXT        NOT NULL,
    host_id        UUID        NOT NULL REFERENCES virtualization_hosts(id),
    guest_id       UUID        REFERENCES virtualization_guests(id),
    guest_provider_ref TEXT,
    device_uid     TEXT        REFERENCES public.ocsf_devices(uid),
    name           TEXT        NOT NULL,
    interface_type TEXT,
    active         BOOLEAN,
    exists         BOOLEAN,
    method         TEXT,
    method6        TEXT,
    address        TEXT,
    cidr           TEXT,
    gateway        TEXT,
    bridge_ports   TEXT,
    vlan_id        INT,
    mac_address    TEXT,
    ip_addresses   TEXT[]      NOT NULL DEFAULT '{}',
    source         TEXT,
    metadata       JSONB       NOT NULL DEFAULT '{}',
    observed_at    TIMESTAMPTZ,
    inserted_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE virtualization_storage_systems (
    id                  UUID        PRIMARY KEY,
    provider            TEXT        NOT NULL,
    provider_ref        TEXT        NOT NULL,
    cluster_id          UUID        REFERENCES virtualization_clusters(id),
    host_id             UUID        REFERENCES virtualization_hosts(id),
    name                TEXT        NOT NULL,
    storage_system_type TEXT        NOT NULL,
    health              TEXT,
    status              TEXT,
    metadata            JSONB       NOT NULL DEFAULT '{}',
    observed_at         TIMESTAMPTZ,
    inserted_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Legacy-to-v3 identity aliases. SRQL hides a legacy row whose alias is
-- resolved or ambiguous and whose v3 target row exists.
CREATE TABLE virtualization_identity_aliases (
    id                      UUID        PRIMARY KEY,
    provider                TEXT        NOT NULL,
    resource_kind           TEXT        NOT NULL,
    legacy_provider_ref     TEXT        NOT NULL,
    target_provider_ref     TEXT,
    status                  TEXT        NOT NULL DEFAULT 'unresolved',
    reason                  TEXT,
    candidate_provider_refs TEXT[]      NOT NULL DEFAULT '{}',
    metadata                JSONB       NOT NULL DEFAULT '{}',
    inserted_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (provider, resource_kind, legacy_provider_ref)
);

-- Device identity correlation for log lookups.
--
-- `in:logs device_id:"..."` correlates a device through THREE relations, all
-- schema-qualified by the engine (rust/srql/src/query/logs/metadata.rs):
-- platform.ocsf_devices, platform.device_identifiers and
-- platform.discovered_interfaces. Only the first was exposed, so the statement
-- failed to plan and the whole query errored:
--
--   ERROR srql::server: srql query failed
--     error=Internal(relation "platform.device_identifiers" does not exist)
--
-- The fixture role's search_path is "$user", public, so tables in this file live
-- in public and platform is reached through views -- exactly as ocsf_devices
-- does above. device_identifiers has no fixture table at all, so it is created
-- here first. Its column set mirrors the production table; only the three
-- columns the engine reads are NOT NULL.
--
-- CASCADE on the drop: the view below depends on the table, and the harness
-- re-runs this file over a populated schema.
DROP TABLE IF EXISTS device_identifiers CASCADE;

CREATE TABLE device_identifiers (
    id                  BIGSERIAL   PRIMARY KEY,
    device_id           TEXT        NOT NULL,
    identifier_type     TEXT        NOT NULL,
    identifier_value    TEXT        NOT NULL,
    partition           TEXT,
    confidence          TEXT,
    source              TEXT,
    first_seen          TIMESTAMPTZ,
    last_seen           TIMESTAMPTZ,
    verified            BOOLEAN,
    metadata            JSONB
);

CREATE OR REPLACE VIEW platform.device_identifiers AS
    SELECT * FROM public.device_identifiers;

CREATE OR REPLACE VIEW platform.discovered_interfaces AS
    SELECT * FROM public.discovered_interfaces;

-- Canonical source-fact disagreements. Diesel selects every column in
-- rust/srql/src/schema.rs; without this table a device query is fine but
-- `in:source_fact_disagreements` fails the same way ocsf_devices did
-- before its platform view existed.
DROP TABLE IF EXISTS source_fact_disagreements CASCADE;

CREATE TABLE source_fact_disagreements (
    id                      UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    device_uid              TEXT        NOT NULL,
    fact_key                TEXT        NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'open',
    compare_signature       TEXT        NOT NULL,
    "values"                JSONB       NOT NULL DEFAULT '{}'::jsonb,
    configuration_conflict  BOOLEAN     NOT NULL DEFAULT FALSE,
    first_detected_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_detected_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    cleared_at              TIMESTAMPTZ,
    dismissed_at            TIMESTAMPTZ,
    metadata                JSONB       NOT NULL DEFAULT '{}'::jsonb,
    inserted_at             TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE VIEW platform.source_fact_disagreements AS
    SELECT * FROM public.source_fact_disagreements;

-- Identity reconciliation diagnostics (GitHub #4229).
--
-- Five SRQL entities read from four tables. `device_identifiers` already exists
-- above for the logs correlation path; the rest are created here, in public with
-- a platform view, exactly as everything else in this file is.
--
-- `device_interface_macs` is not itself an SRQL entity. It is joined by
-- `in:device_identifiers` to decide `matches_current_facts`: a MAC identifier is
-- corroborated when the owner reports it either as its current `mac` column OR on
-- one of its interfaces. Without this table that projection silently reports
-- every interface-only MAC as historical.
DROP TABLE IF EXISTS merge_audit CASCADE;

CREATE TABLE merge_audit (
    event_id            UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    from_device_id      TEXT        NOT NULL,
    to_device_id        TEXT        NOT NULL,
    reason              TEXT,
    confidence_score    NUMERIC,
    source              TEXT,
    details             JSONB       DEFAULT '{}'::jsonb,
    created_at          TIMESTAMPTZ
);

CREATE OR REPLACE VIEW platform.merge_audit AS
    SELECT * FROM public.merge_audit;

DROP TABLE IF EXISTS device_revival_audit CASCADE;

CREATE TABLE device_revival_audit (
    event_id                BIGSERIAL   PRIMARY KEY,
    device_uid              TEXT        NOT NULL,
    previous_deleted_at     TIMESTAMPTZ NOT NULL,
    previous_deleted_by     TEXT,
    previous_deleted_reason TEXT,
    revived_at              TIMESTAMPTZ NOT NULL,
    revived_by_application  TEXT
);

CREATE OR REPLACE VIEW platform.device_revival_audit AS
    SELECT * FROM public.device_revival_audit;

DROP TABLE IF EXISTS deleted_device_sightings CASCADE;

CREATE TABLE deleted_device_sightings (
    id                    UUID      PRIMARY KEY,
    device_uid            TEXT      NOT NULL REFERENCES public.ocsf_devices(uid) ON DELETE CASCADE,
    observer_kind         TEXT      NOT NULL,
    observer_ref          TEXT      NOT NULL,
    address               TEXT,
    hostname              TEXT,
    mac                   TEXT,
    first_seen_at         TIMESTAMP NOT NULL,
    last_seen_at          TIMESTAMP NOT NULL,
    seen_count            BIGINT    NOT NULL,
    acknowledged_at       TIMESTAMP,
    acknowledged_by       TEXT,
    acknowledged_hostname TEXT,
    acknowledged_mac      TEXT,
    acknowledged          BOOLEAN   GENERATED ALWAYS AS (
        acknowledged_at IS NOT NULL
        AND acknowledged_hostname IS NOT DISTINCT FROM hostname
        AND acknowledged_mac IS NOT DISTINCT FROM mac
    ) STORED NOT NULL,
    UNIQUE (device_uid, observer_kind, observer_ref)
);

CREATE OR REPLACE VIEW platform.deleted_device_sightings AS
    SELECT * FROM public.deleted_device_sightings;

DROP TABLE IF EXISTS device_interface_macs CASCADE;

CREATE TABLE device_interface_macs (
    device_id   TEXT        NOT NULL,
    mac         TEXT        NOT NULL,
    partition   TEXT,
    first_seen  TIMESTAMPTZ,
    last_seen   TIMESTAMPTZ,
    PRIMARY KEY (device_id, mac)
);

CREATE OR REPLACE VIEW platform.device_interface_macs AS
    SELECT * FROM public.device_interface_macs;

DROP TABLE IF EXISTS identity_reconciliation_runs CASCADE;

CREATE TABLE identity_reconciliation_runs (
    run_id                      UUID        PRIMARY KEY,
    started_at                  TIMESTAMPTZ NOT NULL,
    completed_at                TIMESTAMPTZ,
    duration_ms                 BIGINT,
    status                      TEXT        NOT NULL,
    error_summary               TEXT,
    duplicate_identifier_count  INT         NOT NULL DEFAULT 0,
    duplicate_components        INT         NOT NULL DEFAULT 0,
    mergeable_components        INT         NOT NULL DEFAULT 0,
    blocked_components          INT         NOT NULL DEFAULT 0,
    blocked_devices             INT         NOT NULL DEFAULT 0,
    largest_blocked_component   INT         NOT NULL DEFAULT 0,
    merges                      INT         NOT NULL DEFAULT 0,
    errors                      INT         NOT NULL DEFAULT 0,
    max_merges_configured       INT,
    merge_cap_reached           BOOLEAN     NOT NULL DEFAULT FALSE,
    blocked_component_devices   JSONB       NOT NULL DEFAULT '[]'::jsonb,
    trigger                     TEXT        NOT NULL DEFAULT 'scheduled',
    job_schedule_id             BIGINT,
    blocked_merges              INT         NOT NULL DEFAULT 0,
    blocked_unchanged           INT         NOT NULL DEFAULT 0,
    succession_merges           INT         NOT NULL DEFAULT 0,
    succession_reviews          INT         NOT NULL DEFAULT 0,
    successions_skipped         INT         NOT NULL DEFAULT 0,
    successions_deferred        INT         NOT NULL DEFAULT 0,
    max_successions_configured  INT
);

CREATE OR REPLACE VIEW platform.identity_reconciliation_runs AS
    SELECT * FROM public.identity_reconciliation_runs;

DROP TABLE IF EXISTS identity_decisions CASCADE;

CREATE TABLE identity_decisions (
    id                UUID        PRIMARY KEY,
    decision_kind     TEXT        NOT NULL,
    reason            TEXT        NOT NULL,
    device_uids       TEXT[]      NOT NULL,
    subject           TEXT,
    decision_key      TEXT        NOT NULL UNIQUE,
    source            TEXT,
    evidence          JSONB       NOT NULL DEFAULT '{}'::jsonb,
    occurrence_count  BIGINT      NOT NULL DEFAULT 1,
    first_decided_at  TIMESTAMPTZ NOT NULL,
    last_decided_at   TIMESTAMPTZ NOT NULL,
    inserted_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE VIEW platform.identity_decisions AS
    SELECT * FROM public.identity_decisions;

DROP TABLE IF EXISTS identity_deduplication_tasks CASCADE;

CREATE TABLE identity_deduplication_tasks (
    id                  UUID        PRIMARY KEY,
    candidate_key       TEXT        NOT NULL UNIQUE,
    device_uids         TEXT[]      NOT NULL,
    category            TEXT        NOT NULL,
    last_decision_kind  TEXT        NOT NULL,
    last_reason         TEXT        NOT NULL,
    evidence            JSONB       NOT NULL DEFAULT '{}'::jsonb,
    status              TEXT        NOT NULL DEFAULT 'open',
    occurrence_count    BIGINT      NOT NULL DEFAULT 1,
    opened_at           TIMESTAMPTZ NOT NULL,
    last_decided_at     TIMESTAMPTZ NOT NULL,
    resolved_at         TIMESTAMPTZ,
    resolved_by         TEXT,
    merged_into         TEXT,
    resolution_note     TEXT,
    inserted_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE VIEW platform.identity_deduplication_tasks AS
    SELECT * FROM public.identity_deduplication_tasks;

DROP TABLE IF EXISTS public.anomaly_episodes CASCADE;
CREATE TABLE public.anomaly_episodes (
    episode_uid TEXT PRIMARY KEY, finding_uid TEXT, device_uid TEXT,
    detector TEXT, metric_name TEXT, metric_class TEXT, if_index BIGINT,
    status TEXT, severity_id BIGINT, peak_severity_id BIGINT,
    opened_at TIMESTAMP, last_seen_at TIMESTAMP, cleared_at TIMESTAMP,
    effect_size FLOAT8, peak_score FLOAT8, clear_reason TEXT,
    occurrence_count BIGINT, reopen_count BIGINT, producer_version TEXT,
    last_transition TEXT, last_payload JSONB
);
CREATE OR REPLACE VIEW platform.anomaly_episodes AS SELECT * FROM public.anomaly_episodes;

DROP TABLE IF EXISTS public.anomaly_transitions CASCADE;
CREATE TABLE public.anomaly_transitions (
    id BIGINT PRIMARY KEY, episode_uid TEXT, device_uid TEXT, detector TEXT,
    metric_name TEXT, if_index BIGINT, observed_at TIMESTAMP,
    transition TEXT, reason TEXT, evidence JSONB, producer_uid TEXT
);
CREATE OR REPLACE VIEW platform.anomaly_transitions AS SELECT * FROM public.anomaly_transitions;

DROP TABLE IF EXISTS public.network_config_stanzas CASCADE;
DROP TABLE IF EXISTS public.network_config_captures CASCADE;
DROP TABLE IF EXISTS public.network_config_compliance_results CASCADE;
DROP TABLE IF EXISTS public.network_config_revisions CASCADE;
DROP TABLE IF EXISTS public.ncm_executions CASCADE;

CREATE OR REPLACE FUNCTION public.ncm_scrub_searchable(input TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
STRICT
AS $fn$
  WITH base AS (
    SELECT
      regexp_replace(
        regexp_replace(
          regexp_replace(
            regexp_replace(
              regexp_replace(
                regexp_replace(
                  regexp_replace(
                    regexp_replace(
                      regexp_replace(
                        regexp_replace(
                          regexp_replace(
                            regexp_replace(
                              regexp_replace(
                                input,
                                '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
                                '<redacted>',
                                'g'
                              ),
                              '^([[:blank:]]*snmp-server[[:blank:]]+community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                              '\1<redacted>', 'gin'
                            ),
                            '^([[:blank:]]*snmp-server[[:blank:]]+host[[:blank:]]+[^[:space:]]+(?:[[:blank:]]+vrf[[:blank:]]+[^[:space:]]+)?(?:[[:blank:]]+(?:traps|informs))?(?:[[:blank:]]+version[[:blank:]]+(?:1|2c))?[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                            '\1<redacted>', 'gin'
                          ),
                          '^([[:blank:]]*enable[[:blank:]]+(?:secret|password)(?:[[:blank:]]+(?:level[[:blank:]]+[0-9]+|0|5|7|8|9|md5|sha256|sha512|scrypt))*[[:blank:]]+).*$',
                          '\1<redacted>', 'gin'
                        ),
                        '^([[:blank:]]*username[[:blank:]]+[^[:space:]]+.*?\y(?:secret|password)(?:[[:blank:]]+(?:0|5|7|8|9|md5|sha256|sha512|scrypt))?[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                        '\1<redacted>', 'gin'
                      ),
                      '(\y(?:ntp[[:blank:]]+authentication-key|message-digest-key)[[:blank:]]+[0-9]+[[:blank:]]+(?:md5|sha1|sha-1|sha256|sha-256|sha512|sha-512|hmac-md5|hmac-sha-1|hmac-sha-256|hmac-sha1|hmac-sha2-256|cmac-aes-128)[[:blank:]]+(?:(?:0|5|6|7|8|9)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                      '\1<redacted>', 'gin'
                    ),
                    '(\yauthentication[[:blank:]]+text[[:blank:]]+(?:(?:0|7)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                    '\1<redacted>', 'gin'
                  ),
                  '^([[:blank:]]*(?:set[[:blank:]]+)?(?:service[[:blank:]]+)?snmp[[:blank:]]+community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]{;]+)',
                  '\1<redacted>', 'gin'
                ),
                '^([[:blank:]]*community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]{;]+)(?=[[:blank:]]*\{)',
                '\1<redacted>', 'gin'
              ),
              '(\y(?:encrypted-password|plaintext-password|area-password|domain-password|hello-password|lsp-password|pre-shared-key|shared-secret|authentication-key|key-string|passphrase|password|secret)[[:blank:]]+(?:(?:0|5|6|7|8|9|md5|sha256|sha512|scrypt)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
              '\1<redacted>', 'gin'
            ),
            '(\y(?:tacacs-server|radius-server|server|ntp|authentication|host|peer).*?\ykey[[:blank:]]+(?:(?:0|6|7)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
            '\1<redacted>', 'gin'
          ),
          '^([[:blank:]]*key[[:blank:]]+(?:(?:0|5|6|7|8|9)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
          '\1<redacted>', 'gin'
        ),
        '(\y(?:password|secret|passphrase|pre-shared-key|preshared-key|private-key|shared-secret|wpa-pre-shared-key|wpa2-pre-shared-key|authentication-password|encryption-password)=)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
        '\1<redacted>', 'gin'
      ) AS s
  )
  SELECT
    CASE
      WHEN base.s ~* ('(?:^|' || chr(10) || ')[[:blank:]]*/snmp[[:blank:]]+community(?:[[:space:]]|$)') THEN
        COALESCE(
          (
            WITH lines AS (
              SELECT
                ordinality AS ln,
                line,
                max(CASE WHEN line ~ '^[[:blank:]]*/' THEN ordinality END) OVER (ORDER BY ordinality) AS sec_ln
              FROM unnest(string_to_array(base.s, chr(10))) WITH ORDINALITY AS t(line, ordinality)
            ),
            sections AS (
              SELECT
                ln,
                line,
                first_value(line) OVER (PARTITION BY sec_ln ORDER BY ln) AS sec_hdr
              FROM lines
            )
            SELECT string_agg(
              CASE
                WHEN sec_hdr ~* '^[[:blank:]]*/snmp[[:blank:]]+community(?:[[:space:]]|$)' THEN
                  regexp_replace(line, '(\yname=)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)', '\1<redacted>', 'gi')
                ELSE line
              END,
              chr(10) ORDER BY ln
            )
            FROM sections
          ),
          ''
        )
      ELSE base.s
    END
  FROM base;
$fn$;

CREATE TABLE public.network_config_revisions (
    id               UUID PRIMARY KEY,
    device_uid       TEXT NOT NULL,
    source           TEXT NOT NULL,
    config_kind      TEXT NOT NULL,
    retrieved_at     TIMESTAMPTZ NOT NULL,
    last_verified_at TIMESTAMPTZ,
    content_hash     TEXT NOT NULL,
    body             TEXT NOT NULL,
    body_searchable  TEXT GENERATED ALWAYS AS (public.ncm_scrub_searchable(body)) STORED,
    parser_version   TEXT NOT NULL DEFAULT 'network_config_v2',
    vendor_syntax    TEXT NOT NULL DEFAULT 'cisco_ios',
    stanza_count     INTEGER NOT NULL DEFAULT 0
);
CREATE OR REPLACE VIEW platform.network_config_revisions AS SELECT * FROM public.network_config_revisions;

CREATE TABLE public.network_config_captures (
    id                   UUID PRIMARY KEY,
    device_uid           TEXT NOT NULL,
    config_kind          TEXT NOT NULL,
    source               TEXT NOT NULL,
    revision_id          UUID NOT NULL REFERENCES public.network_config_revisions(id) ON DELETE CASCADE,
    previous_revision_id UUID REFERENCES public.network_config_revisions(id) ON DELETE SET NULL,
    captured_at          TIMESTAMPTZ NOT NULL,
    changed              BOOLEAN NOT NULL DEFAULT TRUE,
    lines_added          INTEGER NOT NULL DEFAULT 0,
    lines_removed        INTEGER NOT NULL DEFAULT 0
);
CREATE OR REPLACE VIEW platform.network_config_captures AS SELECT * FROM public.network_config_captures;

CREATE TABLE public.network_config_stanzas (
    id                UUID PRIMARY KEY,
    revision_id       UUID NOT NULL REFERENCES public.network_config_revisions(id) ON DELETE CASCADE,
    device_uid        TEXT NOT NULL,
    stanza_kind       TEXT NOT NULL,
    stanza_key        TEXT NOT NULL,
    parent_stanza_key TEXT,
    ordinal           INTEGER NOT NULL DEFAULT 0,
    line_start        INTEGER NOT NULL,
    line_end          INTEGER NOT NULL,
    body_hash         TEXT NOT NULL,
    body              TEXT NOT NULL,
    body_searchable   TEXT GENERATED ALWAYS AS (public.ncm_scrub_searchable(body)) STORED,
    facts             JSONB NOT NULL DEFAULT '{}'::jsonb
);
CREATE OR REPLACE VIEW platform.network_config_stanzas AS SELECT * FROM public.network_config_stanzas;

CREATE TABLE public.network_config_compliance_results (
    id           UUID PRIMARY KEY,
    pack_id      UUID NOT NULL,
    pack_name    TEXT NOT NULL,
    device_uid   TEXT NOT NULL,
    revision_id  UUID NOT NULL REFERENCES public.network_config_revisions(id) ON DELETE CASCADE,
    status       TEXT NOT NULL,
    passed_count INTEGER NOT NULL DEFAULT 0,
    failed_count INTEGER NOT NULL DEFAULT 0,
    findings     JSONB NOT NULL DEFAULT '[]'::jsonb,
    evaluated_at TIMESTAMPTZ NOT NULL
);
CREATE OR REPLACE VIEW platform.network_config_compliance_results AS SELECT * FROM public.network_config_compliance_results;

CREATE TABLE public.ncm_executions (
    id                  UUID PRIMARY KEY,
    kind                TEXT NOT NULL,
    state               TEXT NOT NULL,
    target_query        TEXT NOT NULL,
    vendor_syntax       TEXT,
    canary_count        INTEGER NOT NULL DEFAULT 1,
    max_concurrency     INTEGER NOT NULL DEFAULT 4,
    rollback_on_failure BOOLEAN NOT NULL DEFAULT FALSE,
    started_at          TIMESTAMPTZ,
    completed_at        TIMESTAMPTZ,
    error_summary       TEXT,
    inserted_at         TIMESTAMPTZ NOT NULL
);
CREATE OR REPLACE VIEW platform.ncm_executions AS SELECT * FROM public.ncm_executions;
