defmodule ServiceRadarWebNGWeb.SRQL.Catalog do
  @moduledoc false

  alias ServiceRadar.DeclarativeChecks.DeclarativeCheck
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Provider
  alias ServiceRadarWebNG.SRQLCatalogCache
  alias ServiceRadarWebNGWeb.CompositeChecks.Catalog, as: CompositeCatalog

  require Logger

  @default_scope_catalog_cache_ttl_ms 10_000

  @wifi_site_filter_fields [
    "source_id",
    "site_code",
    "iata",
    "name",
    "site_name",
    "site_type",
    "region",
    "latitude",
    "lat",
    "longitude",
    "lon",
    "lng",
    "ap_count",
    "up_count",
    "down_count",
    "wlc_count",
    "ap_family",
    "wlc_model",
    "aos_version",
    "server_group",
    "cluster",
    "aaa_profile",
    "all_server_groups",
    "controller_names",
    "controllers"
  ]

  @wifi_site_numeric_fields [
    "latitude",
    "lat",
    "longitude",
    "lon",
    "lng",
    "ap_count",
    "up_count",
    "down_count",
    "wlc_count"
  ]

  @wifi_device_filter_fields [
    "id",
    "source_id",
    "batch_id",
    "device_uid",
    "site_code",
    "iata",
    "site_name",
    "region",
    "latitude",
    "lat",
    "longitude",
    "lon",
    "lng",
    "name",
    "hostname",
    "host",
    "mac",
    "serial",
    "ip",
    "status",
    "model"
  ]

  @wifi_device_numeric_fields ["latitude", "lat", "longitude", "lon", "lng"]

  # TCP SYN handshake diagnostics on mtr_traces. Each is nullable -- NULL means
  # not reported (an older agent, or a non-TCP / connect-fallback trace) -- and
  # supports equality, ordered comparison, and sum/avg/min/max in stats:.
  @mtr_trace_handshake_fields [
    "tcp_handshake_ttl",
    "tcp_handshake_attempts",
    "tcp_syn_sent",
    "tcp_synack_received",
    "tcp_rst_received",
    "tcp_syn_unanswered",
    "tcp_syn_drop_pct",
    "tcp_syn_retransmits",
    "tcp_answered_after_retx",
    "tcp_ack_mismatch",
    "tcp_synack_duplicates",
    "tcp_handshake_rtt_min_us",
    "tcp_handshake_rtt_avg_us",
    "tcp_handshake_rtt_max_us",
    "tcp_server_response_us"
  ]

  # Per-hop reply-type counts on mtr_hops; NULL means not reported.
  @mtr_hop_reply_type_fields [
    "reply_time_exceeded",
    "reply_unreachable",
    "reply_synack",
    "reply_rst"
  ]

  @entities [
    %{
      id: "security_events",
      label: "Security audit events",
      route: "/explore",
      exact_fields: ["search"],
      address_fields: ["ip"],
      default_time: "last_24h",
      default_sort_field: "occurred_at",
      default_sort_dir: "desc",
      default_filter_field: "kind",
      filter_fields: [
        "kind",
        "severity",
        "actor_id",
        "ip",
        "route",
        "correlation_id",
        "search",
        "id"
      ],
      known_values: %{
        "kind" => Enum.map(SecurityEvent.kinds(), &to_string/1),
        "severity" => Enum.map(SecurityEvent.severities(), &to_string/1)
      },
      downsample: false
    },
    %{
      id: "dashboards",
      label: "Dashboards",
      route: "/dashboards",
      default_time: "",
      default_sort_field: "title",
      default_sort_dir: "asc",
      default_filter_field: "title",
      filter_fields: ["title", "description", "slug", "dashboard_ref", "id", "type", "status"],
      downsample: false
    },
    %{
      id: "agents",
      label: "Agents",
      route: "/agents",
      default_time: "",
      default_sort_field: "last_seen",
      default_sort_dir: "desc",
      default_filter_field: "uid",
      filter_fields: [
        "uid",
        "name",
        "gateway_id",
        "version",
        "desired_version",
        "release_rollout_state",
        "last_update_error",
        "vendor_name",
        "host",
        "ip",
        "type_id",
        "capabilities",
        "config_source",
        "status",
        "superseded_by"
      ],
      known_values: %{
        "status" => [
          "connecting",
          "connected",
          "degraded",
          "disconnected",
          "unavailable",
          "superseded"
        ]
      },
      array_fields: ["capabilities"],
      downsample: false
    },
    %{
      id: "addon_fleet",
      label: "Add-on Fleet",
      route: "/settings/agents/addons/fleet",
      default_time: "",
      default_sort_field: "category",
      default_sort_dir: "asc",
      default_filter_field: "category",
      filter_fields: [
        "agent_uid",
        "agent_label",
        "addon_id",
        "addon_name",
        "assigned_version",
        "observed_state",
        "observed_version",
        "category",
        "reason_code",
        "rollout_state",
        "update_policy",
        "package_status",
        "degradation_reason",
        "assigned",
        "active",
        "evidence_age_seconds",
        "enabled",
        "stale",
        "version_drift",
        "package_id",
        "content_hash",
        "reported_at",
        "last_health_at",
        "last_scan_at",
        "latest_approved_version",
        "verification_status"
      ],
      boolean_fields: ~w(assigned active enabled stale version_drift),
      numeric_fields: ["evidence_age_seconds"],
      timestamp_fields: ~w(reported_at last_health_at last_scan_at),
      known_values: %{
        "category" => [
          "healthy",
          "updating",
          "action_required",
          "unavailable",
          "expected_inactive",
          "observed_only"
        ],
        "assigned" => ["true", "false"],
        "active" => ["true", "false"]
      },
      downsample: false
    },
    %{
      id: "addon_statuses",
      label: "Add-on Statuses",
      route: "/explore",
      default_time: "",
      default_sort_field: "reported_at",
      default_sort_dir: "desc",
      default_filter_field: "addon_id",
      filter_fields: ~w(agent_uid addon_id state version arch),
      exact_fields: ~w(state arch),
      downsample: false
    },
    %{
      id: "plugin_fleet",
      label: "WASM Plugin Fleet",
      route: "/explore",
      default_time: "",
      default_sort_field: "category",
      default_sort_dir: "asc",
      default_filter_field: "plugin_id",
      filter_fields: ~w(partition_id agent_uid plugin_id plugin_name assignment_id
        observed_assignment_id assignment_drift assigned enabled source policy_id interval_seconds
        timeout_seconds package_id package_status content_hash assigned_version observed_version
        version_drift observed_state available result_status reported_at evidence_age_seconds stale
        last_success_at last_failure_at last_error runtime outputs category reason_code),
      boolean_fields: ~w(assigned enabled available stale version_drift assignment_drift),
      numeric_fields: ~w(interval_seconds timeout_seconds evidence_age_seconds),
      timestamp_fields: ~w(reported_at last_success_at last_failure_at),
      known_values: %{
        "category" => ~w(healthy unavailable action_required expected_inactive observed_only),
        "observed_state" => ~w(not_reported pending ready available unavailable inactive),
        "result_status" => ~w(OK WARNING CRITICAL UNKNOWN)
      },
      downsample: false
    },
    %{
      id: "devices",
      label: "Devices",
      route: "/devices",
      default_time: "",
      default_sort_field: "last_seen",
      default_sort_dir: "desc",
      default_filter_field: "hostname",
      filter_fields: [
        "hostname",
        "ip",
        "mac",
        "uid",
        "gateway_id",
        "agent_id",
        "availability_source_agent_id",
        "available_from_agent",
        "unavailable_from_agent",
        # Canonical availability (add-merged-device-availability): `availability` is
        # the only field that can be `unknown`; `is_available` keeps the last decided
        # boolean.
        "availability",
        "availability_source",
        "availability_class",
        "agent_reachability",
        "availability_policy",
        "is_available",
        "is_active",
        "is_managed",
        "is_compliant",
        "is_trusted",
        "type_id",
        "type",
        "vendor_name",
        "site_code",
        "site_name",
        "location_source",
        "location_pinned",
        "has_location",
        "near",
        "device_class",
        "purdue_level",
        "firmware_version",
        "observed_protocols",
        "classification_confidence",
        "classification_pack_version",
        "classification_evidence",
        "discovery_sources",
        "awx_managed",
        "dpi_protocol",
        "ja4",
        "ja4s",
        "hassh",
        "passive_os",
        "classification_source",
        "unclassified",
        "tags",
        "include_inactive",
        "include_deleted",
        "include_retired",
        "source_retired",
        "first_seen",
        "first_seen_time",
        "availability_last_resolved_at",
        "cve",
        "cve_id",
        "kev"
      ],
      boolean_fields: [
        "is_available",
        "is_active",
        "is_managed",
        "is_compliant",
        "is_trusted",
        "location_pinned",
        "has_location",
        # Derived predicate: device is in an AWX inventory / ansible-capable
        # (backed by `metadata.awx.host_id`/`controller_id`, falling back to the
        # `awx`/`ansible` discovery source). More discoverable than
        # `discovery_sources:(awx)` and semantically "manageable by AWX".
        "awx_managed",
        "unclassified",
        "include_inactive",
        "include_deleted",
        # A record marked source_retired (its source retired its ids) is hidden unless the
        # query asks: `include_retired:true` shows it, `source_retired:true` lists only those.
        "include_retired",
        "source_retired",
        "kev"
      ],
      exact_fields: ["near"],
      read_options: %{
        "result_fields" => ~w(
          location
          latitude
          longitude
          site_code
          site_name
          location_source
          location_pinned
          has_location
        )
      },
      # Fields backed by array columns - builder will always use list syntax for these
      array_fields: ["discovery_sources", "tags", "observed_protocols"],
      # Low-cardinality fields with a stable, curated value set. Editors offer
      # these as completions so users discover the correct spelling/syntax (e.g.
      # `discovery_sources:(awx)`) instead of guessing `%awx%`. Static by design:
      # never run `SELECT DISTINCT` per keystroke.
      known_values: %{
        "first_seen" => ["last_7d", "last_30d", "last_90d", "today"],
        "first_seen_time" => ["last_7d", "last_30d", "last_90d", "today"],
        "discovery_sources" => [
          "agent",
          "sweep",
          "armis",
          "proxmox",
          "mapper",
          "sighting",
          "hypervisor_enrichment",
          "sysmon",
          "awx",
          "passive-netprobe",
          "camera_plugin",
          "manual"
        ],
        # Derived boolean filter (see boolean_fields): editors offer the two
        # truth values after `awx_managed:` so the completion is self-documenting.
        "awx_managed" => ["true", "false"],
        "location_pinned" => ["true", "false"],
        "has_location" => ["true", "false"],
        "location_source" => ["manual", "netbox", "armis", "starlink", "snmp"],
        "unclassified" => ["true", "false"],
        "dpi_protocol" => [
          "http1",
          "http2",
          "tls",
          "dns",
          "ssh",
          "ftp",
          "quic",
          "mqtt",
          "bittorrent",
          "dhcp",
          "dhcpv6",
          "gnmi.candidate",
          "dhcpv4_asset",
          "ssdp_upnp",
          "rtsp_onvif",
          "ipp_jetdirect",
          "sip_sdp",
          "modbus_tcp",
          "bacnet_ip"
        ],
        "classification_source" => [
          "passive",
          "snmp",
          "snmp_fallback",
          "armis",
          "proxmox",
          "netbox",
          "manual",
          "rule"
        ],
        "availability" => ["available", "unavailable", "unknown"],
        "availability_class" => [
          "operator_policy",
          "self_report",
          "managing_controller",
          "active_probe",
          "passive_observation",
          "inventory_declared"
        ],
        "agent_reachability" => ["all", "partial", "none"],
        "availability_policy" => ["violation", "verified", "inconclusive"]
      },
      # Fields that support GROUP BY in stats queries (stats:count() as count by <field>)
      stats_fields: [
        "type",
        "vendor_name",
        "risk_level",
        "availability",
        "is_available",
        "is_active",
        "gateway_id",
        "classification_source",
        "passive_os_family",
        "ja4",
        "hassh",
        "confidence_tier",
        "tags.<key>",
        "metadata.<key>"
      ],
      downsample: false
    },
    # Identity reconciliation diagnostics. All ride `devices.view` and are
    # read-only; most route to /devices because they explain what is (and is no
    # longer) in device inventory rather than owning a page.
    %{
      id: "merge_audit",
      label: "Device Merges",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "created_at",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "device_id",
        "from_device_id",
        "to_device_id",
        "reason",
        "source",
        "confidence_score",
        # Resolves the whole canonical chain from one uid, both directions.
        "chain",
        "depth",
        "include_unmerge"
      ],
      boolean_fields: ["include_unmerge"],
      downsample: false
    },
    %{
      id: "device_revival_audit",
      label: "Device Revivals",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "revived_at",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "previous_deleted_by",
        "previous_deleted_reason",
        "revived_by_application"
      ],
      downsample: false
    },
    %{
      id: "deleted_device_sightings",
      label: "Deleted Device Sightings",
      route: "/dashboard",
      default_time: "",
      default_sort_field: "last_seen_at",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "address",
        "hostname",
        "mac",
        "observer_kind",
        "observer_ref",
        "acknowledged",
        "acknowledged_by",
        "seen_count",
        "first_seen_at",
        "last_seen_at",
        "acknowledged_at"
      ],
      boolean_fields: ["acknowledged"],
      numeric_fields: ["seen_count"],
      timestamp_fields: ["first_seen_at", "last_seen_at", "acknowledged_at"],
      address_fields: ["address"],
      default_exact_fields: ["device_uid", "observer_kind", "observer_ref"],
      known_values: %{
        "observer_kind" => Enum.map(DeletedDeviceSighting.observer_kinds(), &to_string/1)
      },
      downsample: false
    },
    %{
      id: "device_identifiers",
      label: "Device Identifiers",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "last_seen",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "device_id",
        "identifier_type",
        "value",
        "partition",
        "confidence",
        "source",
        "verified",
        "owner_deleted",
        "matches_current_facts"
      ],
      boolean_fields: ["verified", "owner_deleted", "matches_current_facts"],
      known_values: %{
        "identifier_type" => [
          "agent_id",
          "armis_device_id",
          "integration_id",
          "netbox_device_id",
          "hardware_serial",
          "mac",
          "ip",
          "passive_fingerprint"
        ],
        "confidence" => ["strong", "medium", "weak"]
      },
      downsample: false
    },
    %{
      id: "identity_reconciliation_runs",
      label: "Identity Reconciliation Runs",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "started_at",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "run_id",
        "status",
        "trigger",
        "merge_cap_reached",
        "merges",
        "errors",
        "blocked_components",
        "largest_blocked_component",
        "blocked_merges",
        "blocked_unchanged",
        "succession_merges",
        "succession_reviews",
        "successions_skipped",
        "successions_deferred",
        "duration_ms"
      ],
      boolean_fields: ["merge_cap_reached"],
      known_values: %{
        "status" => ["completed", "failed"],
        "trigger" => ["scheduled", "manual"]
      },
      downsample: false
    },
    %{
      id: "identity_evidence_edges",
      label: "Identity Evidence",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "depth",
      default_sort_dir: "asc",
      # A seed is mandatory: an unseeded walk is a self-join across the whole
      # identifier table and is refused rather than served slowly.
      default_filter_field: "device",
      filter_fields: ["device", "identifier_type", "depth"],
      known_values: %{
        "identifier_type" => [
          "agent_id",
          "armis_device_id",
          "integration_id",
          "netbox_device_id",
          "hardware_serial",
          "mac",
          "ip",
          "passive_fingerprint"
        ]
      },
      downsample: false
    },
    %{
      id: "identity_decisions",
      label: "Identity Decisions",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "last_decided_at",
      default_sort_dir: "desc",
      default_filter_field: "device",
      filter_fields: [
        "device",
        "decision_kind",
        "reason",
        "subject",
        "source",
        "occurrence_count",
        "device_count"
      ],
      known_values: %{
        "decision_kind" => [
          "policy_block",
          "guard_block",
          "source_block",
          "alias_invalidated",
          "ip_conflict",
          "source_override",
          "component_block",
          "source_id_retired",
          "source_id_reactivated",
          "source_id_reissued",
          "succession_review",
          "agent_supersession"
        ]
      },
      downsample: false
    },
    %{
      id: "deduplication_tasks",
      label: "De-duplication Tasks",
      route: "/devices/deduplication",
      default_time: "",
      default_sort_field: "last_decided_at",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "status",
        "device",
        "category",
        "last_decision_kind",
        "last_reason",
        "resolved_by",
        "merged_into",
        "occurrence_count",
        "device_count"
      ],
      known_values: %{
        "status" => ["open", "merged", "distinct", "dismissed"],
        "category" => [
          "policy_block",
          "guard_block",
          "source_block",
          "alias_invalidated",
          "ip_conflict",
          "source_override",
          "component_block",
          "source_id_reissued",
          "succession_review"
        ]
      },
      downsample: false
    },
    %{
      id: "gateways",
      label: "Gateways",
      route: "/gateways",
      default_time: "",
      default_sort_field: "last_seen",
      default_sort_dir: "desc",
      default_filter_field: "id",
      filter_fields: ["id", "status", "component_id", "registration_source", "is_healthy"],
      boolean_fields: ["is_healthy"],
      downsample: false
    },
    # Sweep diagnostics (issue 4167): declared sweep configuration plus its
    # execution/result history. `sweep_groups`/`sweep_profiles` are config and
    # route to the page that manages them; `sweep_executions`/`sweep_results`/
    # `sweep_coverage` are read-only history and route to /devices, following
    # the identity-reconciliation-diagnostics precedent above.
    %{
      id: "sweep_groups",
      label: "Sweep Groups",
      route: "/settings/networks",
      default_time: "",
      default_sort_field: "name",
      default_sort_dir: "asc",
      default_filter_field: "partition",
      filter_fields: [
        "name",
        "partition",
        "schedule_type",
        "enabled",
        "profile_id",
        "agent_id"
      ],
      boolean_fields: ["enabled"],
      known_values: %{
        "schedule_type" => ["interval", "cron", "manual"]
      },
      downsample: false
    },
    # Admin-only scanner profiles (`admin_only == true`) are excluded from
    # this entity unconditionally, matching the row-level read restriction
    # the settings page enforces via Ash (`sweep_profile.ex`). SRQL's raw-SQL
    # path has no actor/scope context to authorize per caller, so the
    # restriction is applied to every query rather than being conditional on
    # the viewer's role. A missing admin-only profile therefore means
    # "restricted", not "no such profile". `admin_only` is not offered as a
    # filter field here: the SRQL entity rejects it as unsupported, since
    # every query is already unconditionally restricted to `admin_only =
    # false` and accepting it as a caller filter would only ever produce
    # either a redundant or a contradictory (and rejected) query.
    %{
      id: "sweep_profiles",
      label: "Sweep Profiles",
      route: "/settings/networks",
      default_time: "",
      default_sort_field: "name",
      default_sort_dir: "asc",
      default_filter_field: "name",
      filter_fields: ["name", "enabled"],
      boolean_fields: ["enabled"],
      downsample: false
    },
    %{
      id: "sweep_executions",
      label: "Sweep Executions",
      route: "/settings/networks",
      default_time: "",
      default_sort_field: "started_at",
      default_sort_dir: "desc",
      default_filter_field: "sweep_group_id",
      filter_fields: ["status", "agent_id", "config_version", "sweep_group_id"],
      known_values: %{
        "status" => ["pending", "running", "completed", "failed"]
      },
      downsample: false
    },
    # `sweep_host_results` is pruned at a 7-day retention default (see
    # `DataRetentionWorker`); an empty result for an older window means
    # "outside the retention window", not "no sweep activity" — query
    # `sweep_coverage` for the daily rollup that survives past 7 days.
    %{
      id: "sweep_results",
      label: "Sweep Results",
      route: "/explore",
      default_time: "last_24h",
      default_sort_field: "inserted_at",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "ip",
        "hostname",
        "status",
        "device_id",
        "agent_id",
        "sweep_group_id",
        "execution_id"
      ],
      known_values: %{
        "status" => ["available", "unavailable", "timeout", "error"]
      },
      downsample: false
    },
    %{
      id: "sweep_coverage",
      label: "Sweep Coverage",
      route: "/explore",
      default_time: "last_30d",
      default_sort_field: "day",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: ["device_uid", "ip", "agent_id", "sweep_group_id"],
      downsample: false
    },
    # Declared-vs-observed diagnostic view (issue 4167, task 4): finds a sweep
    # group that was told to target a device but produced no coverage rows
    # for it (`relationship = "declared_not_observed"`).
    %{
      id: "device_sweep_overlap",
      label: "Sweep Declared vs Observed",
      route: "/explore",
      default_time: "",
      # Deliberately blank. `declared_not_observed` rows carry a NULL
      # `last_seen_at` by construction -- never observed is what makes them the
      # alert -- so the Rust query defaults to a compound sort that lifts them
      # ahead of the ordinary rows. An explicit `sort:` from the caller replaces
      # that default entirely, and naming a field here would make the visual
      # builder emit exactly such a token on every query it builds, burying the
      # alerts behind a prefix that at this view's scale exceeds
      # `max_cursor_offset` and so cannot even be paged past.
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "ip",
        "sweep_group_id",
        "agent_id",
        "relationship",
        "declared",
        "observed"
      ],
      boolean_fields: ["declared", "observed"],
      known_values: %{
        "relationship" => [
          "declared_and_observed",
          "declared_not_observed",
          "observed_not_declared"
        ]
      },
      downsample: false
    },
    %{
      id: "billing_accounts",
      label: "Billing Accounts",
      route: "/accounting",
      default_time: "",
      default_sort_field: "name",
      default_sort_dir: "asc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "name",
        "customer_name",
        "account_type",
        "calculation_method",
        "commitment_bps",
        "currency",
        "billing_day",
        "status",
        "auto_email_on_close"
      ],
      boolean_fields: ["auto_email_on_close"],
      downsample: false
    },
    %{
      id: "billing_periods",
      label: "Billing Periods",
      route: "/accounting",
      default_time: "",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "account_name",
      filter_fields: [
        "id",
        "billing_account_id",
        "account_name",
        "customer_name",
        "status",
        "calculation_method",
        "commitment_bps",
        "p95_in_bps",
        "p95_out_bps",
        "p95_billable_bps",
        "overage_bps",
        "headroom_bps",
        "total_in_bytes",
        "total_out_bytes",
        "observed_bucket_count",
        "expected_bucket_count",
        "incomplete_bucket_count"
      ],
      downsample: false
    },
    %{
      id: "power_topology",
      label: "Power Topology",
      route: "/power",
      default_time: "",
      default_sort_field: "source_kind",
      default_sort_dir: "asc",
      default_filter_field: "source_uid",
      filter_fields: [
        "id",
        "source_uid",
        "source_kind",
        "source_label",
        "target_uid",
        "target_kind",
        "target_label",
        "phase",
        "feed",
        "rated_kw",
        "rated_amps"
      ],
      downsample: false
    },
    %{
      id: "power_billing_accounts",
      label: "Power Billing Accounts",
      route: "/power",
      default_time: "",
      default_sort_field: "name",
      default_sort_dir: "asc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "name",
        "customer_name",
        "scope_kind",
        "scope_ref",
        "commitment_kw",
        "currency",
        "billing_day",
        "status",
        "auto_email_on_close"
      ],
      boolean_fields: ["auto_email_on_close"],
      downsample: false
    },
    %{
      id: "power_metrics",
      label: "Power Metrics",
      route: "/power",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "device_id",
        "gateway_id",
        "agent_id",
        "metric_name",
        "metric_type",
        "unit",
        "value"
      ],
      downsample: true
    },
    %{
      id: "events",
      label: "Events",
      route: "/observability/events",
      route_params: %{},
      default_time: "last_7d",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "message",
      filter_fields: [
        "event_type",
        "log_name",
        "log_provider",
        "severity",
        "activity_name",
        "message",
        "source",
        "source_type",
        "status",
        "device_uid",
        "device_id",
        "source_device_uid",
        "service_radar_device_uid",
        "short_message",
        "log_level",
        "addon_id",
        "host",
        "status_code",
        "status_detail",
        "status_id",
        "severity_id",
        "activity_id",
        "class_uid",
        "category_uid",
        "type_uid",
        "trace_id",
        "span_id",
        "episode_uid",
        "source_event_id",
        "event_id",
        "uid",
        "id"
      ],
      known_values: %{
        "severity" => ["Informational", "Low", "Medium", "High", "Critical", "Fatal"],
        "log_level" => ["debug", "info", "warn", "error", "fatal"],
        "status" => ["Success", "Failure", "Unknown", "linked", "received"],
        "log_provider" => [
          "vantage_pos",
          "falco",
          "serviceradar.core",
          "serviceradar-plugin",
          "anomaly_detection",
          "endpoint_inventory"
        ]
      },
      exact_fields: ["episode_uid", "source_event_id"],
      downsample: false
    },
    %{
      id: "composite_results",
      label: "Composite Check Results",
      # Must match the router. `page_test.exs` asserts every catalog route is
      # routable, which is what caught this pointing at a path that never
      # existed — composite checks live under Networks.
      route: "/settings/networks/composite-checks",
      default_time: "",
      default_sort_field: "evaluated_at",
      default_sort_dir: "desc",
      default_filter_field: "check",
      filter_fields: [
        "check",
        "check_name",
        "verdict",
        "status",
        "device_uid"
      ],
      # Verdict slugs are operator-defined per check, so they cannot be listed
      # statically. `status` is a fixed enum and can be.
      known_values: %{
        "status" => ["healthy", "degraded", "down", "unknown"]
      },
      stats_fields: ["verdict", "status", "check"],
      downsample: false
    },
    %{
      id: "declarative_check_results",
      label: "Declarative Check Results",
      route: "/services/checks",
      default_time: "",
      default_sort_field: "evaluated_at",
      default_sort_dir: "desc",
      default_filter_field: "check_slug",
      exact_fields: ["check_id", "state", "status", "target_kind"],
      timestamp_fields: ["evaluated_at", "changed_at"],
      filter_fields: [
        "check",
        "check_slug",
        "slug",
        "check_name",
        "check_id",
        "target_key",
        "target_kind",
        "device_uid",
        "service_target_id",
        "verdict",
        "status",
        "state",
        "evaluated_at",
        "changed_at"
      ],
      known_values: %{
        "status" => ["healthy", "degraded", "down", "unknown"],
        "state" => ["draft", "enabled", "disabled"],
        "target_kind" => ["singleton", "device", "service_target"]
      },
      stats_fields: ["status", "verdict", "check_slug", "check", "state", "target_kind"],
      downsample: false
    },
    %{
      id: "anomaly_episodes",
      label: "Anomaly Episodes",
      route: "/observability/anomalies",
      default_time: "last_7d",
      default_sort_field: "last_seen_at",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields:
        ~w(episode_uid finding_uid device_uid detector status metric_name metric_class if_index severity_id peak_severity_id),
      numeric_fields: ~w(if_index severity_id peak_severity_id),
      known_values: %{"status" => ~w(open cleared stale_closed)},
      downsample: false
    },
    %{
      id: "anomaly_transitions",
      label: "Anomaly Transitions",
      route: "/observability/anomalies",
      default_time: "last_7d",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "episode_uid",
      filter_fields: ~w(episode_uid device_uid detector transition metric_name if_index),
      numeric_fields: ~w(if_index),
      downsample: false
    },
    %{
      id: "capacity_forecasts",
      label: "Capacity Forecasts",
      route: "/observability/health",
      default_time: "",
      default_sort_field: "projected_exhaustion_at",
      default_sort_dir: "asc",
      default_filter_field: "resource_label",
      filter_fields: [
        "resource_key",
        "resource_type",
        "resource_id",
        "resource_label",
        "metric_class",
        "metric_name",
        "model",
        "status",
        "skip_reason",
        "horizon_seconds",
        "sample_count",
        "current_value",
        "projected_value",
        "confidence",
        "exhaustion_threshold",
        "has_exhaustion"
      ],
      numeric_fields: [
        "horizon_seconds",
        "sample_count",
        "current_value",
        "projected_value",
        "confidence",
        "exhaustion_threshold"
      ],
      timestamp_fields: [
        "forecasted_at",
        "timestamp",
        "horizon_ends_at",
        "projected_exhaustion_at"
      ],
      boolean_fields: ["has_exhaustion"],
      downsample: false
    },
    %{
      id: "security_findings",
      label: "Security Findings",
      route: "/security",
      default_time: "",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "severity",
      filter_fields: [
        "activity_name",
        "activity_id",
        "class_uid",
        "category_uid",
        "type_uid",
        "severity",
        "severity_id",
        "log_name",
        "log_provider",
        "source",
        "source_type",
        "addon_id",
        "status",
        "status_id",
        "device_id",
        "uid",
        "source_device_uid",
        "finding_uid",
        "purl",
        "purl_canonical",
        "canonical_purl",
        "cpe",
        "cve",
        "message",
        "short_message"
      ],
      numeric_fields: [
        "class_uid",
        "category_uid",
        "type_uid",
        "activity_id",
        "severity_id",
        "status_id"
      ],
      downsample: false
    },
    %{
      id: "scan_activity",
      label: "Scan Activity",
      route: "/security",
      default_time: "",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "activity_name",
        "activity_id",
        "class_uid",
        "category_uid",
        "type_uid",
        "severity",
        "severity_id",
        "log_name",
        "log_provider",
        "source",
        "source_type",
        "addon_id",
        "status",
        "status_id",
        "device_id",
        "uid",
        "source_device_uid",
        "message",
        "short_message"
      ],
      numeric_fields: [
        "class_uid",
        "category_uid",
        "type_uid",
        "activity_id",
        "severity_id",
        "status_id"
      ],
      downsample: false
    },
    %{
      id: "dns_activity",
      label: "DNS Activity",
      route: "/security",
      default_time: "",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "message",
      filter_fields: [
        "activity_name",
        "activity_id",
        "class_uid",
        "category_uid",
        "type_uid",
        "severity",
        "severity_id",
        "log_name",
        "log_provider",
        "source",
        "source_type",
        "addon_id",
        "status",
        "status_id",
        "device_id",
        "uid",
        "source_device_uid",
        "message",
        "short_message"
      ],
      numeric_fields: [
        "class_uid",
        "category_uid",
        "type_uid",
        "activity_id",
        "severity_id",
        "status_id"
      ],
      downsample: false
    },
    %{
      id: "bmp_events",
      label: "BMP Events",
      route: "/observability/bmp",
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "router_ip",
      filter_fields: [
        "event_type",
        "severity_id",
        "router_id",
        "router_ip",
        "peer_ip",
        "peer_asn",
        "local_asn",
        "prefix",
        "message"
      ],
      downsample: false
    },
    %{
      id: "bmp_peer_sessions",
      label: "BMP Peer Sessions",
      route: "/observability/bmp",
      default_time: "",
      default_sort_field: "last_transition_at",
      default_sort_dir: "desc",
      default_filter_field: "router_ip",
      filter_fields: [
        "router_ip",
        "peer_ip",
        "peer_asn",
        "local_asn",
        "peer_type",
        "peer_distinguisher",
        "peer_bgp_id",
        "state",
        "confidence",
        "last_reason_code",
        "last_reason",
        "connection_id",
        "device_uid",
        "interface_uid",
        "interface_join_status"
      ],
      numeric_fields: ["peer_type", "peer_asn", "local_asn", "last_reason_code"],
      timestamp_fields: ["last_transition_at", "unknown_or_down_since", "updated_at"],
      exact_fields: ["state", "confidence", "interface_join_status", "device_uid", "interface_uid"],
      known_values: %{
        "state" => ["up", "down"],
        "confidence" => ["live", "unknown"],
        "interface_join_status" => ["matched", "ambiguous", "router_ambiguous", "unmatched"]
      },
      downsample: false
    },
    %{
      id: "bgp_peers",
      label: "BGP Peers",
      route: "/routing",
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "peer_ip",
      filter_fields: [
        "device_uid",
        "vrf",
        "peer_ip",
        "local_ip",
        "local_asn",
        "remote_asn",
        "state",
        "source",
        "prefixes_received"
      ],
      numeric_fields: ["local_asn", "remote_asn", "prefixes_received", "uptime_seconds"],
      exact_fields: ["device_uid", "vrf", "state", "source"],
      known_values: %{
        "source" => ["bmp", "gnmi", "snmp"],
        "state" => ["established", "idle", "connect", "active", "opensent", "openconfirm"]
      },
      downsample: false
    },
    %{
      id: "igp_adjacencies",
      label: "IGP Adjacencies",
      route: "/routing",
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "protocol",
      filter_fields: [
        "device_uid",
        "protocol",
        "level_or_area",
        "interface_name",
        "neighbor_id",
        "neighbor_ip",
        "state",
        "source"
      ],
      numeric_fields: ["uptime_seconds", "metric"],
      exact_fields: ["device_uid", "protocol", "state", "source"],
      known_values: %{
        "protocol" => ["isis", "ospf", "ospfv3"],
        "source" => ["gnmi", "snmp"]
      },
      downsample: false
    },
    %{
      id: "bfd_sessions",
      label: "BFD Sessions",
      route: "/routing",
      default_time: "",
      default_sort_field: "flaps_1h",
      default_sort_dir: "desc",
      default_filter_field: "remote_ip",
      filter_fields: [
        "device_uid",
        "vrf",
        "local_ip",
        "remote_ip",
        "interface_name",
        "state",
        "flaps_1h",
        "flaps_24h",
        "is_flapping",
        "source"
      ],
      numeric_fields: ["flaps_1h", "flaps_24h", "min_tx_ms", "min_rx_ms"],
      exact_fields: ["device_uid", "state", "is_flapping", "source"],
      known_values: %{
        "state" => ["up", "down", "init", "adminDown", "failing"],
        "is_flapping" => ["true", "false"]
      },
      downsample: false
    },
    %{
      id: "l2vpn_services",
      label: "L2VPN & VRF Services",
      route: "/routing",
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "service_type",
      filter_fields: [
        "device_uid",
        "service_type",
        "service_name",
        "vrf_rd",
        "oper_state",
        "pe_count",
        "mac_fdb_count",
        "mac_fdb_limit"
      ],
      numeric_fields: ["pe_count", "mac_fdb_count", "mac_fdb_limit"],
      exact_fields: ["device_uid", "service_type", "oper_state"],
      known_values: %{"service_type" => ["vpls", "vpws", "spbm", "vrf"]},
      downsample: false
    },
    %{
      id: "vlans",
      label: "VLAN Inventory",
      route: "/vlans",
      default_time: "",
      default_sort_field: "vlan_id",
      default_sort_dir: "asc",
      default_filter_field: "vlan_id",
      filter_fields: ["device_uid", "vlan_id", "name", "status", "unique_mac_count"],
      numeric_fields: ["vlan_id", "unique_mac_count"],
      exact_fields: ["device_uid", "status"],
      downsample: false
    },
    %{
      id: "stp_ports",
      label: "STP Ports",
      route: "/vlans",
      default_time: "",
      default_sort_field: "if_name",
      default_sort_dir: "asc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "instance_id",
        "if_name",
        "port_role",
        "port_state",
        "path_cost",
        "is_root_bridge"
      ],
      numeric_fields: ["instance_id", "path_cost", "priority"],
      exact_fields: ["device_uid", "port_role", "port_state", "is_root_bridge"],
      downsample: false
    },
    %{
      id: "arp_entries",
      label: "ARP/NDP Entries",
      route: "/subnets",
      default_time: "",
      default_sort_field: "ip_address",
      default_sort_dir: "asc",
      default_filter_field: "ip_address",
      filter_fields: [
        "device_uid",
        "vrf",
        "ip_address",
        "ip_version",
        "mac_address",
        "if_name",
        "vlan_id"
      ],
      numeric_fields: ["ip_version", "vlan_id"],
      exact_fields: ["device_uid", "vrf", "ip_address", "mac_address"],
      downsample: false
    },
    %{
      id: "fdb_entries",
      label: "FDB MAC Table",
      route: "/vlans",
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "mac_address",
      filter_fields: ["device_uid", "vlan_id", "mac_address", "if_name", "entry_status"],
      numeric_fields: ["vlan_id", "if_index", "bridge_port"],
      exact_fields: ["device_uid", "mac_address", "if_name"],
      downsample: false
    },
    %{
      id: "subnets",
      label: "Observed Subnets",
      route: "/subnets",
      default_time: "",
      default_sort_field: "device_uid",
      default_sort_dir: "asc",
      default_filter_field: "ipv4_prefix",
      filter_fields: ["device_uid", "if_name", "ipv4_prefix", "ipv6_prefix", "vlan", "vrf"],
      numeric_fields: ["vlan"],
      exact_fields: ["device_uid", "vrf"],
      downsample: false
    },
    %{
      id: "horizon_outages",
      label: "Horizon Outages",
      route: "/observability/horizon",
      supported_shapes: [:rows],
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "outage_id",
        "status",
        "severity",
        "entity_type",
        "entity_key",
        "region",
        "covering_prefix",
        "origin_asn",
        "corroborating_pop_count",
        "avg_forwarding_loss_pct",
        "avg_synthetic_failure_pct"
      ],
      numeric_fields: [
        "origin_asn",
        "corroborating_pop_count",
        "avg_forwarding_loss_pct",
        "avg_synthetic_failure_pct"
      ],
      exact_fields: ["outage_id", "status", "severity", "entity_type", "covering_prefix"],
      known_values: %{
        "status" => ["active", "resolved", "cleared"],
        "severity" => ["critical", "major", "minor", "warning"],
        "entity_type" => ["asn", "prefix", "region", "provider", "unknown"]
      },
      downsample: false
    },
    %{
      id: "horizon_bgp",
      label: "Horizon BGP Anomalies",
      route: "/observability/horizon",
      supported_shapes: [:rows],
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "kind",
      filter_fields: [
        "event_id",
        "kind",
        "level",
        "prefix",
        "origin_asn",
        "rpki_status",
        "caida_leak_inference",
        "watchlist_id",
        "client_label",
        "pathsense_score",
        "pathsense_band",
        "pathsense_model_date"
      ],
      numeric_fields: ["origin_asn", "pathsense_score"],
      exact_fields: ["event_id", "level", "prefix"],
      default_exact_fields: ["pathsense_band", "pathsense_model_date"],
      known_values: %{
        "level" => ["critical", "warning", "info"]
      },
      downsample: false
    },
    %{
      id: "horizon_zombies",
      label: "Horizon BGP Zombies",
      route: "/observability/horizon",
      supported_shapes: [:rows],
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "episode_id",
        "status",
        "prefix",
        "origin_asn",
        "divergence_pct",
        "is_beacon"
      ],
      numeric_fields: ["origin_asn", "divergence_pct"],
      boolean_fields: ["is_beacon"],
      exact_fields: ["episode_id", "status", "prefix"],
      known_values: %{
        "status" => ["active", "resolved", "cleared"],
        "is_beacon" => ["true", "false"]
      },
      downsample: false
    },
    %{
      id: "horizon_paths",
      label: "Horizon Multipath Hops",
      route: "/observability/horizon",
      supported_shapes: [:rows],
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "target_id",
      filter_fields: [
        "round_id",
        "target_id",
        "pop_id",
        "hop_ttl",
        "hop_ip",
        "router_alias_id",
        "asn",
        "as_org",
        "is_cloud",
        "cloud_provider",
        "cloud_region",
        "forwarding_loss_pct",
        "avg_rtt_ms",
        "mtu_blackhole_detected"
      ],
      numeric_fields: ["hop_ttl", "asn", "forwarding_loss_pct", "avg_rtt_ms"],
      boolean_fields: ["is_cloud", "mtu_blackhole_detected"],
      address_fields: ["hop_ip"],
      exact_fields: [
        "round_id",
        "target_id",
        "pop_id",
        "router_alias_id",
        "cloud_provider",
        "cloud_region"
      ],
      known_values: %{
        "is_cloud" => ["true", "false"],
        "mtu_blackhole_detected" => ["true", "false"]
      },
      downsample: false
    },
    %{
      id: "horizon_isp_accountability",
      label: "Horizon ISP Accountability",
      route: "/observability/horizon",
      supported_shapes: [:rows],
      default_time: "last_24h",
      default_sort_field: "bucket_hour",
      default_sort_dir: "desc",
      default_filter_field: "target_id",
      filter_fields: [
        "asn",
        "as_org",
        "target_id",
        "forwarding_loss_pct",
        "avg_rtt_ms",
        "max_rtt_ms",
        "mtu_blackhole_count",
        "min_effective_mtu",
        "active_outage_count",
        "bgp_anomaly_count",
        "bgp_zombie_count",
        "first_blame_tier",
        "sample_count"
      ],
      numeric_fields: [
        "asn",
        "forwarding_loss_pct",
        "avg_rtt_ms",
        "max_rtt_ms",
        "mtu_blackhole_count",
        "min_effective_mtu",
        "active_outage_count",
        "bgp_anomaly_count",
        "bgp_zombie_count",
        "sample_count"
      ],
      exact_fields: ["target_id", "first_blame_tier"],
      known_values: %{
        "first_blame_tier" => [
          "bgp_hijack",
          "bgp_route_leak",
          "bgp_anomaly",
          "bgp_zombie",
          "active_outage",
          "pmtud_blackhole",
          "customer_lan",
          "isp_transit",
          "healthy"
        ]
      },
      downsample: false
    },
    %{
      id: "field_survey_sessions",
      label: "FieldSurvey Sessions",
      route: "/spatial/field-surveys",
      default_time: "",
      default_sort_field: "updated_at",
      default_sort_dir: "desc",
      default_filter_field: "site_id",
      filter_fields: [
        "session_id",
        "user_id",
        "site_id",
        "site_name",
        "building_id",
        "building_name",
        "floor_id",
        "floor_name",
        "floor_index",
        "tags",
        "has_floorplan"
      ],
      array_fields: ["tags"],
      boolean_fields: ["has_floorplan"],
      downsample: false
    },
    %{
      id: "field_survey_rasters",
      label: "FieldSurvey Rasters",
      route: "/spatial/field-surveys",
      default_time: "",
      default_sort_field: "generated_at",
      default_sort_dir: "desc",
      default_filter_field: "site_id",
      filter_fields: [
        "raster_id",
        "session_id",
        "user_id",
        "overlay_type",
        "selector_type",
        "selector_value",
        "site_id",
        "site_name",
        "building_id",
        "building_name",
        "floor_id",
        "floor_name",
        "floor_index",
        "tags",
        "has_floorplan"
      ],
      array_fields: ["tags"],
      boolean_fields: ["has_floorplan"],
      downsample: false
    },
    %{
      id: "field_survey_artifacts",
      label: "FieldSurvey Artifacts",
      route: "/spatial/field-surveys",
      default_time: "",
      default_sort_field: "uploaded_at",
      default_sort_dir: "desc",
      default_filter_field: "artifact_type",
      filter_fields: [
        "artifact_id",
        "session_id",
        "user_id",
        "artifact_type",
        "content_type",
        "object_key",
        "sha256",
        "site_id",
        "site_name",
        "building_id",
        "building_name",
        "floor_id",
        "floor_name",
        "floor_index",
        "tags"
      ],
      array_fields: ["tags"],
      downsample: false
    },
    %{
      id: "field_survey_rf_observations",
      label: "FieldSurvey RF Observations",
      route: "/spatial/field-surveys",
      default_time: "last_1h",
      default_sort_field: "captured_at",
      default_sort_dir: "desc",
      default_filter_field: "bssid",
      filter_fields: [
        "id",
        "session_id",
        "sidekick_id",
        "radio_id",
        "interface_name",
        "bssid",
        "ssid",
        "frame_type",
        "frequency_mhz",
        "channel",
        "rssi_dbm",
        "noise_floor_dbm",
        "snr_db"
      ],
      downsample: false
    },
    %{
      id: "field_survey_pose_samples",
      label: "FieldSurvey Pose Samples",
      route: "/spatial/field-surveys",
      default_time: "last_1h",
      default_sort_field: "captured_at",
      default_sort_dir: "desc",
      default_filter_field: "session_id",
      filter_fields: [
        "id",
        "session_id",
        "scanner_device_id",
        "tracking_quality",
        "x",
        "y",
        "z"
      ],
      downsample: false
    },
    %{
      id: "field_survey_rf_pose_matches",
      label: "FieldSurvey RF/Pose Matches",
      route: "/spatial/field-surveys",
      default_time: "last_1h",
      default_sort_field: "rf_captured_at",
      default_sort_dir: "desc",
      default_filter_field: "bssid",
      filter_fields: [
        "rf_observation_id",
        "pose_sample_id",
        "session_id",
        "sidekick_id",
        "radio_id",
        "interface_name",
        "bssid",
        "ssid",
        "frame_type",
        "frequency_mhz",
        "channel",
        "rssi_dbm",
        "pose_offset_nanos",
        "scanner_device_id",
        "tracking_quality"
      ],
      downsample: false
    },
    %{
      id: "field_survey_spectrum_observations",
      label: "FieldSurvey Spectrum Observations",
      route: "/spatial/field-surveys",
      default_time: "last_1h",
      default_sort_field: "captured_at",
      default_sort_dir: "desc",
      default_filter_field: "sdr_id",
      filter_fields: [
        "id",
        "session_id",
        "sidekick_id",
        "sdr_id",
        "device_kind",
        "serial_number",
        "sweep_id",
        "start_frequency_hz",
        "stop_frequency_hz",
        "sample_count"
      ],
      downsample: false
    },
    %{
      id: "wifi_sites",
      label: "WiFi Sites",
      route: "/devices/wifi",
      default_time: "",
      default_sort_field: "collection_timestamp",
      default_sort_dir: "desc",
      default_filter_field: "site_code",
      filter_fields: @wifi_site_filter_fields,
      numeric_fields: @wifi_site_numeric_fields,
      array_fields: ["all_server_groups", "controller_names", "controllers"],
      downsample: false
    },
    %{
      id: "wifi_site_snapshots",
      label: "WiFi Site Snapshots",
      route: "/devices/wifi",
      default_time: "last_24h",
      default_sort_field: "collection_timestamp",
      default_sort_dir: "desc",
      default_filter_field: "site_code",
      filter_fields: [
        "id",
        "source_id",
        "batch_id",
        "site_code",
        "iata",
        "ap_count",
        "up_count",
        "down_count",
        "wlc_count",
        "server_group",
        "cluster",
        "aaa_profile",
        "all_server_groups",
        "controller_names",
        "controllers"
      ],
      numeric_fields: ["ap_count", "up_count", "down_count", "wlc_count"],
      array_fields: ["all_server_groups", "controller_names", "controllers"],
      downsample: false
    },
    %{
      id: "wifi_aps",
      label: "WiFi Access Points",
      route: "/devices/wifi",
      default_time: "last_24h",
      default_sort_field: "collection_timestamp",
      default_sort_dir: "desc",
      default_filter_field: "hostname",
      filter_fields: @wifi_device_filter_fields ++ ["vendor_name", "vendor"],
      numeric_fields: @wifi_device_numeric_fields,
      downsample: false
    },
    %{
      id: "wifi_controllers",
      label: "WiFi Controllers",
      route: "/devices/wifi",
      default_time: "last_24h",
      default_sort_field: "collection_timestamp",
      default_sort_dir: "desc",
      default_filter_field: "hostname",
      filter_fields: @wifi_device_filter_fields ++ ["aos_version", "base_mac", "psu_status"],
      numeric_fields: @wifi_device_numeric_fields,
      downsample: false
    },
    %{
      id: "wifi_radius_groups",
      label: "WiFi RADIUS Groups",
      route: "/devices/wifi",
      default_time: "last_24h",
      default_sort_field: "collection_timestamp",
      default_sort_dir: "desc",
      default_filter_field: "server_group",
      filter_fields: [
        "id",
        "source_id",
        "batch_id",
        "controller_device_uid",
        "site_code",
        "iata",
        "site_name",
        "region",
        "latitude",
        "lat",
        "longitude",
        "lon",
        "lng",
        "controller_alias",
        "controller",
        "aaa_profile",
        "server_group",
        "cluster",
        "all_server_groups",
        "status"
      ],
      numeric_fields: @wifi_device_numeric_fields,
      array_fields: ["all_server_groups"],
      downsample: false
    },
    %{
      id: "wifi_fleet_history",
      label: "WiFi Fleet History",
      route: "/devices/wifi",
      default_time: "",
      default_sort_field: "build_date",
      default_sort_dir: "desc",
      default_filter_field: "build_date",
      filter_fields: [
        "source_id",
        "batch_id",
        "build_date",
        "date",
        "ap_total",
        "count_2xx",
        "count_3xx",
        "count_4xx",
        "count_5xx",
        "count_6xx",
        "count_7xx",
        "count_other",
        "count_ap325",
        "pct_6xx",
        "pct_legacy",
        "site_count"
      ],
      numeric_fields: [
        "ap_total",
        "count_2xx",
        "count_3xx",
        "count_4xx",
        "count_5xx",
        "count_6xx",
        "count_7xx",
        "count_other",
        "count_ap325",
        "pct_6xx",
        "pct_legacy",
        "site_count"
      ],
      downsample: false
    },
    %{
      id: "wifi_site_references",
      label: "WiFi Site References",
      route: "/devices/wifi",
      default_time: "",
      default_sort_field: "updated_at",
      default_sort_dir: "desc",
      default_filter_field: "site_code",
      filter_fields: [
        "source_id",
        "site_code",
        "iata",
        "name",
        "site_name",
        "site_type",
        "region",
        "latitude",
        "lat",
        "longitude",
        "lon",
        "lng",
        "reference_hash"
      ],
      numeric_fields: ["latitude", "lat", "longitude", "lon", "lng"],
      downsample: false
    },
    %{
      id: "alerts",
      label: "Alerts",
      route: "/observability/alerts",
      route_params: %{},
      default_time: "last_7d",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "title",
      filter_fields: [
        "id",
        "title",
        "status",
        "severity",
        "source_type",
        "source_id",
        "device_uid",
        "agent_uid",
        "event_id"
      ],
      exact_fields: ["event_id"],
      downsample: false
    },
    %{
      id: "logs",
      label: "Logs",
      route: "/observability/logs",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "message",
      filter_fields: [
        "uid",
        "id",
        "device_id",
        "source_device_uid",
        "gateway_id",
        "agent_id",
        "severity",
        "severity_text",
        "severity_number",
        "source",
        "source_ip",
        "service_name",
        "service",
        "host",
        "hostname",
        "body",
        "message",
        "event_name",
        "facility",
        "scope_name",
        "scope_version",
        "trace_id",
        "span_id",
        "ingest_identity",
        "ingest_agent_id",
        "ingest_partition"
      ],
      numeric_fields: ["severity_number"],
      # Canonical normalized OTel severity texts (see log_promotion_parser.ex).
      known_values: %{
        "severity_text" => ["FATAL", "ERROR", "WARN", "INFO", "DEBUG"]
      },
      downsample: false
    },
    %{
      id: "otel_trace_summaries",
      label: "Traces",
      route: "/observability/traces",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "trace_id",
      filter_fields: [
        "trace_id",
        # Matches any participating span (`service_set`), not only the root.
        # Exact names and lists only: SRQL rejects `%` wildcards on this field.
        "service_name",
        "root_service_name",
        "root_span_name",
        "error_count",
        "span_count",
        "duration_ms"
      ],
      numeric_fields: ["error_count", "span_count", "duration_ms"],
      downsample: false
    },
    %{
      id: "otel_traces",
      label: "Spans",
      route: "/observability/traces",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "trace_id",
      filter_fields: [
        "trace_id",
        "span_id",
        "parent_span_id",
        "service_name",
        "name",
        "status_code",
        "ingest_identity",
        "ingest_agent_id",
        "ingest_partition"
      ],
      numeric_fields: ["status_code"],
      downsample: false
    },
    %{
      # SRQL parses `in:traces` as an alias of `in:otel_traces` (span rows).
      id: "traces",
      label: "Spans",
      route: "/observability/traces",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "trace_id",
      filter_fields: [
        "trace_id",
        "span_id",
        "parent_span_id",
        "service_name",
        "name",
        "status_code",
        "ingest_identity",
        "ingest_agent_id",
        "ingest_partition"
      ],
      numeric_fields: ["status_code"],
      downsample: false
    },
    %{
      # Catalog of OTel `service.name` values that reported logs, traces or
      # metrics -- not monitored service checks (`in:services`). Access is the
      # any-of `observability.{logs,traces,metrics}.view` set; `signal:` is
      # intersected with the caller's permitted signals by SRQL itself.
      id: "otel_services",
      label: "OTel Services",
      route: "/observability/logs",
      route_params: %{},
      default_time: "",
      default_sort_field: "last_seen",
      default_sort_dir: "desc",
      default_filter_field: "service_name",
      filter_fields: ["service_name", "signal"],
      known_values: %{"signal" => ["logs", "traces", "metrics"]},
      array_fields: ["signals"],
      timestamp_fields: ["last_seen", "logs_last_seen", "traces_last_seen", "metrics_last_seen"],
      downsample: false
    },
    %{
      id: "otel_metrics",
      label: "Metrics",
      route: "/observability/metrics",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "trace_id",
      filter_fields: [
        "trace_id",
        "span_id",
        "service_name",
        "span_name",
        "metric_type",
        "is_slow",
        "ingest_identity",
        "ingest_agent_id",
        "ingest_partition"
      ],
      boolean_fields: ["is_slow"],
      downsample: false
    },
    %{
      # Real OTLP metric data points (sum/gauge/histogram) written by the
      # EventWriter pipeline — distinct from the span-derived samples in
      # `otel_metrics`. SRQL also accepts the `metric_points` alias.
      id: "otel_metric_points",
      label: "OTLP Metrics",
      route: "/observability/metrics",
      route_params: %{"mview" => "points"},
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "metric_name",
        "service_name",
        "metric_type",
        "unit",
        "temporality",
        "ingest_identity",
        "ingest_agent_id",
        "ingest_partition"
      ],
      downsample: false
    },
    %{
      id: "threat_intel_matches",
      label: "Threat Intel Matches",
      route: "/security/threat-intel",
      default_time: "",
      default_sort_field: "evaluated_at",
      default_sort_dir: "desc",
      default_filter_field: "source",
      filter_fields: [
        "observed_ip",
        "ip",
        "source",
        "label",
        "indicator",
        "indicator_id",
        "indicator_type",
        "severity",
        "confidence",
        "match_kind",
        "stale",
        "status"
      ],
      numeric_fields: ["severity", "confidence"],
      address_fields: ["observed_ip", "ip", "indicator"],
      examples: [
        "in:threat_intel_matches source:alienvault_otx sort:evaluated_at:desc limit:100",
        "in:threat_intel_matches observed_ip:198.51.100.10",
        "in:flows threat_matched:true time:last_24h sort:time:desc limit:100"
      ],
      downsample: false
    },
    %{
      id: "flows",
      label: "Flows",
      route: "/observability/netflows",
      route_params: %{},
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "src_endpoint_ip",
      # Row / table explorer allowlist (broader than chart path).
      filter_fields: [
        "src_endpoint_ip",
        "src_ip",
        "dst_endpoint_ip",
        "dst_ip",
        # Bidirectional: matches either endpoint, like the bare `near:` / `tag:` forms.
        "ip",
        "endpoint_ip",
        "cidr",
        "src_endpoint_port",
        "src_port",
        "dst_endpoint_port",
        "dst_port",
        # Bidirectional port (either side of the 5-tuple). Prefer `port:22` over
        # unsupported boolean OR: `(dst_port:22 OR src_port:22)`.
        # NOTE: bare `port` is row-only — downsample rejects it (see filter_fields_downsample).
        "port",
        "endpoint_port",
        "protocol_group",
        "protocol_name",
        "protocol_num",
        "proto",
        "direction",
        "app",
        "sampler_address",
        "exporter_name",
        "input_snmp",
        "in_if_index",
        "output_snmp",
        "out_if_index",
        "in_if_name",
        "out_if_name",
        "in_if_speed_bps",
        "out_if_speed_bps",
        "src_country_iso2",
        "dst_country_iso2",
        "src_cidr",
        "dst_cidr",
        "device_id",
        "tag",
        "src_tag",
        "dst_tag",
        "near",
        "src_near",
        "dst_near",
        "threat_matched",
        "threat_source",
        "threat_indicator",
        "threat_observed_ip",
        "threat_severity"
      ],
      # Chart / `bucket:` path only — must stay a projection of
      # rust/srql/.../downsample/filters.rs `flows_filter_clause` arms.
      # Excludes: port, tag*, near*, geo countries, and device_id.
      filter_fields_downsample: [
        "src_endpoint_ip",
        "src_ip",
        "dst_endpoint_ip",
        "dst_ip",
        "ip",
        "endpoint_ip",
        "src_cidr",
        "dst_cidr",
        "cidr",
        "src_endpoint_port",
        "src_port",
        "dst_endpoint_port",
        "dst_port",
        "protocol_name",
        "protocol_num",
        "proto",
        "protocol_group",
        "app",
        "direction",
        "sampler_address",
        "exporter_name",
        "input_snmp",
        "in_if_index",
        "output_snmp",
        "out_if_index",
        "in_if_name",
        "out_if_name",
        "in_if_speed_bps",
        "out_if_speed_bps"
      ],
      # Address-shaped fields default to `equals`, not `contains` (see address_fields/1).
      address_fields: [
        "src_endpoint_ip",
        "src_ip",
        "dst_endpoint_ip",
        "dst_ip",
        "sampler_address"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "sum",
      default_value_field: "bytes_total",
      default_series_field: "app",
      value_fields: [
        "bytes_total",
        "packets_total",
        "bytes_in",
        "bytes_out",
        "packets_in",
        "packets_out"
      ],
      series_fields: [
        "protocol_group",
        "protocol_name",
        "app",
        "dst_port",
        "src_ip",
        "dst_ip",
        "direction",
        "sampler_address",
        "exporter_name",
        "in_if_name",
        "out_if_name",
        "src_cidr",
        "dst_cidr"
      ]
    },
    %{
      id: "attributed_flows",
      label: "Attributed Flows",
      route: "/observability/flows/attributed",
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "process",
      filter_fields: [
        "attribution_status",
        "pid",
        "process",
        "process_name",
        "comm",
        "cmdline",
        "uid",
        "container_id",
        "agent_id",
        "pod_namespace",
        "pod_name",
        "pod_uid",
        "container_name",
        "image",
        "runtime_source",
        "service_name",
        "gateway_name",
        "exposure_class",
        "route_name",
        "public_endpoint_namespace",
        "src_endpoint_ip",
        "src_ip",
        "dst_endpoint_ip",
        "dst_ip",
        # Bidirectional either-endpoint matchers (same as raw flows).
        "ip",
        "endpoint_ip",
        "src_endpoint_port",
        "src_port",
        "dst_endpoint_port",
        "dst_port",
        "port",
        "endpoint_port",
        "protocol_name",
        "protocol_num",
        "proto",
        "protocol_group",
        "direction",
        "app",
        "sampler_address",
        "tag",
        "src_tag",
        "dst_tag",
        "threat_matched",
        "threat_source",
        "threat_indicator",
        "threat_observed_ip",
        "threat_severity"
      ],
      numeric_fields: [
        "pid",
        "uid",
        "src_endpoint_port",
        "dst_endpoint_port",
        "port",
        "endpoint_port",
        "protocol_num",
        "proto"
      ],
      address_fields: [
        "src_endpoint_ip",
        "src_ip",
        "dst_endpoint_ip",
        "dst_ip",
        "ip",
        "endpoint_ip",
        "sampler_address"
      ],
      downsample: false
    },
    %{
      id: "services",
      label: "Services",
      route: "/services",
      default_time: "last_7d",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "service_type",
      filter_fields: [
        "uid",
        "service_id",
        "gateway_id",
        "service_type",
        "service_status",
        "name",
        "port",
        "protocol"
      ],
      downsample: false
    },
    %{
      id: "camera_sources",
      label: "Cameras",
      route: "/cameras",
      default_time: "",
      default_sort_field: "display_name",
      default_sort_dir: "asc",
      default_filter_field: "display_name",
      filter_fields: [
        "display_name",
        "vendor",
        "device_uid",
        "availability_status",
        "assigned_agent_id",
        "assigned_gateway_id",
        "vendor_camera_id",
        "sensor_kind",
        "last_event_type",
        "viewable",
        "lifecycle_state",
        "retired_reason",
        "include_retired",
        "group",
        "region",
        "model"
      ],
      # Retired cameras are hidden unless the query asks: `include_retired:true`, or a
      # `lifecycle_state` / `retired_reason` filter. Missing cameras stay listed.
      boolean_fields: ["viewable", "include_retired"],
      known_values: %{
        "viewable" => ["true", "false"],
        "include_retired" => ["true", "false"],
        "sensor_kind" => ["camera", "radar"],
        "lifecycle_state" => ["active", "missing", "retired"],
        "retired_reason" => ["device_deleted", "vendor_removed", "operator_removed"]
      },
      downsample: false
    },
    # Kubernetes public VIP / Gateway ownership inventory (cluster-plane).
    %{
      id: "public_endpoints",
      label: "Public Endpoints",
      route: "/inventory/public-endpoints",
      default_time: "",
      default_sort_field: "ip",
      default_sort_dir: "asc",
      default_filter_field: "ip",
      filter_fields: [
        "ip",
        "hostname",
        "port",
        "protocol",
        "namespace",
        "cluster_id",
        "exposure_class",
        "service_name",
        "gateway_name",
        "route_name",
        "route_kind",
        "metallb_pool"
      ],
      known_values: %{
        "exposure_class" => ["LoadBalancer", "Gateway", "ExternalIP"],
        "protocol" => ["TCP", "UDP", "SCTP"]
      },
      downsample: false
    },
    # L7 Web Property inventory (platform.web_properties).
    %{
      id: "websites",
      label: "Websites",
      route: "/websites",
      default_time: "",
      default_sort_field: "name",
      default_sort_dir: "asc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "name",
        "canonical_origin",
        "environment",
        "edge_provider",
        "rum_enabled",
        "anonymize_client_ip",
        "tls_issuer",
        "allowed_origins",
        "observed_vips",
        "tag"
      ],
      boolean_fields: ["rum_enabled", "anonymize_client_ip"],
      array_fields: ["allowed_origins", "observed_vips"],
      address_fields: ["observed_vips"],
      exact_fields: ["id", "tag"],
      timestamp_fields: ["tls_not_after", "last_posture_checked_at", "created_at", "updated_at"],
      known_values: %{
        "environment" => ["production", "staging", "development", "internal"],
        "edge_provider" => ["akamai", "cloudflare", "fastly", "cloudfront", "envoy_gateway", "direct"],
        "rum_enabled" => ["true", "false"]
      },
      downsample: false
    },
    # Boomerang Real User Monitoring beacons (platform.rum_beacons / serviceradar.rum_beacons).
    %{
      id: "rum",
      label: "Web RUM",
      route: "/explore",
      default_time: "last_24h",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "metric_path",
      filter_fields: [
        "web_property_id",
        "beacon_id",
        "canonical_origin",
        "environment",
        "url",
        "host",
        "path",
        "metric_path",
        "referrer",
        "page_group",
        "initiator",
        "trace_id",
        "span_id",
        "session_id",
        "device_type",
        "browser",
        "os",
        "lcp_ms",
        "inp_ms",
        "cls",
        "fcp_ms",
        "ttfb_ms",
        "page_load_ms",
        "dns_ms",
        "connect_ms",
        "tls_ms",
        "dom_ready_ms",
        "rage_clicks",
        "js_errors",
        "http_status",
        "has_error",
        "cdn_provider",
        "cdn_cache_status",
        "cdn_edge_rtt_ms",
        "cdn_origin_rtt_ms",
        "cdn_pop",
        "client_ip",
        "client_ip_anonymized",
        "country",
        "region",
        "city",
        "asn",
        "as_org",
        "prefix_tag"
      ],
      boolean_fields: ["has_error", "client_ip_anonymized"],
      numeric_fields: [
        "lcp_ms",
        "inp_ms",
        "cls",
        "fcp_ms",
        "ttfb_ms",
        "page_load_ms",
        "dns_ms",
        "connect_ms",
        "tls_ms",
        "dom_ready_ms",
        "rage_clicks",
        "js_errors",
        "http_status",
        "cdn_edge_rtt_ms",
        "cdn_origin_rtt_ms",
        "asn"
      ],
      stats_fields: [
        "lcp_ms",
        "inp_ms",
        "cls",
        "fcp_ms",
        "ttfb_ms",
        "dom_ready_ms",
        "dns_ms",
        "connect_ms",
        "tls_ms",
        "page_load_ms",
        "cdn_edge_rtt_ms",
        "cdn_origin_rtt_ms",
        "rage_clicks",
        "js_errors",
        "has_error",
        "metric_path",
        "path",
        "canonical_origin",
        "environment",
        "device_type",
        "browser",
        "os",
        "cdn_provider",
        "cdn_cache_status",
        "cdn_pop",
        "prefix_tag",
        "country",
        "asn",
        "as_org",
        "web_property_id"
      ],
      exact_fields: [
        "web_property_id",
        "beacon_id",
        "trace_id",
        "span_id",
        "session_id",
        "country",
        "asn",
        "http_status"
      ],
      timestamp_fields: ["observed_at", "created_at"],
      known_values: %{
        "environment" => ["production", "staging", "development", "internal"],
        "has_error" => ["true", "false"],
        "cdn_cache_status" => ["HIT", "MISS", "BYPASS", "REFRESH_HIT"]
      },
      downsample: false
    },
    %{
      id: "service_availability",
      label: "Service Availability",
      route: "/services",
      default_time: "last_1h",
      default_sort_field: "last_observed_at",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: [
        "uid",
        "service_name",
        "service_key",
        "service_kind",
        "descriptor_id",
        "status",
        "available",
        "summary",
        "gateway_id",
        "agent_id",
        "partition"
      ],
      boolean_fields: ["available"],
      downsample: false
    },
    %{
      id: "monitored_services",
      label: "Monitored Services",
      route: "/services",
      default_time: "last_1h",
      default_sort_field: "display_name",
      default_sort_dir: "asc",
      default_filter_field: "display_name",
      filter_fields: [
        "uid",
        "display_name",
        "service_name",
        "service_key",
        "service_kind",
        "protocol",
        "host",
        "status",
        "available",
        "gateway_id",
        "agent_id",
        "partition"
      ],
      boolean_fields: ["available"],
      downsample: false
    },
    %{
      id: "endpoint_inventory_status",
      label: "Endpoint Inventory Status",
      route: "/inventory/software",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "last_scan_at",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "device_uid",
        "device_id",
        "agent_id",
        "scan_id",
        "state",
        "coverage_state",
        "coverage",
        "current",
        "freshness",
        "freshness_verdict",
        "package_set_hash",
        "upload_reason"
      ],
      boolean_fields: ["current"],
      downsample: false
    },
    %{
      id: "endpoint_packages",
      label: "Endpoint Packages",
      route: "/inventory/software",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "updated_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "device_uid",
        "device_id",
        "agent_id",
        "package_id",
        "endpoint_package_ref",
        "name",
        "package",
        "version",
        "architecture",
        "arch",
        "package_manager",
        "manager",
        "ecosystem",
        "purl",
        "purl_canonical",
        "canonical_purl",
        "raw_purl",
        "supplier",
        "license",
        "source",
        "current",
        "cpe",
        "cpes",
        "cve",
        "cve_id",
        "kev"
      ],
      boolean_fields: ["current", "kev"],
      array_fields: ["cpes"],
      downsample: false
    },
    %{
      id: "network_config_revisions",
      label: "Config Revisions",
      route: "/ncm",
      supported_shapes: [:rows],
      default_time: "last_30d",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "config_kind",
        "source",
        "vendor_syntax",
        "content_hash",
        "changed",
        "text"
      ],
      array_fields: [],
      downsample: false
    },
    %{
      id: "network_config_stanzas",
      label: "Config Stanzas",
      route: "/ncm",
      supported_shapes: [:rows],
      default_time: "last_7d",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "stanza_kind",
      filter_fields: [
        "device_uid",
        "config_kind",
        "stanza_kind",
        "parent_stanza_key",
        "stanza_key",
        "body_hash",
        "change_type",
        "changed",
        "text"
      ],
      array_fields: [],
      downsample: false
    },
    %{
      id: "network_config_compliance",
      label: "Config Compliance",
      route: "/ncm",
      supported_shapes: [:rows],
      default_time: "last_30d",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "status",
      filter_fields: ["device_uid", "status", "pack_name"],
      array_fields: [],
      downsample: false
    },
    %{
      id: "ncm_executions",
      label: "NCM Executions",
      route: "/ncm",
      supported_shapes: [:rows],
      default_time: "last_30d",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "state",
      filter_fields: ["kind", "state", "vendor_syntax"],
      array_fields: [],
      downsample: false
    },
    %{
      id: "endpoint_vulnerability_assessments",
      label: "Vulnerability Assessments",
      route: "/inventory/software",
      supported_shapes: [:rows],
      default_time: "",
      # Actionability, KEV, exploit availability, CVSS, and recency form the
      # engine's compound default. An empty UI default preserves all of it.
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "cve_id",
      filter_fields: [
        "id",
        "device_uid",
        "device_id",
        "agent_id",
        "cve",
        "cve_id",
        "advisory_id",
        "provider",
        "feed_key",
        "assessment",
        "disposition",
        "authority",
        "authority_generation",
        "authority_as_of",
        "applicability_reason",
        "freshness",
        "source_scope",
        "package_identity_key",
        "package_type",
        "package_manager",
        "ecosystem",
        "package_namespace",
        "namespace",
        "package_release",
        "release",
        "distro",
        "package_name",
        "name",
        "installed_version",
        "package_version",
        "version",
        "package_purl",
        "purl",
        "purl_canonical",
        "source_package",
        "source_version",
        "binary_package",
        "architecture",
        "version_scheme",
        "fixed_version",
        "status",
        "severity",
        "kev",
        "exploit_available",
        "cvss_score",
        "package_id",
        "endpoint_package_ref",
        "inventory_package_ref",
        "scan_ref",
        "epss_score",
        "due_date",
        "ransomware_use"
      ],
      exact_fields: [
        "id",
        "device_uid",
        "device_id",
        "agent_id",
        "feed_key",
        "assessment",
        "disposition",
        "authority",
        "applicability_reason",
        "freshness",
        "source_scope",
        "package_identity_key",
        "package_type",
        "package_manager",
        "ecosystem",
        "package_namespace",
        "namespace",
        "package_release",
        "release",
        "distro",
        "architecture",
        "version_scheme",
        "status",
        "severity",
        "package_id",
        "endpoint_package_ref",
        "inventory_package_ref",
        "scan_ref",
        "due_date",
        "ransomware_use"
      ],
      boolean_fields: ["kev", "exploit_available"],
      numeric_fields: ["authority_generation", "cvss_score", "epss_score"],
      timestamp_fields: ["authority_as_of"],
      stats_fields: [
        "severity",
        "kev",
        "exploit_available",
        "provider",
        "feed_key",
        "cve_id",
        "device_uid",
        "status",
        "assessment",
        "disposition",
        "freshness",
        "authority",
        "source_scope",
        "package_release"
      ],
      downsample: false
    },
    %{
      id: "slo_evaluations",
      label: "SLO Evaluations",
      route: "/explore",
      default_time: "last_24h",
      default_sort_field: "evaluated_at",
      default_sort_dir: "desc",
      default_filter_field: "severity",
      filter_fields: [
        "uid",
        "slo_key",
        "slo_name",
        "owner",
        "compliance_state",
        "severity",
        "status",
        "service_key",
        "service_kind",
        "partition"
      ],
      numeric_fields: ["budget_remaining_basis_points", "burn_rate_short"],
      downsample: false
    },
    %{
      id: "mtr_hops",
      label: "MTR Hops",
      route: "/diagnostics/mtr",
      default_time: "last_24h",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "addr",
      filter_fields:
        [
          "trace_id",
          "target_ip",
          "device_id",
          "addr",
          "hostname",
          "asn",
          "asn_org",
          "hop_number"
        ] ++ @mtr_hop_reply_type_fields,
      boolean_fields: [],
      numeric_fields: @mtr_hop_reply_type_fields,
      downsample: false,
      stats: true,
      stats_agg_fields:
        ["loss_pct", "avg_us", "min_us", "max_us", "jitter_us", "sent", "received"] ++
          @mtr_hop_reply_type_fields,
      stats_group_fields: ["addr", "asn", "asn_org", "hop_number", "target_ip", "device_id"]
    },
    %{
      id: "mtr_traces",
      label: "MTR Traces",
      route: "/diagnostics/mtr",
      default_time: "",
      default_sort_field: "time",
      default_sort_dir: "desc",
      default_filter_field: "target",
      filter_fields:
        [
          "target",
          "target_ip",
          "agent_id",
          "protocol",
          "check_name",
          "device_id",
          "target_reached",
          "error"
        ] ++ @mtr_trace_handshake_fields,
      boolean_fields: ["target_reached"],
      numeric_fields: @mtr_trace_handshake_fields,
      downsample: false,
      stats: true,
      # target_reached aggregates as a 0/1 indicator, so avg(target_reached) is the
      # reach rate -- the endpoint signal hop metrics cannot express, because a
      # trace that never reached its target has no terminal hop to measure.
      stats_agg_fields: ["total_hops", "target_reached"] ++ @mtr_trace_handshake_fields,
      stats_group_fields: [
        "target_ip",
        "target",
        "device_id",
        "agent_id",
        "protocol",
        "check_name"
      ]
    },
    %{
      id: "interfaces",
      label: "Interfaces",
      route: "/interfaces",
      default_time: "last_7d",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "uid",
      filter_fields: [
        "uid",
        "device_id",
        "interface_uid",
        "if_name",
        "if_index",
        "mac",
        "ip_addresses",
        "admin_status",
        "oper_status",
        "oper_status_changed_at",
        "prev_if_oper_status",
        "last_up_at",
        "favorited",
        "metrics_enabled",
        "latest"
      ],
      boolean_fields: ["favorited", "metrics_enabled", "latest"],
      downsample: false
    },
    %{
      id: "timeseries_metrics",
      label: "Timeseries Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "metric_name",
        "metric_type",
        "uid",
        "device_id",
        "interface",
        "collector_id",
        "target_device_ip",
        "partition",
        "if_index",
        "value",
        "series_key"
      ],
      known_values: %{
        "metric_type" => ["gnmi", "snmp", "rperf", "sysmon", "icmp", "http"]
      },
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "metric_name",
      series_fields: [
        "metric_name",
        "metric_type",
        "uid",
        "device_id",
        "interface",
        "collector_id",
        "gateway_id",
        "agent_id",
        "core_id",
        "partition",
        "target_device_ip",
        "if_index"
      ]
    },
    %{
      id: "gnmi_metrics",
      label: "gNMI Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "device_id",
        "uid",
        "interface",
        "metric_name",
        "metric_type",
        "partition",
        "collector_id",
        "gateway_id",
        "agent_id",
        "target_device_ip"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "rate",
      default_series_field: "metric_name",
      series_fields: [
        "metric_name",
        "metric_type",
        "interface",
        "device_id",
        "uid",
        "collector_id",
        "gateway_id",
        "agent_id",
        "partition",
        "target_device_ip"
      ]
    },
    %{
      id: "snmp_metrics",
      label: "SNMP Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "metric_name",
        "uid",
        "device_id",
        "target_device_ip",
        "partition",
        "if_index"
      ],
      downsample: true,
      default_bucket: "5m",
      # Use rate aggregation by default for SNMP metrics (byte counters need rate calculation)
      default_agg: "rate",
      default_series_field: "metric_name",
      series_fields: [
        "metric_name",
        "uid",
        "gateway_id",
        "agent_id",
        "partition",
        "target_device_ip",
        "if_index"
      ]
    },
    %{
      id: "netperf_metrics",
      label: "Netperf Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "metric_name",
        "uid",
        "device_id",
        "target_device_ip",
        "partition",
        "if_index"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "metric_name",
      series_fields: [
        "metric_name",
        "uid",
        "device_id",
        "gateway_id",
        "agent_id",
        "partition",
        "target_device_ip",
        "if_index"
      ]
    },
    %{
      id: "cpu_metrics",
      label: "CPU Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "uid",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "host_id",
        "device_id",
        "uid",
        "partition",
        "cluster",
        "label",
        "core_id"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "uid",
      series_fields: [
        "uid",
        "host_id",
        "gateway_id",
        "agent_id",
        "core_id",
        "label",
        "cluster",
        "partition"
      ]
    },
    %{
      id: "memory_metrics",
      label: "Memory Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "uid",
      filter_fields: ["gateway_id", "agent_id", "host_id", "device_id", "uid", "partition"],
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "uid",
      series_fields: ["uid", "host_id", "gateway_id", "agent_id", "partition"]
    },
    %{
      id: "disk_metrics",
      label: "Disk Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "uid",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "host_id",
        "device_id",
        "uid",
        "partition",
        "mount_point",
        "device_name"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "mount_point",
      series_fields: [
        "uid",
        "host_id",
        "gateway_id",
        "agent_id",
        "partition",
        "mount_point",
        "device_name"
      ]
    },
    %{
      id: "process_metrics",
      label: "Process Metrics",
      route: "/dashboard",
      default_time: "last_24h",
      default_sort_field: "timestamp",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "gateway_id",
        "agent_id",
        "host_id",
        "device_id",
        "uid",
        "partition",
        "name",
        "pid",
        "status"
      ],
      downsample: true,
      default_bucket: "5m",
      default_agg: "avg",
      default_series_field: "name",
      series_fields: [
        "uid",
        "host_id",
        "gateway_id",
        "agent_id",
        "partition",
        "name",
        "pid",
        "status"
      ]
    },
    %{
      id: "interface_settings",
      label: "Interface Settings",
      route: "/devices",
      default_time: "",
      default_sort_field: "updated_at",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: [
        "device_id",
        "interface_uid",
        "favorited",
        "metrics_enabled",
        "threshold_enabled",
        "internet_egress",
        "egress_upstream_asn",
        "egress_vantage_id",
        "egress_port_speed_mbps",
        "tags"
      ],
      boolean_fields: ["favorited", "metrics_enabled", "threshold_enabled", "internet_egress"],
      downsample: false
    },
    %{
      id: "device_graph",
      label: "Device Graph",
      route: "/explore",
      default_time: "",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "device_id",
      filter_fields: ["device_id", "include_topology", "collector_owned", "collector_owned_only"],
      boolean_fields: ["include_topology", "collector_owned", "collector_owned_only"],
      exact_fields: ["device_id"],
      downsample: false
    },
    %{
      id: "graph_dql",
      label: "Topology Graph (DQL)",
      route: "/explore",
      default_time: "",
      default_sort_field: "",
      default_sort_dir: "desc",
      default_filter_field: "dql",
      filter_fields: ["dql", "query"],
      exact_fields: ["dql", "query"],
      downsample: false
    },
    %{
      id: "virtualization_clusters",
      label: "Virtualization Clusters",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "provider",
        "provider_ref",
        "name",
        "cluster",
        "cluster_name",
        "status",
        "version",
        "observed_at"
      ],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "provider" => ["proxmox", "vmware", "kvm", "libvirt"],
        "status" => ["online", "offline", "degraded", "unknown"]
      },
      downsample: false
    },
    %{
      id: "virtualization_hosts",
      label: "Virtualization Hosts",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "cluster_id",
        "provider",
        "provider_ref",
        "name",
        "node",
        "host",
        "host_name",
        "cluster",
        "cluster_name",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "status",
        "version",
        "observed_at"
      ],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "provider" => ["proxmox", "vmware", "kvm", "libvirt"],
        "status" => ["online", "offline", "degraded", "maintenance", "unknown"]
      },
      downsample: false
    },
    %{
      id: "virtualization_guests",
      label: "Virtualization Guests",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "host_id",
        "provider",
        "provider_ref",
        "name",
        "status",
        "runtime_state",
        "guest_type",
        "vmid",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "cluster",
        "cluster_name",
        "node",
        "host",
        "host_name",
        "uptime_seconds",
        "memory_used_bytes",
        "memory_total_bytes",
        "disk_used_bytes",
        "disk_total_bytes",
        "observed_at"
      ],
      numeric_fields: [
        "vmid",
        "uptime_seconds",
        "memory_used_bytes",
        "memory_total_bytes",
        "disk_used_bytes",
        "disk_total_bytes"
      ],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "provider" => ["proxmox", "vmware", "kvm", "libvirt"],
        "guest_type" => ["qemu", "lxc", "vm", "container"],
        "status" => ["running", "stopped", "paused", "suspended", "unknown"]
      },
      downsample: false
    },
    %{
      id: "virtualization_datastores",
      label: "Virtualization Datastores",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "cluster_id",
        "host_id",
        "provider",
        "provider_ref",
        "name",
        "storage",
        "datastore",
        "storage_name",
        "storage_type",
        "status",
        "active",
        "enabled",
        "shared",
        "used_bytes",
        "available_bytes",
        "total_bytes",
        "used_percent",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "cluster",
        "cluster_name",
        "node",
        "host",
        "host_name",
        "observed_at"
      ],
      boolean_fields: ["active", "enabled", "shared"],
      numeric_fields: ["used_bytes", "available_bytes", "total_bytes", "used_percent"],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "storage_type" => ["dir", "lvm", "lvmthin", "zfspool", "nfs", "cifs", "rbd", "cephfs", "pbs"],
        "status" => ["available", "unavailable", "unknown"]
      },
      downsample: false
    },
    %{
      id: "virtualization_host_disks",
      label: "Virtualization Host Disks",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "path",
      filter_fields: [
        "id",
        "host_id",
        "provider",
        "provider_ref",
        "name",
        "path",
        "status",
        "health",
        "size_bytes",
        "wearout",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "cluster",
        "cluster_name",
        "node",
        "host",
        "host_name",
        "observed_at"
      ],
      numeric_fields: ["size_bytes", "wearout"],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "health" => ["PASSED", "OK", "WARNING", "FAILED", "UNKNOWN"]
      },
      downsample: false
    },
    %{
      id: "virtualization_network_interfaces",
      label: "Virtualization Network Interfaces",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "host_id",
        "guest_id",
        "guest_provider_ref",
        "provider",
        "provider_ref",
        "name",
        "interface",
        "iface",
        "interface_type",
        "mac",
        "mac_address",
        "ip",
        "ip_address",
        "source",
        "status",
        "active",
        "exists",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "cluster",
        "cluster_name",
        "node",
        "host",
        "host_name",
        "guest",
        "guest_name",
        "observed_at"
      ],
      boolean_fields: ["active", "exists"],
      address_fields: ["ip", "ip_address"],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "interface_type" => ["bridge", "eth", "bond", "vlan", "ovs", "tap", "veth"]
      },
      downsample: false
    },
    %{
      id: "virtualization_storage_systems",
      label: "Virtualization Storage Systems",
      route: "/inventory/virtualization",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "observed_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "cluster_id",
        "host_id",
        "provider",
        "provider_ref",
        "name",
        "storage_system_type",
        "status",
        "health",
        "ceph_health",
        "device_uid",
        "device_id",
        "uid",
        "host_device_uid",
        "cluster",
        "cluster_name",
        "node",
        "host",
        "host_name",
        "observed_at"
      ],
      timestamp_fields: ["observed_at"],
      known_values: %{
        "storage_system_type" => ["ceph", "zfs", "nfs", "iscsi", "san"],
        "health" => ["HEALTH_OK", "HEALTH_WARN", "HEALTH_ERR"]
      },
      downsample: false
    },
    %{
      id: "timeseries_metric_interface_hourly",
      label: "Interface Metrics (Hourly)",
      route: "/explore",
      default_time: "last_7d",
      default_sort_field: "bucket",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "metric_name",
        "metric_type",
        "device_id",
        "uid",
        "interface",
        "if_index",
        "partition",
        "collector_id",
        "gateway_id",
        "agent_id",
        "target_device_ip"
      ],
      numeric_fields: ["if_index"],
      timestamp_fields: ["bucket"],
      downsample: true,
      default_bucket: "1h",
      default_agg: "avg",
      default_series_field: "metric_name",
      series_fields: ["metric_name", "device_id", "uid", "interface", "if_index", "partition"]
    },
    %{
      id: "timeseries_metric_disk_hourly",
      label: "Disk Metrics (Hourly)",
      route: "/explore",
      default_time: "last_7d",
      default_sort_field: "bucket",
      default_sort_dir: "desc",
      default_filter_field: "metric_name",
      filter_fields: [
        "metric_name",
        "metric_type",
        "device_id",
        "uid",
        "mount_point",
        "partition",
        "collector_id",
        "gateway_id",
        "agent_id"
      ],
      timestamp_fields: ["bucket"],
      downsample: true,
      default_bucket: "1h",
      default_agg: "avg",
      default_series_field: "mount_point",
      series_fields: ["metric_name", "device_id", "uid", "mount_point", "partition"]
    },
    %{
      id: "endpoint_package_catalog",
      label: "Package Catalog",
      route: "/inventory/software",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "updated_at",
      default_sort_dir: "desc",
      default_filter_field: "name",
      filter_fields: [
        "id",
        "package_id",
        "coordinate_key",
        "coordinate",
        "name",
        "package",
        "version",
        "architecture",
        "arch",
        "package_manager",
        "manager",
        "ecosystem",
        "purl",
        "purl_canonical",
        "canonical_purl",
        "primary_cpe",
        "source_scope",
        "scope",
        "cpe",
        "cpes"
      ],
      array_fields: ["cpes"],
      timestamp_fields: ["inserted_at", "updated_at"],
      known_values: %{
        "ecosystem" => ["deb", "rpm", "apk", "npm", "pypi", "golang", "cargo", "oci", "windows"],
        "package_manager" => ["apt", "dpkg", "dnf", "yum", "rpm", "apk", "pip", "npm", "winget", "msi"]
      },
      downsample: false
    },
    %{
      id: "source_fact_disagreements",
      label: "Source Fact Disagreements",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "last_detected_at",
      default_sort_dir: "desc",
      default_filter_field: "fact_key",
      filter_fields: ["device_uid", "device", "fact_key", "status", "configuration_conflict"],
      boolean_fields: ["configuration_conflict"],
      timestamp_fields: ["last_detected_at"],
      known_values: %{
        "status" => ["open", "resolved", "dismissed"]
      },
      downsample: false
    },
    %{
      id: "device_availability_history",
      label: "Device Availability History",
      route: "/devices/identity",
      supported_shapes: [:rows],
      default_time: "last_7d",
      default_sort_field: "changed_at",
      default_sort_dir: "desc",
      default_filter_field: "device_uid",
      filter_fields: [
        "device_uid",
        "device_id",
        "uid",
        "from_state",
        "to_state",
        "source_kind",
        "authority_class",
        "reporter_agent_id",
        "rule",
        "conflict"
      ],
      boolean_fields: ["conflict"],
      timestamp_fields: ["changed_at", "created_at"],
      known_values: %{
        "from_state" => ["available", "unavailable", "unknown"],
        "to_state" => ["available", "unavailable", "unknown"],
        "authority_class" => [
          "operator_policy",
          "self_report",
          "managing_controller",
          "active_probe",
          "passive_observation",
          "inventory_declared"
        ]
      },
      downsample: false
    },
    %{
      id: "transceivers",
      label: "Optical Transceivers",
      route: "/optical-health",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "rx_margin_db",
      default_sort_dir: "asc",
      default_filter_field: "health",
      filter_fields: [
        "device_uid",
        "device_id",
        "uid",
        "if_name",
        "if_index",
        "form_factor",
        "vendor",
        "part_number",
        "serial_number",
        "health",
        "source",
        "rx_power_dbm",
        "tx_power_dbm",
        "rx_margin_db",
        "tx_margin_db",
        "bias_ma",
        "temp_c",
        "voltage_v",
        "rx_low_margin",
        "rx_high_margin",
        "tx_low_margin",
        "tx_high_margin"
      ],
      numeric_fields: [
        "if_index",
        "rx_power_dbm",
        "tx_power_dbm",
        "rx_margin_db",
        "tx_margin_db",
        "bias_ma",
        "temp_c",
        "voltage_v"
      ],
      boolean_fields: [
        "rx_low_margin",
        "rx_high_margin",
        "tx_low_margin",
        "tx_high_margin"
      ],
      timestamp_fields: ["last_observed_at"],
      known_values: %{
        "health" => ["ok", "warning", "alert", "no_readings"]
      },
      downsample: false
    },
    %{
      id: "device_sensors",
      label: "Hardware Sensors",
      route: "/devices",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "sensor_class",
      default_sort_dir: "asc",
      default_filter_field: "status",
      filter_fields: [
        "device_uid",
        "device_id",
        "uid",
        "sensor_index",
        "name",
        "sensor_class",
        "value",
        "status",
        "source"
      ],
      numeric_fields: ["value"],
      timestamp_fields: ["last_observed_at"],
      known_values: %{
        "status" => ["ok", "warning", "alert", "unknown"],
        "sensor_class" => ["temperature", "fan", "psu", "voltage", "current", "power", "humidity", "other"]
      },
      downsample: false
    },
    %{
      id: "device_hardware_entities",
      label: "Hardware Entities",
      route: "/devices",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "entity_class",
      default_sort_dir: "asc",
      default_filter_field: "entity_class",
      filter_fields: [
        "device_uid",
        "device_id",
        "uid",
        "entity_index",
        "name",
        "entity_class",
        "vendor",
        "model_name",
        "serial_number",
        "is_fru",
        "status"
      ],
      boolean_fields: ["is_fru"],
      downsample: false
    },
    %{
      id: "device_hardware_resources",
      label: "Hardware Resources",
      route: "/devices",
      supported_shapes: [:rows],
      default_time: "",
      default_sort_field: "utilization_pct",
      default_sort_dir: "desc",
      default_filter_field: "category",
      filter_fields: [
        "device_uid",
        "device_id",
        "uid",
        "resource_key",
        "name",
        "category",
        "utilization_pct",
        "status",
        "source"
      ],
      numeric_fields: ["utilization_pct"],
      known_values: %{
        "status" => ["ok", "warning", "alert", "unknown"]
      },
      downsample: false
    }
  ]

  # Keep the public query spellings accepted by the Rust parser pointed at one
  # catalog record per entity. Without this, opening a legacy query in the
  # visual builder silently falls back to the generic timestamp-sorted shape.
  @entity_aliases %{
    "addon_fleets" => "addon_fleet",
    "addon_status" => "addon_statuses",
    "plugin_fleets" => "plugin_fleet",
    "cpu" => "cpu_metrics",
    "memory" => "memory_metrics",
    "disk" => "disk_metrics",
    "processes" => "process_metrics",
    "netperf" => "netperf_metrics",
    "gnmi_metric" => "gnmi_metrics",
    "gnmi" => "gnmi_metrics",
    # Sweep diagnostics (issue 4167). Every alias here is one the SRQL parser
    # already accepts (`rust/srql/src/parser/entity.rs`) and `EntityAccess`
    # already gates. Without the mapping, `entity/1` falls through to the
    # synthesized fallback below, which hands the visual builder
    # `default_sort_field: "timestamp"` and an empty filter allowlist -- so the
    # builder emits `sort:timestamp:desc` against entities that have no
    # `timestamp` column and the query is rejected downstream.
    "sweep_group" => "sweep_groups",
    "sweeps" => "sweep_groups",
    "sweep_profile" => "sweep_profiles",
    "scanner_profiles" => "sweep_profiles",
    "scanner_profile" => "sweep_profiles",
    "sweep_execution" => "sweep_executions",
    "sweep_group_executions" => "sweep_executions",
    "sweep_result" => "sweep_results",
    "sweep_host_results" => "sweep_results",
    "sweep_coverage_daily" => "sweep_coverage",
    "sweep_overlap" => "device_sweep_overlap",
    "endpoint_vulnerability_assessment" => "endpoint_vulnerability_assessments",
    "package_vulnerabilities" => "endpoint_vulnerability_assessments",
    "vulnerability_matches" => "endpoint_vulnerability_assessments",
    "cve_matches" => "endpoint_vulnerability_assessments",
    "advisory_matches" => "endpoint_vulnerability_assessments",
    "declarative_results" => "declarative_check_results",
    "declarative_verdicts" => "declarative_check_results",
    "website" => "websites",
    "web_properties" => "websites",
    "web_property" => "websites",
    "rum_beacons" => "rum",
    "rum_beacon" => "rum",
    "bmp_peer_session" => "bmp_peer_sessions",
    "bgp_peer_sessions" => "bmp_peer_sessions",
    "bgp_peer_session" => "bmp_peer_sessions",
    "bmp_peers" => "bmp_peer_sessions",
    "routing_bgp_peers" => "bgp_peers",
    "routing_igp_adjacencies" => "igp_adjacencies",
    "isis_adjacencies" => "igp_adjacencies",
    "ospf_neighbors" => "igp_adjacencies",
    "routing_bfd_sessions" => "bfd_sessions",
    "routing_l2vpn_services" => "l2vpn_services",
    "l2vpn" => "l2vpn_services",
    "vrfs" => "l2vpn_services",
    "device_vlans" => "vlans",
    "device_stp_ports" => "stp_ports",
    "stp" => "stp_ports",
    "device_arp_entries" => "arp_entries",
    "arp" => "arp_entries",
    "ndp_entries" => "arp_entries",
    "device_fdb_entries" => "fdb_entries",
    "fdb" => "fdb_entries",
    "mac_table" => "fdb_entries",
    "observed_subnets" => "subnets",
    "agent" => "agents",
    "ocsf_agents" => "agents",
    "device" => "devices",
    "device_inventory" => "devices",
    "devicegraph" => "device_graph",
    "graph" => "graph_dql",
    "interface" => "interfaces",
    "discovered_interfaces" => "interfaces",
    "activity" => "events",
    "security_finding" => "security_findings",
    "findings" => "security_findings",
    "finding" => "security_findings",
    "scan_activities" => "scan_activity",
    "security_scans" => "scan_activity",
    "scanner_activity" => "scan_activity",
    "dns_activities" => "dns_activity",
    "dns_security_activity" => "dns_activity",
    "powerdns" => "dns_activity",
    "pdns" => "dns_activity",
    "bmp_event" => "bmp_events",
    "bmp_routing_events" => "bmp_events",
    "mtr_hop_stats" => "mtr_hops",
    "fieldsurvey_sessions" => "field_survey_sessions",
    "survey_sessions" => "field_survey_sessions",
    "fieldsurvey_rasters" => "field_survey_rasters",
    "survey_coverage_rasters" => "field_survey_rasters",
    "survey_rasters" => "field_survey_rasters",
    "fieldsurvey_artifacts" => "field_survey_artifacts",
    "survey_room_artifacts" => "field_survey_artifacts",
    "survey_artifacts" => "field_survey_artifacts",
    "fieldsurvey_rf_observations" => "field_survey_rf_observations",
    "survey_rf_observations" => "field_survey_rf_observations",
    "fieldsurvey_pose_samples" => "field_survey_pose_samples",
    "survey_pose_samples" => "field_survey_pose_samples",
    "fieldsurvey_rf_pose_matches" => "field_survey_rf_pose_matches",
    "survey_rf_pose_matches" => "field_survey_rf_pose_matches",
    "fieldsurvey_spectrum_observations" => "field_survey_spectrum_observations",
    "survey_spectrum_observations" => "field_survey_spectrum_observations",
    "wifi_site_map" => "wifi_sites",
    "wifi_map_sites" => "wifi_sites",
    "wifi_snapshots" => "wifi_site_snapshots",
    "wifi_access_points" => "wifi_aps",
    "wifi_ap_observations" => "wifi_aps",
    "wifi_wlcs" => "wifi_controllers",
    "wifi_controller_observations" => "wifi_controllers",
    "wifi_radius_group_observations" => "wifi_radius_groups",
    "wifi_history" => "wifi_fleet_history",
    "wifi_airport_references" => "wifi_site_references",
    "wifi_references" => "wifi_site_references",
    "virtualization_cluster" => "virtualization_clusters",
    "hypervisor_clusters" => "virtualization_clusters",
    "virtualization_host" => "virtualization_hosts",
    "hypervisors" => "virtualization_hosts",
    "hypervisor_hosts" => "virtualization_hosts",
    "virtualization_guest" => "virtualization_guests",
    "vms" => "virtualization_guests",
    "vm" => "virtualization_guests",
    "containers" => "virtualization_guests",
    "virtualization_datastore" => "virtualization_datastores",
    "datastores" => "virtualization_datastores",
    "virtualization_disks" => "virtualization_host_disks",
    "host_disks" => "virtualization_host_disks",
    "virtualization_nics" => "virtualization_network_interfaces",
    "hypervisor_nics" => "virtualization_network_interfaces",
    "storage_systems" => "virtualization_storage_systems",
    "ceph" => "virtualization_storage_systems",
    "service" => "services",
    "service_availability_latest" => "service_availability",
    "availability_services" => "service_availability",
    "monitored_service" => "monitored_services",
    "service_inventory" => "monitored_services",
    "slo_evaluation" => "slo_evaluations",
    "service_slos" => "slo_evaluations",
    "slo" => "slo_evaluations",
    "dashboard" => "dashboards",
    "authored_dashboards" => "dashboards",
    "authored_dashboard" => "dashboards",
    "gateway" => "gateways",
    "metrics" => "otel_metrics",
    "metric_points" => "otel_metric_points",
    "capacity_forecast" => "capacity_forecasts",
    "forecasts" => "capacity_forecasts",
    "forecast" => "capacity_forecasts",
    "composite_check_results" => "composite_results",
    "composite_verdicts" => "composite_results",
    "timeseries" => "timeseries_metrics",
    "timeseries_metrics_interface_hourly" => "timeseries_metric_interface_hourly",
    "interface_timeseries_metrics_hourly" => "timeseries_metric_interface_hourly",
    "interface_metrics_hourly" => "timeseries_metric_interface_hourly",
    "timeseries_metrics_disk_hourly" => "timeseries_metric_disk_hourly",
    "snmp" => "snmp_metrics",
    "trace_summaries" => "otel_trace_summaries",
    "traces_summaries" => "otel_trace_summaries",
    "trace_spans" => "otel_traces",
    "threat_intel_match" => "threat_intel_matches",
    "ioc_matches" => "threat_intel_matches",
    "ioc_match" => "threat_intel_matches",
    "flow" => "flows",
    "network_activity" => "flows",
    "attributed_flow" => "attributed_flows",
    "flow_attributions" => "attributed_flows",
    "flow_attribution" => "attributed_flows",
    "alert" => "alerts",
    "public_endpoint" => "public_endpoints",
    "k8s_public_endpoints" => "public_endpoints",
    "k8s_endpoints" => "public_endpoints",
    "vip_inventory" => "public_endpoints",
    "camera_source" => "camera_sources",
    "cameras" => "camera_sources",
    "camera" => "camera_sources",
    "endpoint_inventory_scans" => "endpoint_inventory_status",
    "endpoint_inventory_scan" => "endpoint_inventory_status",
    "endpoint_inventory_statuses" => "endpoint_inventory_status",
    "endpoint_inventory_freshness" => "endpoint_inventory_status",
    "endpoint_package" => "endpoint_packages",
    "endpoint_inventory_packages" => "endpoint_packages",
    "endpoint_inventory" => "endpoint_packages",
    "packages" => "endpoint_packages",
    "endpoint_package_catalogs" => "endpoint_package_catalog",
    "endpoint_software_packages" => "endpoint_package_catalog",
    "endpoint_software_package" => "endpoint_package_catalog",
    "package_catalog" => "endpoint_package_catalog",
    "package_catalogs" => "endpoint_package_catalog",
    "source_fact_disagreement" => "source_fact_disagreements",
    "fact_disagreements" => "source_fact_disagreements",
    "device_merges" => "merge_audit",
    "merges" => "merge_audit",
    "device_revivals" => "device_revival_audit",
    "revivals" => "device_revival_audit",
    "device_availability_transitions" => "device_availability_history",
    "availability_history" => "device_availability_history",
    "identifiers" => "device_identifiers",
    "device_identity" => "device_identifiers",
    "reconciliation_runs" => "identity_reconciliation_runs",
    "dire_runs" => "identity_reconciliation_runs",
    "identity_evidence" => "identity_evidence_edges",
    "evidence_edges" => "identity_evidence_edges",
    "identity_decision" => "identity_decisions",
    "dire_decisions" => "identity_decisions",
    "deduplication_task" => "deduplication_tasks",
    "dedup_tasks" => "deduplication_tasks",
    "identity_deduplication_tasks" => "deduplication_tasks"
  }

  @aliases_by_entity @entity_aliases
                     |> Enum.reduce(%{}, fn {alias_name, canonical}, acc ->
                       Map.update(acc, canonical, [alias_name], &[alias_name | &1])
                     end)
                     |> Map.new(fn {canonical, names} -> {canonical, Enum.sort(names)} end)

  @metric_view_family_ids ~w(
    otel_metrics otel_metric_points timeseries_metrics
    timeseries_metric_interface_hourly timeseries_metric_disk_hourly
    snmp_metrics gnmi_metrics cpu_metrics memory_metrics disk_metrics
    process_metrics netperf_metrics rum slo_evaluations capacity_forecasts
  )
  @virtualization_view_family_ids ~w(
    virtualization_clusters virtualization_hosts virtualization_guests
    virtualization_datastores virtualization_host_disks
    virtualization_network_interfaces virtualization_storage_systems
  )
  @software_vuln_view_family_ids ~w(
    endpoint_packages endpoint_package_catalog endpoint_inventory_status
    endpoint_vulnerability_assessments
  )
  @horizon_view_family_ids ~w(
    horizon_outages horizon_bgp horizon_zombies horizon_paths
    horizon_isp_accountability
  )
  @audit_identity_view_family_ids ~w(
    merge_audit device_revival_audit device_identifiers deleted_device_sightings
    device_availability_history source_fact_disagreements
    identity_reconciliation_runs identity_evidence_edges identity_decisions
    deduplication_tasks
  )
  @security_view_family_ids ~w(
    security_findings scan_activity dns_activity security_events
    threat_intel_matches
  )
  @sweep_view_family_ids ~w(
    sweep_groups sweep_profiles sweep_executions sweep_results
    sweep_coverage device_sweep_overlap
  )
  @graph_view_family_ids ~w(device_graph graph_dql)

  @doc "Returns the canonical entity alias map (`alias => canonical_id`)."
  def entity_aliases, do: @entity_aliases

  @doc "Returns sorted aliases pointing to `canonical_id`."
  def aliases_for(canonical_id) when is_binary(canonical_id) do
    Map.get(@aliases_by_entity, canonical_id, [])
  end

  def aliases_for(_), do: []

  @doc "Returns the presentation view family string for a canonical entity id."
  def view_family(id) when is_binary(id) do
    cond do
      id in @metric_view_family_ids -> "metric"
      id in @virtualization_view_family_ids -> "virtualization"
      id in @software_vuln_view_family_ids -> "software_vuln"
      id in @horizon_view_family_ids -> "horizon"
      id in @audit_identity_view_family_ids -> "audit_identity"
      id in @security_view_family_ids -> "security"
      id in @sweep_view_family_ids -> "sweep"
      id in @graph_view_family_ids -> "graph"
      true -> "generic"
    end
  end

  def view_family(_), do: "generic"

  @doc "Returns the default visualization mode string for an entity."
  def default_visualization(id) when is_binary(id) do
    if view_family(id) == "metric", do: "auto_metric", else: "table"
  end

  def default_visualization(_), do: "table"

  @doc "Returns the query shapes supported by an entity's target route."
  def supported_shapes(%{supported_shapes: shapes}) when is_list(shapes) and shapes != [], do: shapes

  def supported_shapes(%{route: route}) when route in ["/explore", "/dashboard"] do
    [:rows, :stats, :downsample]
  end

  def supported_shapes(_), do: [:rows]

  @completion_field_groups [
    :filter_fields,
    :filter_fields_downsample,
    :value_fields,
    :series_fields,
    :stats_fields,
    :boolean_fields,
    :array_fields,
    :timestamp_fields
  ]
  # Reserved control tokens. The editor accepts `["in:", "where" | control_tokens]` and
  # underlines anything else as unknown, so a downsample/stats token missing here renders
  # a valid query as invalid. Keep in sync with `CONTROL_PREFIXES` in
  # assets/js/lib/srql/tokenizer.js.
  @completion_control_tokens ~w(limit: sort: time: status: type: tag: site: where group: by:) ++
                               ~w(bucket: agg: value_field: series: stats:)
  @completion_tokens (
                       entity_tokens = Enum.map(@entities, &"in:#{&1.id}")

                       field_tokens =
                         Enum.flat_map(@entities, fn entity ->
                           Enum.flat_map(@completion_field_groups, &Map.get(entity, &1, []))
                         end)

                       (entity_tokens ++ @completion_control_tokens ++ field_tokens)
                       |> Enum.reject(&is_nil/1)
                       |> Enum.uniq()
                       |> Enum.sort()
                     )

  def entities, do: @entities

  @context_option %{
    "token" => "context:resource",
    "output" => "json",
    "shape" => "rows",
    "field" => "resource_context",
    "version" => 1,
    "max_limit" => 20
  }

  @resource_builder %{
    "logs" => %{sorts: ~w(timestamp severity_number), filters: ~w(message service_name severity trace_id)},
    "events" => %{sorts: ~w(time), filters: ~w(message severity status trace_id)},
    "alerts" => %{
      sorts: ~w(timestamp triggered_at resolved_at severity status title),
      filters: ~w(title severity status device_uid)
    }
  }
  @context_sources Map.keys(@resource_builder)

  def resource_source?(id), do: id in @context_sources

  @doc """
  Sorts and text filters the visual builder may edit under `context:resource`.
  Every listed filter supports equality and implicit-ILIKE `contains` natively.
  """
  def resource_builder(id), do: Map.get(@resource_builder, id)

  def resource_filter_ops, do: ~w(contains not_contains equals not_equals)

  def resource_context(id, scope) when id in @context_sources do
    if EntityAccess.authorize("in:#{id} context:resource", scope) == :ok, do: @context_option
  end

  def resource_context(_, _), do: nil

  defp with_context(entity, options) do
    case Map.get(options, entity.id) do
      nil -> entity
      option -> Map.put(entity, :read_options, %{"resource_context" => option})
    end
  end

  def completion_tokens, do: @completion_tokens

  @doc "Initializes the shared ETS cache table for scoped SRQL catalog responses."
  @spec init_cache() :: :ok
  def init_cache, do: SRQLCatalogCache.init()

  @doc "Clears all cached scoped SRQL catalog entries on this node."
  @spec clear_cache() :: :ok
  def clear_cache, do: SRQLCatalogCache.clear()

  @doc """
  Catalog for a request scope, including composite-check and declarative-check
  device filters when enabled. Shared by GET /api/srql/catalog and the MCP
  get_srql_catalog tool.
  """
  def for_scope(scope) do
    fetch_cached_scope_catalog(scope, scope_catalog_cache_ttl_ms(), fn ->
      build_for_scope(scope)
    end)
  end

  @doc false
  def fetch_cached_scope_catalog(scope, ttl_ms, builder)
      when is_integer(ttl_ms) and ttl_ms > 0 and is_function(builder, 0) do
    case scope_cache_key(scope) do
      {:ok, key} ->
        now_ms = System.monotonic_time(:millisecond)

        case SRQLCatalogCache.get(key, now_ms) do
          {:ok, catalog} ->
            catalog

          :miss ->
            catalog = builder.()
            SRQLCatalogCache.put(key, catalog, now_ms + ttl_ms)
            catalog
        end

      :uncacheable ->
        builder.()
    end
  end

  def fetch_cached_scope_catalog(_scope, _ttl_ms, builder) when is_function(builder, 0), do: builder.()

  defp build_for_scope(scope) do
    composite_checks = CompositeCatalog.enabled_with_verdicts(scope: scope)
    declarative_checks = enabled_declarative_checks_with_verdicts(scope: scope)

    providers = provider_entities(scope)

    options = for id <- @context_sources, option = resource_context(id, scope), into: %{}, do: {id, option}

    case {composite_checks, declarative_checks, providers} do
      {[], [], []} when map_size(options) == 0 ->
        structured()

      _ ->
        (@entities ++ providers)
        |> Enum.map(&with_context(&1, options))
        |> with_composite_checks(composite_checks)
        |> with_declarative_checks(declarative_checks)
        |> structured_from_entities()
    end
  end

  defp scope_catalog_cache_ttl_ms do
    case Application.get_env(
           :serviceradar_web_ng,
           :srql_catalog_cache_ttl_ms,
           @default_scope_catalog_cache_ttl_ms
         ) do
      ttl when is_integer(ttl) and ttl >= 0 -> ttl
      _ -> @default_scope_catalog_cache_ttl_ms
    end
  end

  defp scope_cache_key(nil), do: {:ok, :anonymous}

  defp scope_cache_key(%Scope{user: user, permissions: permissions, identity_claims: claims}) do
    user_id = if is_map(user), do: Map.get(user, :id)
    user_role = if is_map(user), do: Map.get(user, :role)
    {:ok, {:scope, user_id, user_role, permissions, claims}}
  end

  defp scope_cache_key(_other), do: :uncacheable

  @doc "Scoped additions only. Never store these in the process-independent static catalog."
  def provider_entities(scope) do
    scope |> Provider.discover() |> Enum.map(&provider_entity/1)
  end

  defp provider_entity({id, %{"fields" => fields, "history" => history}}) do
    filters = Enum.filter(~w(id case_id device_uid status priority action confidence), &(&1 in fields))
    sources = if "sources" in fields, do: ~w(source_kind source_id), else: []
    versions = if history, do: ~w(history revision), else: []
    groups = Enum.filter(~w(status action), &(&1 in fields))
    controls = if groups == [], do: ~w(time: limit:), else: ~w(time: limit: stats:)

    %{
      id: id,
      label: String.capitalize(id),
      route: "/explore",
      view_family: id,
      default_visualization: "table",
      supported_shapes: [:rows, :stats],
      default_filter_field: "case_id",
      filter_fields: filters ++ sources ++ versions,
      numeric_fields: Enum.filter(filters, &(&1 == "confidence")),
      known_values: if(history, do: %{"history" => ["true"]}, else: %{}),
      read_options: %{
        "result_fields" => fields,
        "history" => history,
        "control_tokens" => controls,
        "operators" => [":"],
        "field_operators" => if("confidence" in fields, do: %{"confidence" => ~w(: > >= < <=)}, else: %{}),
        "count_by" => groups,
        "max_limit" => 100
      }
    }
  end

  def structured do
    # Content-hash keyed cache so hot reloads that change filter fields (e.g.
    # events.id) bust the previous catalog instead of serving a sticky
    # :persistent_term snapshot until full BEAM restart.
    cache_key = {__MODULE__, :structured, :v2}
    catalog = structured_from_entities(@entities)
    version = Map.fetch!(catalog, "version")

    case :persistent_term.get(cache_key, nil) do
      %{"version" => ^version} = cached ->
        cached

      _ ->
        :persistent_term.put(cache_key, catalog)
        catalog
    end
  end

  @composite_statuses ["healthy", "degraded", "down", "unknown"]

  @doc """
  Injects one `composite.<slug>` filter field per authored check into the
  devices entity, with that check's verdicts as completions.

  Composite fields are the only runtime-varying part of the catalog: slugs and
  verdicts are operator-authored data, not a static vocabulary, so a hardcoded
  list would be wrong on every deployment but the one it was written for.

  Pure by design — the caller loads the checks and passes them in, which keeps
  the catalog free of database access and lets the content-hash version pick up
  changes automatically.

  Each check contributes two fields: `composite.<slug>` matching verdict slugs,
  and `composite.<slug>.status` matching the fixed status enum.
  """
  @spec with_composite_checks([map()], [map()]) :: [map()]
  def with_composite_checks(entities, []) when is_list(entities), do: entities

  def with_composite_checks(entities, checks) when is_list(entities) and is_list(checks) do
    Enum.map(entities, fn
      %{id: "devices"} = devices -> inject_composite_fields(devices, checks)
      entity -> entity
    end)
  end

  defp inject_composite_fields(devices, checks) do
    fields =
      Enum.flat_map(checks, fn check ->
        ["composite.#{check.slug}", "composite.#{check.slug}.status"]
      end)

    values =
      Enum.reduce(checks, %{}, fn check, acc ->
        acc
        |> Map.put("composite.#{check.slug}", Map.get(check, :verdicts, []))
        |> Map.put("composite.#{check.slug}.status", @composite_statuses)
      end)

    devices
    |> Map.update!(:filter_fields, &(&1 ++ fields))
    |> Map.update(:known_values, values, &Map.merge(&1, values))
  end

  @doc """
  Injects `declarative.<slug>` and `declarative.<slug>.status` filter fields per
  enabled declarative check into the `devices` entity, offering each check's
  authored verdicts and the canonical status enum as completions.
  """
  @spec with_declarative_checks([map()], [map()]) :: [map()]
  def with_declarative_checks(entities, []) when is_list(entities), do: entities

  def with_declarative_checks(entities, checks) when is_list(entities) and is_list(checks) do
    Enum.map(entities, fn
      %{id: "devices"} = devices -> inject_declarative_fields(devices, checks)
      entity -> entity
    end)
  end

  defp inject_declarative_fields(devices, checks) do
    fields =
      Enum.flat_map(checks, fn check ->
        ["declarative.#{check.slug}", "declarative.#{check.slug}.status"]
      end)

    values =
      Enum.reduce(checks, %{}, fn check, acc ->
        acc
        |> Map.put("declarative.#{check.slug}", declarative_check_verdicts(check))
        |> Map.put("declarative.#{check.slug}.status", @composite_statuses)
      end)

    devices
    |> Map.update!(:filter_fields, &(&1 ++ fields))
    |> Map.update(:known_values, values, &Map.merge(&1, values))
  end

  @doc """
  Extracts the sorted list of verdict slugs a declarative check can emit from its
  authored DAG nodes (`alert_output`, `decision_table`, and `threshold_assert`).
  """
  @spec declarative_check_verdicts(map()) :: [String.t()]
  def declarative_check_verdicts(%{verdicts: verdicts}) when is_list(verdicts), do: verdicts

  def declarative_check_verdicts(check) when is_map(check) do
    nodes = List.wrap(Map.get(check, :nodes) || Map.get(check, "nodes"))
    mapped_by_status = Enum.reduce(nodes, %{}, &collect_alert_output_verdict_map/2)
    all_statuses_mapped? = Enum.all?(@composite_statuses, &Map.has_key?(mapped_by_status, &1))

    upstream_verdicts =
      if all_statuses_mapped? do
        []
      else
        Enum.flat_map(nodes, &extract_upstream_node_verdicts/1)
      end

    (Map.values(mapped_by_status) ++ upstream_verdicts)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp collect_alert_output_verdict_map(node, acc) do
    with "alert_output" <- node_kind(node),
         vmap when is_map(vmap) <- Map.get(node_config(node), "verdict_map") do
      Enum.reduce(vmap, acc, &put_non_empty_verdict/2)
    else
      _ -> acc
    end
  end

  defp put_non_empty_verdict({status, verdict}, acc) when is_binary(verdict) and verdict != "" do
    Map.put(acc, to_string(status), verdict)
  end

  defp put_non_empty_verdict(_entry, acc), do: acc

  defp extract_upstream_node_verdicts(node) do
    cfg = node_config(node)

    case node_kind(node) do
      "decision_table" ->
        cfg
        |> Map.get("rules", [])
        |> List.wrap()
        |> Enum.map(fn rule -> is_map(rule) && (rule["verdict"] || rule[:verdict]) end)
        |> Enum.filter(&is_binary/1)

      "threshold_assert" ->
        [
          Map.get(cfg, "pass_verdict", "healthy"),
          Map.get(cfg, "warn_verdict", "degraded"),
          Map.get(cfg, "crit_verdict", "down"),
          Map.get(cfg, "unknown_verdict", "unknown")
        ]

      _ ->
        []
    end
  end

  defp node_kind(node) when is_map(node), do: to_string(node["kind"] || node[:kind] || "")
  defp node_kind(_), do: ""

  defp node_config(node) when is_map(node) do
    case node["config"] || node[:config] do
      cfg when is_map(cfg) -> cfg
      _ -> %{}
    end
  end

  defp node_config(_), do: %{}

  defp enabled_declarative_checks_with_verdicts(opts) do
    case DeclarativeCheck.list_enabled(opts) do
      {:ok, checks} ->
        checks
        |> Enum.filter(&device_filterable_declarative_check?/1)
        |> Enum.map(fn check ->
          %{
            id: check.id,
            slug: check.slug,
            name: check.name,
            verdicts: declarative_check_verdicts(check)
          }
        end)

      {:error, _reason} ->
        []
    end
  rescue
    exception ->
      Logger.warning("declarative check catalog unavailable: #{Exception.message(exception)}")
      []
  end

  defp device_filterable_declarative_check?(check) do
    binding = Map.get(check, :target_binding) || Map.get(check, "target_binding") || %{}
    mode = is_map(binding) && to_string(binding["mode"] || binding[:mode] || "")
    mode in ["srql_devices", "service_targets"]
  end

  def structured_from_entities(entities) when is_list(entities) do
    payload = %{
      "control_tokens" => control_tokens(),
      "entities" => Map.new(entities, &structured_entity/1),
      "entity_aliases" => @entity_aliases,
      "operators" => operators()
    }

    Map.put(payload, "version", content_hash(payload))
  end

  def etag(catalog \\ structured()) when is_map(catalog) do
    version = Map.fetch!(catalog, "version")
    ~s("#{version}")
  end

  def entity(id) when is_binary(id) do
    canonical_id = Map.get(@entity_aliases, id, id)

    @entities
    |> Enum.find(&(&1.id == canonical_id))
    |> case do
      nil ->
        %{
          id: id,
          label: String.capitalize(id),
          default_time: "",
          default_sort_field: "timestamp",
          default_sort_dir: "desc",
          default_filter_field: "",
          filter_fields: [],
          view_family: view_family(canonical_id),
          default_visualization: default_visualization(canonical_id),
          supported_shapes: [:rows, :stats, :downsample],
          downsample: false
        }

      entry ->
        enrich_entry(entry)
    end
  end

  def entity(_), do: entity("devices")

  defp enrich_entry(%{id: id} = entry) do
    entry
    |> Map.put_new(:view_family, view_family(id))
    |> Map.put_new(:default_visualization, default_visualization(id))
    |> Map.put_new(:supported_shapes, supported_shapes(entry))
    |> Map.put_new(:aliases, aliases_for(id))
  end

  @doc """
  Filter field allowlist for an entity in a given query mode.

  Modes:
  - `:row` — default table / explorer path (`filter_fields`)
  - `:downsample` — chart / `bucket:` path (`filter_fields_downsample` when set)

  Stats is not a visual-builder mode. `:stats` returns `nil` until stats has
  explicit builder state and a verified mode-specific allowlist.

  Returns:
  - a list of field names when the catalog constrains the mode
  - `nil` when the entity does not constrain fields (free-text filter field input)
  """
  def filter_fields(entity_id, mode \\ :row)

  def filter_fields(entity_id, mode) when is_binary(entity_id) do
    entity_id |> entity() |> filter_fields(mode)
  end

  def filter_fields(%{} = entity, :row) do
    case Map.get(entity, :filter_fields, []) do
      [] -> nil
      fields when is_list(fields) -> fields
      _ -> nil
    end
  end

  def filter_fields(%{} = entity, :downsample) do
    case Map.get(entity, :filter_fields_downsample) do
      fields when is_list(fields) and fields != [] ->
        fields

      _ ->
        # Metrics and other downsample entities without an explicit list keep
        # their row allowlist (or unrestricted) rather than hiding every field.
        filter_fields(entity, :row)
    end
  end

  def filter_fields(%{} = _entity, :stats), do: nil

  def filter_fields(%{} = _entity, _mode), do: nil

  @doc """
  Address-shaped filter fields for an entity (IP addresses and the like).

  These are matched exactly by default. `contains` on an address is a substring
  match, so `10.0.0.1` would also match `110.0.0.1` and `10.0.0.100` — never what
  someone filtering on an address means.
  """
  def address_fields(entity_id) when is_binary(entity_id) do
    entity_id |> entity() |> address_fields()
  end

  def address_fields(%{} = entity), do: Map.get(entity, :address_fields, [])

  @doc """
  Fields whose values are identifiers or structured enums and therefore only
  support exact equality in the visual builder.
  """
  def exact_fields(entity_id) when is_binary(entity_id) do
    entity_id |> entity() |> exact_fields()
  end

  def exact_fields(%{} = entity), do: Map.get(entity, :exact_fields, [])

  def default_exact_fields(entity_id) when is_binary(entity_id) do
    entity_id |> entity() |> default_exact_fields()
  end

  def default_exact_fields(%{} = entity), do: Map.get(entity, :default_exact_fields, [])

  @doc """
  Default filter operator for a field on an entity.

  `contains` is the right default for free-text fields, but it is wrong for
  fields with a structured value: booleans, numerics, timestamps, and addresses
  are all matched exactly. Callers seeding a new filter row
  (`Builder.default_state/2`, the builder's "add filter" event) use this so the
  seeded operator agrees with the operator list the UI actually offers for that
  field.
  """
  def default_filter_op(entity_id, field) when is_binary(entity_id) do
    entity_id |> entity() |> default_filter_op(field)
  end

  def default_filter_op(%{} = entity, field) when is_binary(field), do: entity |> filter_ops(field) |> hd()

  def default_filter_op(_entity, _field), do: "contains"

  @doc """
  Operators the visual builder offers for a field, in display order.

  Addresses match exactly by default; `contains` on an address is a substring
  match (10.0.0.1 also matching 110.0.0.1), so it stays available but is not
  first.
  """
  def filter_ops(entity_id, field) when is_binary(entity_id), do: entity_id |> entity() |> filter_ops(field)

  def filter_ops(%{} = entity, field) do
    cond do
      field in Map.get(entity, :boolean_fields, []) or field in exact_fields(entity) ->
        ~w(equals not_equals)

      field in Map.get(entity, :numeric_fields, []) or field in Map.get(entity, :timestamp_fields, []) ->
        ~w(equals not_equals gt gte lt lte)

      field in address_fields(entity) or field in default_exact_fields(entity) ->
        ~w(equals not_equals contains not_contains)

      true ->
        ~w(contains not_contains equals not_equals)
    end
  end

  defp structured_entity(%{read_options: options} = entity) do
    {id, metadata} = structured_entity(Map.delete(entity, :read_options))
    {id, Map.merge(metadata, options)}
  end

  defp structured_entity(%{} = entity) do
    fields = %{
      "address" => entity |> address_fields() |> Enum.sort(),
      "array" => entity |> Map.get(:array_fields, []) |> Enum.sort(),
      "boolean" => entity |> Map.get(:boolean_fields, []) |> Enum.sort(),
      "filter" => entity |> Map.get(:filter_fields, []) |> Enum.sort(),
      "filter_downsample" => entity |> Map.get(:filter_fields_downsample, []) |> Enum.sort(),
      "numeric" => entity |> Map.get(:numeric_fields, []) |> Enum.sort(),
      "series" => entity |> Map.get(:series_fields, []) |> Enum.sort(),
      "stats" => entity |> Map.get(:stats_fields, []) |> Enum.sort(),
      "timestamp" => entity |> Map.get(:timestamp_fields, []) |> Enum.sort(),
      "value" => entity |> Map.get(:value_fields, []) |> Enum.sort()
    }

    {entity.id,
     %{
       "aliases" => aliases_for(entity.id),
       "default_filter_field" => Map.get(entity, :default_filter_field, ""),
       "default_sort" => %{
         "field" => Map.get(entity, :default_sort_field, ""),
         "direction" => Map.get(entity, :default_sort_dir, "desc")
       },
       "default_time" => Map.get(entity, :default_time, ""),
       "default_visualization" => Map.get(entity, :default_visualization, default_visualization(entity.id)),
       "downsample" => Map.get(entity, :downsample, false),
       # Curated, low-cardinality value sets keyed by field name. Empty map when
       # the entity declares no `known_values`. Editors offer these after
       # `field:` / inside `field:(` so users discover valid values.
       "enums" => entity |> Map.get(:known_values, %{}) |> normalize_enums(),
       "fields" => fields,
       "label" => Map.get(entity, :label, entity.id),
       "route" => Map.get(entity, :route),
       "route_params" => Map.get(entity, :route_params, %{}),
       "supported_shapes" => entity |> supported_shapes() |> Enum.map(&Atom.to_string/1),
       "view_family" => Map.get(entity, :view_family, view_family(entity.id))
     }}
  end

  # Preserve the declared value order (severity reads FATAL..DEBUG, not
  # alphabetized) while guaranteeing string keys/values for JSON encoding.
  defp normalize_enums(%{} = known_values) do
    Map.new(known_values, fn {field, values} ->
      {to_string(field), Enum.map(values, &to_string/1)}
    end)
  end

  defp normalize_enums(_), do: %{}

  defp control_tokens do
    Enum.sort(@completion_control_tokens)
  end

  defp operators do
    [":", ":contains", ":equals", "!=", ">", "<", ">=", "<="]
  end

  defp content_hash(payload) do
    :sha256
    |> :crypto.hash(canonical_json(payload))
    |> Base.encode16(case: :lower)
  end

  defp canonical_json(value) when is_map(value) do
    value
    |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    |> Enum.map_join(",", fn {key, nested} ->
      Jason.encode!(to_string(key)) <> ":" <> canonical_json(nested)
    end)
    |> then(&("{" <> &1 <> "}"))
  end

  defp canonical_json(value) when is_list(value) do
    value
    |> Enum.map_join(",", &canonical_json/1)
    |> then(&("[" <> &1 <> "]"))
  end

  defp canonical_json(value) do
    Jason.encode!(value)
  end
end
