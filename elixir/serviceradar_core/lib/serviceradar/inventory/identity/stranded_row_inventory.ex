defmodule ServiceRadar.Inventory.Identity.StrandedRowInventory do
  @moduledoc """
  Explicit, hand-declared inventory of device-keyed tables in `platform.*`.

  `reassignable_entries/0` lists eligible targets for the planned repair job
  (`IdentityStrandedRowRepair`, design D8). Inferring targets from column names
  could rewrite deliberately historical references.

  Every entry declares:

    * `table` - schema-qualified table name (`"platform.<name>"`), unique across
      the inventory.
    * `device_columns` - non-empty list of column names carrying the device
      identity reference.
    * `keyset_column` - primary/keyset column (or ordered composite key column
      list) used to paginate `:reassign` tables during repair; `nil` for `:leave`
      and `:cannot_reassign` tables.
    * `disposition` - `:reassign`, `:leave`, or `:cannot_reassign`.
    * `conflict_strategy` - merge conflict/dedup strategy matching
      `ServiceRadar.Inventory.Identity.Reassignments` (and delegated handlers)
      for `:reassign` tables; `nil` for `:leave` and `:cannot_reassign` tables.
    * `reason` - concise justification for the table disposition.

  `platform.ocsf_devices` is included as `:cannot_reassign` because its
  self-referential `management_device_id` column links to another device record
  and is resolved directly by the SNMP compiler rather than repointed by generic
  stranded-row repair. Non-identity columns such as counts, flags, OAuth
  device-flow identifiers, and numeric ordinals
  (`exposure_reconciliation_checks.device_ord`) are excluded.
  """

  @enforce_keys [:table, :device_columns, :disposition, :reason]
  defstruct [
    :table,
    :device_columns,
    :keyset_column,
    :disposition,
    :conflict_strategy,
    :reason
  ]

  @typedoc "How stranded-row repair treats a device-keyed table."
  @type disposition :: :reassign | :leave | :cannot_reassign

  @typedoc "Conflict and deduplication contract for a `:reassign` table."
  @type conflict_strategy ::
          :direct_update
          | :drop_duplicate_for_survivor
          | :drop_duplicate_with_target_key
          | :fold_alias_state
          | :stateful_alert_group_key
          | :newest_wins_upsert
          | :anchor_guarded_update
          | :endpoint_inventory_move

  @typedoc "Primary or composite keyset column declaration for pagination."
  @type keyset_column :: String.t() | [String.t()] | nil

  @typedoc "A single declared device-keyed table entry."
  @type t :: %__MODULE__{
          table: String.t(),
          device_columns: [String.t()],
          keyset_column: keyset_column(),
          disposition: disposition(),
          conflict_strategy: conflict_strategy() | nil,
          reason: String.t()
        }

  @typedoc "Validation errors returned by `validate_table_selection/1`."
  @type selection_error ::
          :empty_selection
          | {:invalid_table_name, term()}
          | {:unknown_table, String.t()}
          | {:not_reassignable, String.t(), disposition(), String.t()}

  @conflict_strategies [
    :direct_update,
    :drop_duplicate_for_survivor,
    :drop_duplicate_with_target_key,
    :fold_alias_state,
    :stateful_alert_group_key,
    :newest_wins_upsert,
    :anchor_guarded_update,
    :endpoint_inventory_move
  ]

  @raw_entries [
    # -----------------------------------------------------------------------
    # :reassign (24 tables — matches Reassignments.reassigned_tables/0 order;
    # stateful_alert_rule_states MUST precede alerts)
    # -----------------------------------------------------------------------
    %{
      table: "platform.device_identifiers",
      device_columns: ["device_id"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Live device identifiers move to the canonical survivor during merge."
    },
    %{
      table: "platform.device_identifier_archive",
      device_columns: ["device_id"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason:
        "Archived identifiers follow the device so source-authority checks still apply to the survivor."
    },
    %{
      table: "platform.device_source_observations",
      device_columns: ["device_id"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Active source observations follow the canonical survivor during merge."
    },
    %{
      table: "platform.service_checks",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Configured service checks stay attached to the canonical survivor."
    },
    %{
      table: "platform.stateful_alert_rule_states",
      device_columns: ["group_key", "group_values"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :stateful_alert_group_key,
      reason:
        "Stateful alert snapshots rewrite device_id segments before alerts move, dropping survivor collisions and resolving orphaned alerts."
    },
    %{
      table: "platform.alerts",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason:
        "Alerts follow the canonical survivor after stateful alert rule states are reconciled."
    },
    %{
      table: "platform.ocsf_agents",
      device_columns: ["device_uid"],
      keyset_column: "uid",
      disposition: :reassign,
      conflict_strategy: :anchor_guarded_update,
      reason:
        "Agent links follow the survivor unless AgentAnchor rejects a conflicting behavioral anchor."
    },
    %{
      table: "platform.device_agent_availability",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_for_survivor,
      reason:
        "Per-agent availability moves to the survivor, dropping duplicate (device_uid, agent_id) rows in favor of the survivor."
    },
    %{
      table: "platform.device_availability_evidence",
      device_columns: ["device_uid"],
      keyset_column: ["device_uid", "source_kind", "source_instance", "reporter_agent_id"],
      disposition: :reassign,
      conflict_strategy: :newest_wins_upsert,
      reason:
        "Availability evidence moves to the survivor via delete-and-upsert keeping whichever observation has the newer observed_at."
    },
    %{
      table: "platform.device_composite_check_results",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_for_survivor,
      reason:
        "Composite check verdicts move to the survivor, dropping duplicate (device_uid, check_id) rows in favor of the survivor."
    },
    %{
      table: "platform.declarative_check_instances",
      device_columns: ["device_uid", "target_key"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_with_target_key,
      reason:
        "Declarative check instances rewrite device_uid and target_key, dropping survivor collisions on (check_id, target_key)."
    },
    %{
      table: "platform.declarative_check_edge_observations",
      device_columns: ["device_uid", "target_key"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_with_target_key,
      reason:
        "Declarative check edge observations rewrite device_uid and target_key, dropping survivor collisions on (check_id, node_id, target_key, agent_id)."
    },
    %{
      table: "platform.device_alias_states",
      device_columns: ["device_id"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :fold_alias_state,
      reason:
        "Alias states move to the survivor when unique; colliding aliases fold confirmation state onto the survivor and mark the losing row replaced."
    },
    %{
      table: "platform.discovered_interfaces",
      device_columns: ["device_id"],
      keyset_column: ["device_id", "interface_uid"],
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_for_survivor,
      reason:
        "Discovered interfaces move to the survivor, deleting duplicate (device_id, interface_uid) rows already present on the survivor."
    },
    %{
      table: "platform.interface_settings",
      device_columns: ["device_id"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :drop_duplicate_for_survivor,
      reason:
        "Interface settings move in place to preserve threshold-state FKs, deleting colliding (device_id, interface_uid) rows in favor of the survivor."
    },
    %{
      table: "platform.anomaly_episodes",
      device_columns: ["device_uid"],
      keyset_column: "episode_uid",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason:
        "Historical and open anomaly episodes re-point device_uid in place (episode_uid is unique; task 7.2 and task 8.1)."
    },
    %{
      table: "platform.endpoint_inventory_scans",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :endpoint_inventory_move,
      reason:
        "Current endpoint inventory scans move via EndpointInventoryMoves after ensuring the survivor fleet ordinal."
    },
    %{
      table: "platform.endpoint_inventory_artifacts",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :endpoint_inventory_move,
      reason:
        "Current endpoint inventory artifacts move via EndpointInventoryMoves after ensuring the survivor fleet ordinal."
    },
    %{
      table: "platform.endpoint_inventory_packages",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :endpoint_inventory_move,
      reason:
        "Current endpoint inventory packages move via EndpointInventoryMoves after ensuring the survivor fleet ordinal."
    },
    %{
      table: "platform.virtualization_guests",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Virtualization guest links follow the canonical survivor during merge."
    },
    %{
      table: "platform.virtualization_hosts",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Virtualization host links follow the canonical survivor during merge."
    },
    %{
      table: "platform.virtualization_network_interfaces",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Virtualization network interface links follow the canonical survivor during merge."
    },
    %{
      table: "platform.virtualization_host_disks",
      device_columns: ["device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason: "Virtualization host disk links follow the canonical survivor during merge."
    },
    %{
      table: "platform.ansible_awx_host_memberships",
      device_columns: ["canonical_device_uid"],
      keyset_column: "id",
      disposition: :reassign,
      conflict_strategy: :direct_update,
      reason:
        "Approved AWX host memberships move to the survivor before tombstoning so the delete trigger does not quarantine them."
    },

    # -----------------------------------------------------------------------
    # :cannot_reassign (16 tables — immutability, CHECK/PK/unique constraints,
    # permanent identity keys, or multi-device array keys)
    # -----------------------------------------------------------------------
    %{
      table: "platform.ansible_automation_execution_targets",
      device_columns: ["canonical_device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Retained immutable execution snapshot with ON DELETE RESTRICT FK and unique (execution_id, canonical_device_uid); repointing falsifies execution history."
    },
    %{
      table: "platform.ansible_automation_target_holds",
      device_columns: ["canonical_device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Retained immutable quarantine hold with ON DELETE RESTRICT FK, ansible_automation_target_holds_clearance CHECK constraint, and partial unique active hold per device."
    },
    %{
      table: "platform.ansible_awx_membership_quarantine_releases",
      device_columns: ["released_canonical_device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Append-only quarantine release audit row with CHECK constraint coupling released_canonical_device_uid to released_link_disposition."
    },
    %{
      table: "platform.ansible_playbook_schedules",
      device_columns: ["target_device_uids"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Stores target_device_uids as a text[] array; cannot be repointed by single-value keyset reassignment without array deduplication and schedule validation."
    },
    %{
      table: "platform.device_availability_legacy",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Legacy table keyed directly by device_uid PK and superseded by device_availability_evidence; availability is recomputed by Availability.resolve_devices/1 rather than repointed."
    },
    %{
      table: "platform.device_fleet_ordinals",
      device_columns: ["uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Permanent ordinal allocation per device uid with ON DELETE RESTRICT FK and unique ordinal; merged ordinals are tombstoned and never reassigned."
    },
    %{
      table: "platform.endpoint_vulnerability_device_evaluations",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Per-device evaluation timestamp keyed directly by device_uid PK; repointing collides with the survivor cursor."
    },
    %{
      table: "platform.endpoint_vulnerability_match_queue",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Transient match-queue work item keyed directly by device_uid PK with a monotonic ticket; repointing collides with the survivor entry."
    },
    %{
      table: "platform.exposure_device_refreshes",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Lifecycle-sequence refresh marker keyed directly by device_uid PK tied to device_fleet_ordinals; repointing breaks per-device sequence monotonicity."
    },
    %{
      table: "platform.exposure_fact_watermarks",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Composite-PK watermark (device_uid, package_identity_key, cve_id) carrying monotonic transition_seq and transition_xid for warehouse replay ordering."
    },
    %{
      table: "platform.identity_decisions",
      device_columns: ["device_uids"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Audit decision row keyed by decision_key over a device_uids array; rewriting participants falsifies reconciliation provenance."
    },
    %{
      table: "platform.identity_deduplication_tasks",
      device_columns: ["device_uids", "merged_into"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Deduplication task queue keyed by candidate_key derived from device_uids with merged_into recording the winning UID; cannot be repointed row-by-row without recomputing candidate_key."
    },
    %{
      table: "platform.identity_distinct_assertions",
      device_columns: ["device_a", "device_b"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Operator distinct-pair assertion constrained by identity_distinct_assertions_sorted_pair and unique (device_a, device_b); repointing can collapse or invert the pair."
    },
    %{
      table: "platform.source_fact_disagreements",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Historical disagreement row guarded by partial unique index on (device_uid, fact_key) for open rows; repointing obscures which device record disagreed."
    },
    %{
      table: "platform.ocsf_devices",
      device_columns: ["management_device_id"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Canonical device root table with a self-referential management_device_id resolved by the SNMP compiler; never repointed by generic stranded-row repair."
    },
    %{
      table: "platform.source_identity_conflicts",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :cannot_reassign,
      conflict_strategy: nil,
      reason:
        "Historical conflict row guarded by partial unique index including device_uid for open rows; repointing merges distinct conflict records."
    },

    # -----------------------------------------------------------------------
    # :leave (63 tables — append-only telemetry/metrics, audit/history trails,
    # historical snapshots/observations, and secondary tables deferred to 10.2)
    # -----------------------------------------------------------------------
    %{
      table: "platform.cpu_cluster_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.cpu_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.disk_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.memory_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.process_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.timeseries_metrics",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only time-series telemetry; historical samples are deliberately not re-keyed."
    },
    %{
      table: "platform.mtr_traces",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only historical MTR trace hypertable; retained under the recorded device_id."
    },
    %{
      table: "platform.mtr_hops",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only historical MTR hop hypertable; retained under the recorded device_id."
    },
    %{
      table: "platform.survey_pose_samples",
      device_columns: ["scanner_device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only field-survey telemetry recording the scanner device at capture time."
    },
    %{
      table: "platform.survey_samples",
      device_columns: ["scanner_device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only field-survey telemetry recording the scanner device at capture time."
    },
    %{
      table: "platform.ocsf_events",
      device_columns: ["device"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only OCSF event log embedding device metadata as jsonb; historical events are immutable."
    },
    %{
      table: "platform.merge_audit",
      device_columns: ["from_device_id", "to_device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only merge provenance ledger; repair walks it and must never rewrite it."
    },
    %{
      table: "platform.device_revival_audit",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only trigger-written audit log recording device tombstone revivals."
    },
    %{
      table: "platform.anomaly_transitions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only anomaly episode transition history; retains the device_uid observed at each transition."
    },
    %{
      table: "platform.anomaly_finding_lineage",
      device_columns: ["previous_device_uid", "new_device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only ingest-time lineage ledger recording observed finding re-key hops."
    },
    %{
      table: "platform.device_availability_transitions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only availability transition hypertable keyed by (device_uid, changed_at, to_state)."
    },
    %{
      table: "platform.availability_invalidations",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Transient append-only invalidation queue consumed and drained by availability resolution."
    },
    %{
      table: "platform.exposure_transition_outbox",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Append-only ordered transition outbox sequenced by transition_seq and transition_xid."
    },
    %{
      table: "platform.stateful_alert_rule_histories",
      device_columns: ["group_key"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only historical log of stateful alert rule transitions."
    },
    %{
      table: "platform.endpoint_inventory_cpe_count_history",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only endpoint inventory CPE count history hypertable."
    },
    %{
      table: "platform.endpoint_inventory_package_count_history",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only endpoint inventory package count history hypertable."
    },
    %{
      table: "platform.endpoint_inventory_package_events",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only endpoint inventory package event history hypertable."
    },
    %{
      table: "platform.endpoint_inventory_scan_history",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Append-only endpoint inventory scan history hypertable."
    },
    %{
      table: "platform.sweep_coverage_daily",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical daily sweep coverage aggregate retained as recorded."
    },
    %{
      table: "platform.ansible_playbook_run_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Historical playbook run target record capturing the device targeted at execution time."
    },
    %{
      table: "platform.bumblebee_device_postures",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Historical scan posture snapshot; refreshed by subsequent scans rather than repair."
    },
    %{
      table: "platform.bumblebee_findings",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical scan finding record; refreshed by subsequent scans rather than repair."
    },
    %{
      table: "platform.endpoint_vulnerability_assessments",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Point-in-time vulnerability assessment keyed by (device_uid, package_identity_key, cve_id); re-evaluated on scan/lifecycle advance."
    },
    %{
      table: "platform.integration_update_run_targets",
      device_columns: ["canonical_device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical integration update run target log capturing identity at run time."
    },
    %{
      table: "platform.network_config_interface_facts",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Immutable parsed interface facts attached to historical network config revisions."
    },
    %{
      table: "platform.network_config_revisions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical configuration revision archive keyed by (device_uid, content_hash)."
    },
    %{
      table: "platform.northbound_action_invocation_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Historical northbound action invocation log capturing the device targeted at invocation time."
    },
    %{
      table: "platform.proxmox_console_sessions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Historical console session audit record retaining the device_uid at session creation."
    },
    %{
      table: "platform.remote_access_file_transfers",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical remote-access file transfer audit record."
    },
    %{
      table: "platform.remote_access_requests",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical remote-access request audit record."
    },
    %{
      table: "platform.remote_access_sessions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical remote-access session audit record."
    },
    %{
      table: "platform.sweep_host_results",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Historical sweep execution host result capturing the device resolved during that sweep."
    },
    %{
      table: "platform.trivy_findings",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical Trivy finding snapshot retaining the observed device_uid."
    },
    %{
      table: "platform.validation_run_devices",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical validation run device verdict snapshot."
    },
    %{
      table: "platform.wifi_access_point_observations",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical Wi-Fi access point observation log."
    },
    %{
      table: "platform.wifi_controller_observations",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical Wi-Fi controller observation log."
    },
    %{
      table: "platform.wifi_radius_group_observations",
      device_columns: ["controller_device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Historical Wi-Fi RADIUS group observation log."
    },
    %{
      table: "platform.bmp_peer_sessions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "No merge handler yet (deferred to task 10.2); re-populated from live BMP sessions."
    },
    %{
      table: "platform.camera_sources",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); leave untouched until camera-source reassignment is designed."
    },
    %{
      table: "platform.device_group_memberships",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); leave untouched until group-membership deduplication is wired into merges."
    },
    %{
      table: "platform.device_interface_macs",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); leave untouched until MAC-table collision rules are wired into merges."
    },
    %{
      table: "platform.device_risk_contributions",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); unique on (device_uid, source, source_ref) and refreshed by risk scoring."
    },
    %{
      table: "platform.device_snmp_credentials",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); unique per device_id and requires explicit credential-conflict precedence."
    },
    %{
      table: "platform.device_snmp_facts",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); unique on (device_uid, oid, oid_index) and refreshed by SNMP polling."
    },
    %{
      table: "platform.device_source_facts",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); unique on (device_uid, source, source_instance, fact_key) and reconciled by SourceFacts.Reconciler."
    },
    %{
      table: "platform.device_vantage_expectations",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); composite PK (device_uid, agent_id, check_id) needs collision policy."
    },
    %{
      table: "platform.mapper_topology_links",
      device_columns: ["local_device_id", "neighbor_device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); logical unique key covers both endpoints and refreshes from discovery."
    },
    %{
      table: "platform.netflow_exporter_cache",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason: "Derived lookup cache refreshed from current inventory by sampler address."
    },
    %{
      table: "platform.netflow_interface_cache",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Derived lookup cache refreshed from current inventory by (sampler_address, if_index)."
    },
    %{
      table: "platform.remote_access_application_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); operator-configured remote-access target."
    },
    %{
      table: "platform.remote_access_desktop_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); operator-configured remote-access target."
    },
    %{
      table: "platform.remote_access_host_keys",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); host key trust record requires explicit review before reassignment."
    },
    %{
      table: "platform.remote_access_tcp_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); operator-configured remote-access target."
    },
    %{
      table: "platform.sweep_group_declared_targets",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); leave untouched until sweep target ownership rules are wired into merges."
    },
    %{
      table: "platform.topology_world_positions",
      device_columns: ["device_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Derived layout projection keyed by (layout_version, device_id); recomputed by topology layout jobs."
    },
    %{
      table: "platform.topology_world_relations",
      device_columns: ["source_id", "target_id"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Derived layout projection whose source_id and target_id FK to topology_world_positions(device_id, layout_version); retired and rebuilt by topology layout jobs."
    },
    %{
      table: "platform.vulnerability_scan_checks",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "Current scan-to-check link keyed by scan_ref (ON DELETE CASCADE to endpoint_inventory_scans); no merge handler yet (deferred to task 10.2)."
    },
    %{
      table: "platform.web_property_bindings",
      device_columns: ["device_uid"],
      keyset_column: nil,
      disposition: :leave,
      conflict_strategy: nil,
      reason:
        "No merge handler yet (deferred to task 10.2); origin_device bindings carry a partial unique index on (web_property_id, device_uid) and need collision policy."
    }
  ]

  @raw_entries_by_table Map.new(@raw_entries, &{&1.table, &1})
  @raw_reassignable_entries Enum.filter(@raw_entries, &(&1.disposition == :reassign))

  @doc """
  Returns the full ordered list of declared device-keyed tables.
  """
  @spec entries() :: [t()]
  def entries, do: Enum.map(@raw_entries, &to_entry/1)

  @doc """
  Returns all declared entries with `disposition: :reassign` in canonical repair order.
  """
  @spec reassignable_entries() :: [t()]
  def reassignable_entries, do: Enum.map(@raw_reassignable_entries, &to_entry/1)

  @doc """
  Returns the known conflict strategies for `:reassign` entries.
  """
  @spec conflict_strategies() :: [conflict_strategy()]
  def conflict_strategies, do: @conflict_strategies

  @doc """
  Returns the declared table names matching the given disposition.
  """
  @spec tables_by_disposition(disposition()) :: [String.t()]
  def tables_by_disposition(disposition)
      when disposition in [:reassign, :leave, :cannot_reassign] do
    for %{table: table, disposition: ^disposition} <- @raw_entries, do: table
  end

  @doc """
  Looks up a declared entry by schema-qualified table name.
  """
  @spec fetch(String.t()) :: {:ok, t()} | :error
  def fetch(table) when is_binary(table) do
    case Map.fetch(@raw_entries_by_table, table) do
      {:ok, attrs} -> {:ok, to_entry(attrs)}
      :error -> :error
    end
  end

  @doc """
  Validates an operator-supplied table allowlist against `reassignable_entries/0`.

  Returns `{:ok, entries}` deduplicated and ordered in canonical inventory order
  (ensuring `platform.stateful_alert_rule_states` precedes `platform.alerts`).
  Rejects empty selections, non-string table names, unknown tables, and any table
  marked `:leave` or `:cannot_reassign`.
  """
  @spec validate_table_selection([String.t()]) :: {:ok, [t()]} | {:error, selection_error()}
  def validate_table_selection([]), do: {:error, :empty_selection}

  def validate_table_selection(tables) when is_list(tables) do
    case validate_each_table(tables) do
      :ok ->
        selected = MapSet.new(tables)

        entries =
          @raw_reassignable_entries
          |> Enum.filter(&MapSet.member?(selected, &1.table))
          |> Enum.map(&to_entry/1)

        {:ok, entries}

      {:error, _} = error ->
        error
    end
  end

  defp to_entry(attrs), do: struct!(__MODULE__, attrs)

  defp validate_each_table([]), do: :ok

  defp validate_each_table([table | rest]) when is_binary(table) do
    case Map.fetch(@raw_entries_by_table, table) do
      {:ok, %{disposition: :reassign}} ->
        validate_each_table(rest)

      {:ok, %{disposition: disposition, reason: reason}} ->
        {:error, {:not_reassignable, table, disposition, reason}}

      :error ->
        {:error, {:unknown_table, table}}
    end
  end

  defp validate_each_table([other | _rest]), do: {:error, {:invalid_table_name, other}}
end
