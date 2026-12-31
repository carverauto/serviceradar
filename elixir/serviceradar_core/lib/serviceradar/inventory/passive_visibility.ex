defmodule ServiceRadar.Inventory.PassiveVisibility do
  @moduledoc """
  Shared domain service for fleet-wide passive visibility and protocol inventory.

  Backs both the `/api/v1/visibility/*` and `/api/devices/:uid/visibility`
  HTTP/JSON endpoints and the `/security/visibility` LiveView workbench.

  Design invariants:
    * Partition-scoped across all queries (`deleted_at IS NULL`).
    * Strictly bounded pagination (`default_limit: 50`, `max_limit: 200`).
    * Privacy-redacted responses: never exposes raw packet payloads, full HTTP
      URIs, raw DNS query names, or unredacted process command lines.
    * License-clean fingerprints: `JA4` and `HASSH` are first-class; `JA4S` is
      strictly read-if-present.
    * Event history (`changes/2`) reads through `ServiceRadar.Monitoring.OcsfEvent`
      so StarRocks is queried when enabled and CNPG otherwise.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Inventory.ClassificationRulePack
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadar.Inventory.DpiProtocolCatalog
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.VisibilityProfile
  alias ServiceRadar.Monitoring.OcsfEvent
  alias ServiceRadar.Repo

  require Ash.Query

  @default_limit 50
  @max_limit 200
  @max_offset 100_000
  @cache_ttl_ms 20_000
  @cache_max_entries 500
  @cache_table :serviceradar_passive_visibility_cache

  @partition_regex ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
  @fingerprint_kinds ~w(ja4 hassh passive_os ja4s)
  @time_windows %{
    "1h" => 3_600,
    "6h" => 21_600,
    "24h" => 86_400,
    "7d" => 604_800,
    "30d" => 2_592_000,
    "all" => nil
  }

  @forbidden_keys MapSet.new(~w(
    payload
    raw_payload
    packet_payload
    uri
    request_uri
    url
    query_string
    dns_query
    dns_name
    qname
    dns_qname
    cmdline
    command_line
    full_headers
    raw_headers
    raw_data
  ))

  @passive_change_codes ~w(
    passive.new_protocol
    passive.fingerprint_changed
    passive.unexpected_protocol
  )

  @doc "Default page size for visibility list endpoints."
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc "Maximum page size for visibility list endpoints."
  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @doc "Supported fingerprint pivot kinds."
  @spec fingerprint_kinds() :: [String.t()]
  def fingerprint_kinds, do: @fingerprint_kinds

  @doc "Supported time window tokens."
  @spec time_windows() :: [String.t()]
  def time_windows, do: @time_windows |> Map.keys() |> Enum.sort()

  @doc "ETS cache table name for short-lived aggregate caching."
  @spec cache_table() :: atom()
  def cache_table, do: @cache_table

  @doc """
  Fleet-wide passive visibility KPI summary for a partition and time window.
  """
  @spec summary(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def summary(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts) do
      cached({:summary, ctx.partition, ctx.time_window, ctx.agent_id}, fn ->
        do_summary(scope, ctx)
      end)
    end
  end

  @doc """
  Aggregated L7 DPI protocol inventory across active devices in a partition.
  """
  @spec protocols(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def protocols(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts) do
      category = normalize_optional_string(opt(opts, :category))
      search = normalize_optional_string(opt(opts, :search))

      cached(
        {:protocols, ctx.partition, ctx.time_window, ctx.agent_id, category, search, ctx.limit,
         ctx.offset},
        fn -> do_protocols(ctx, category, search) end
      )
    end
  end

  @doc """
  Classification coverage matrix across confidence tiers, evidence families, and sources.
  """
  @spec classification(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def classification(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts) do
      cached({:classification, ctx.partition, ctx.time_window, ctx.agent_id}, fn ->
        do_classification(ctx)
      end)
    end
  end

  @doc """
  Paginated fingerprint pivot across `ja4`, `hassh`, `passive_os`, and optional
  read-if-present `ja4s`.
  """
  @spec fingerprints(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def fingerprints(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts),
         {:ok, kind} <- parse_fingerprint_kind(opt(opts, :kind) || "ja4") do
      min_count = clamp_min_count(opt(opts, :min_count))
      search = normalize_optional_string(opt(opts, :search))

      cached(
        {:fingerprints, ctx.partition, ctx.time_window, ctx.agent_id, kind, min_count, search,
         ctx.limit, ctx.offset},
        fn -> do_fingerprints(ctx, kind, min_count, search) end
      )
    end
  end

  @doc """
  Sensor vantage coverage for `netprobe` agents and assigned visibility profiles.

  Profile names and capture-mode bindings are included only when the caller holds
  `visibility_profiles:read` (or `opts[:include_profiles] == true`).
  """
  @spec sensors(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def sensors(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts) do
      include_profiles? =
        case opt(opts, :include_profiles) do
          val when is_boolean(val) -> val
          _ -> has_permission?(scope, "visibility_profiles:read")
        end

      do_sensors(ctx, include_profiles?)
    end
  end

  @doc """
  Recent passive posture change events read via `ServiceRadar.Monitoring.OcsfEvent`
  (StarRocks when enabled, CNPG otherwise).
  """
  @spec changes(term(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  def changes(scope, opts \\ []) do
    with {:ok, ctx} <- build_context(scope, opts) do
      event_code = normalize_optional_string(opt(opts, :event_code))
      do_changes(scope, ctx, event_code)
    end
  end

  @doc """
  Per-device passive visibility detail payload including classification decision
  chain, full dynamic DPI protocol list, passive OS ensemble, `JA4`/`HASSH`,
  `Recog` matches, DHCP identity attributes, and sensor provenance.
  """
  @spec device_visibility(term(), String.t(), keyword() | map()) ::
          {:ok, map()} | {:error, :not_found | {:invalid, String.t()} | term()}
  def device_visibility(scope, uid, opts \\ [])

  def device_visibility(scope, uid, opts) when is_binary(uid) do
    with {:ok, ctx} <- build_context(scope, opts),
         {:ok, device} <- fetch_device(scope, ctx.partition, uid) do
      {:ok, build_device_visibility_payload(device)}
    end
  end

  def device_visibility(_scope, _uid, _opts), do: {:error, {:invalid, "invalid device uid"}}

  @doc """
  Builds a privacy-redacted device visibility payload from a device struct or map.
  """
  @spec build_device_visibility_payload(map()) :: map()
  def build_device_visibility_payload(device) when is_map(device) do
    metadata = redact_map(Map.get(device, :metadata) || Map.get(device, "metadata") || %{})

    os = Map.get(device, :os) || Map.get(device, "os") || %{}
    pf = get_map(metadata, "passive_fingerprint")
    dpi_map = get_map(metadata, "dpi")
    raw_chain = get_map(metadata, "classification_chain")
    uid = Map.get(device, :uid) || Map.get(device, "uid")
    partition = Map.get(device, :partition) || Map.get(device, "partition") || "default"
    mac = Map.get(device, :mac) || Map.get(device, "mac")

    dpi_protocols = build_dpi_list(dpi_map, metadata)
    passive_fingerprint = build_passive_fingerprint_detail(pf, os, metadata, mac)
    classification_chain = normalize_classification_chain(raw_chain)

    redact_map(%{
      "device_uid" => uid,
      "partition" => partition,
      "type" => Map.get(device, :type) || Map.get(device, "type"),
      "type_id" => Map.get(device, :type_id) || Map.get(device, "type_id"),
      "classification_source" => metadata["classification_source"],
      "classification_rule_id" => metadata["classification_rule_id"],
      "classification_confidence" => metadata["classification_confidence"],
      "classification_reason" => metadata["classification_reason"],
      "classification_chain" => classification_chain,
      "dpi_protocols" => dpi_protocols,
      "passive_fingerprint" => passive_fingerprint,
      "sensors" => extract_sensor_provenance(dpi_map, pf)
    })
  end

  @doc """
  Recursively removes forbidden privacy-sensitive keys (payloads, URIs, raw DNS
  query names, unredacted command lines) from API responses.
  """
  @spec redact_map(term()) :: term()
  def redact_map(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {key, value}, acc ->
      key_str = to_string(key)

      if MapSet.member?(@forbidden_keys, String.downcase(key_str)) do
        acc
      else
        Map.put(acc, key, redact_map(value))
      end
    end)
  end

  def redact_map(list) when is_list(list), do: Enum.map(list, &redact_map/1)
  def redact_map(value), do: value

  @doc """
  Classifies a host interface name into `bridge`, `vlan`, `bond`, `physical`, or `other`.
  """
  @spec classify_interface_kind(term()) :: String.t()
  def classify_interface_kind(name) when is_binary(name) do
    lower = name |> String.trim() |> String.downcase()

    cond do
      Regex.match?(~r/\A(vmbr|virbr|br-|br\d|docker|cni|podman)/, lower) -> "bridge"
      String.starts_with?(lower, "bond") -> "bond"
      String.starts_with?(lower, "vlan") or String.contains?(lower, ".") -> "vlan"
      Regex.match?(~r/\A(eth|en[opsx])\d/, lower) -> "physical"
      true -> "other"
    end
  end

  def classify_interface_kind(_name), do: "other"

  @doc "Operator deployment guidance surfaced with sensor vantage coverage."
  @spec deployment_guidance() :: map()
  def deployment_guidance do
    %{
      "hypervisor_bridge" =>
        "Attach netprobe to Linux/Proxmox/KVM bridges (for example vmbr0) for passive east-west and broadcast visibility without switch SPAN ports.",
      "span_mirror" =>
        "Configure a dedicated read-only switch SPAN/mirror port facing a monitor NIC (for example ens18) and keep TX/offloads disabled.",
      "broadcast_domain" =>
        "L2 discovery (ARP, DHCP, mDNS, SSDP) only observes the broadcast domain attached to each allowlisted interface."
    }
  end

  @doc "Normalizes and validates pagination, partition, and time-window options."
  @spec build_context(term(), keyword() | map()) ::
          {:ok, map()} | {:error, {:invalid, String.t()}}
  def build_context(scope, opts) do
    with {:ok, partition} <- parse_partition(opt(opts, :partition) || scope_partition(scope)),
         {:ok, time_window, since} <- parse_time_window(opt(opts, :time) || "7d") do
      {:ok,
       %{
         partition: partition,
         time_window: time_window,
         since: since,
         agent_id: normalize_optional_string(opt(opts, :agent_id)),
         limit: clamp_limit(opt(opts, :limit)),
         offset: clamp_offset(opt(opts, :offset))
       }}
    end
  end

  @doc "Clamps a requested limit to `1..#{@max_limit}` (default #{@default_limit})."
  @spec clamp_limit(term()) :: pos_integer()
  def clamp_limit(nil), do: @default_limit
  def clamp_limit(val) when is_integer(val) and val > 0, do: min(val, @max_limit)

  def clamp_limit(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} -> clamp_limit(parsed)
      _ -> @default_limit
    end
  end

  def clamp_limit(_val), do: @default_limit

  @doc "Clamps a requested offset to `0..#{@max_offset}`."
  @spec clamp_offset(term()) :: non_neg_integer()
  def clamp_offset(nil), do: 0
  def clamp_offset(val) when is_integer(val) and val >= 0, do: min(val, @max_offset)

  def clamp_offset(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} -> clamp_offset(parsed)
      _ -> 0
    end
  end

  def clamp_offset(_val), do: 0

  # -- Query implementations ---------------------------------------------------

  defp do_summary(scope, ctx) do
    {where_sql, params} = device_where(ctx, "d")

    sql = """
    SELECT
      COUNT(*)::bigint AS total_devices,
      COUNT(*) FILTER (
        WHERE jsonb_typeof(d.metadata -> 'dpi') = 'object'
           OR jsonb_typeof(d.metadata -> 'passive_fingerprint') = 'object'
           OR 'passive-netprobe' = ANY(COALESCE(d.discovery_sources, ARRAY[]::text[]))
      )::bigint AS observed_by_netprobe_count,
      COUNT(*) FILTER (
        WHERE COALESCE(d.type_id, 0) <> 0
          AND d.type IS NOT NULL
          AND btrim(d.type) <> ''
          AND lower(btrim(d.type)) <> 'unknown'
      )::bigint AS classified_count,
      COUNT(*) FILTER (
        WHERE COALESCE(d.type_id, 0) = 0
           OR d.type IS NULL
           OR btrim(d.type) = ''
           OR lower(btrim(d.type)) = 'unknown'
      )::bigint AS unclassified_count,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'high')::bigint AS tier_high,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'medium')::bigint AS tier_medium,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'low')::bigint AS tier_low,
      COUNT(*) FILTER (
        WHERE COALESCE(d.metadata -> 'classification_chain' ->> 'confidence_tier', 'none') = 'none'
      )::bigint AS tier_none
    FROM platform.ocsf_devices AS d
    WHERE #{where_sql}
    """

    proto_count_sql = """
    SELECT COUNT(DISTINCT proto_key)::bigint
    FROM platform.ocsf_devices AS d,
         LATERAL jsonb_object_keys(
           CASE WHEN jsonb_typeof(d.metadata -> 'dpi') = 'object'
                THEN d.metadata -> 'dpi' ELSE '{}'::jsonb END
         ) AS proto_key
    WHERE #{where_sql}
    """

    sensor_count_sql = """
    SELECT COUNT(DISTINCT aa.agent_uid)::bigint
    FROM platform.addon_assignments AS aa
    WHERE aa.enabled = true AND aa.addon_id = 'netprobe'
    """

    with {:ok, %{rows: [row]}} <- Repo.query(sql, params),
         {:ok, %{rows: [[unique_protocols]]}} <- Repo.query(proto_count_sql, params),
         {:ok, %{rows: [[active_sensors]]}} <- Repo.query(sensor_count_sql, []) do
      [total, observed, classified, unclassified, high, medium, low, none] = row
      recent_changes = count_recent_changes(scope, ctx)

      {:ok,
       %{
         "partition" => ctx.partition,
         "time_window" => ctx.time_window,
         "total_devices" => total,
         "observed_by_netprobe_count" => observed,
         "classified_count" => classified,
         "unclassified_count" => unclassified,
         "confidence_tiers" => %{
           "high" => high,
           "medium" => medium,
           "low" => low,
           "none" => none
         },
         "unique_protocol_count" => unique_protocols,
         "active_sensor_count" => active_sensors,
         "recent_change_count" => recent_changes,
         "rule_pack_version" => rule_pack_version()
       }}
    end
  end

  defp do_protocols(ctx, category_filter, search_filter) do
    {where_sql, params} = device_where(ctx, "d")

    sql = """
    SELECT
      proto.key AS protocol,
      COUNT(DISTINCT d.uid)::bigint AS device_count,
      COALESCE(SUM(
        CASE WHEN (proto.value ->> 'count') ~ '^[0-9]+$'
             THEN (proto.value ->> 'count')::bigint ELSE 1 END
      ), 0)::bigint AS observation_count,
      AVG(
        CASE WHEN (proto.value ->> 'confidence') ~ '^[0-9]+(\\.[0-9]+)?$'
             THEN (proto.value ->> 'confidence')::double precision ELSE NULL END
      ) AS avg_confidence,
      MAX(proto.value ->> 'last_observed_at') AS last_observed_at
    FROM platform.ocsf_devices AS d,
         LATERAL jsonb_each(
           CASE WHEN jsonb_typeof(d.metadata -> 'dpi') = 'object'
                THEN d.metadata -> 'dpi' ELSE '{}'::jsonb END
         ) AS proto(key, value)
    WHERE #{where_sql}
    GROUP BY proto.key
    ORDER BY device_count DESC, proto.key ASC
    """

    with {:ok, %{rows: rows}} <- Repo.query(sql, params) do
      items =
        rows
        |> Enum.map(fn [proto_key, device_count, obs_count, avg_conf, last_obs] ->
          entry = DpiProtocolCatalog.lookup(proto_key)

          %{
            "protocol" => entry.key,
            "label" => entry.label,
            "category" => entry.category,
            "sensitivity" => entry.sensitivity,
            "device_count" => device_count,
            "observation_count" => obs_count,
            "avg_confidence" => round_optional_float(avg_conf),
            "last_observed_at" => last_obs,
            "drilldown_query" => "in:devices dpi_protocol:#{entry.key}"
          }
        end)
        |> filter_protocols(category_filter, search_filter)

      {:ok, paginate_list(items, ctx.limit, ctx.offset)}
    end
  end

  defp filter_protocols(items, category, search) do
    items
    |> maybe_filter_category(category)
    |> maybe_filter_protocol_search(search)
  end

  defp maybe_filter_category(items, nil), do: items

  defp maybe_filter_category(items, category) do
    down = String.downcase(category)
    Enum.filter(items, &(&1["category"] == down))
  end

  defp maybe_filter_protocol_search(items, nil), do: items

  defp maybe_filter_protocol_search(items, search) do
    needle = String.downcase(search)

    Enum.filter(items, fn item ->
      String.contains?(String.downcase(item["protocol"]), needle) or
        String.contains?(String.downcase(item["label"]), needle)
    end)
  end

  defp do_classification(ctx) do
    {where_sql, params} = device_where(ctx, "d")

    totals_sql = """
    SELECT
      COUNT(*)::bigint AS total_devices,
      COUNT(*) FILTER (
        WHERE COALESCE(d.type_id, 0) <> 0
          AND d.type IS NOT NULL
          AND btrim(d.type) <> ''
          AND lower(btrim(d.type)) <> 'unknown'
      )::bigint AS classified_count,
      COUNT(*) FILTER (
        WHERE COALESCE(d.type_id, 0) = 0
           OR d.type IS NULL
           OR btrim(d.type) = ''
           OR lower(btrim(d.type)) = 'unknown'
      )::bigint AS unclassified_count,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'high')::bigint AS tier_high,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'medium')::bigint AS tier_medium,
      COUNT(*) FILTER (WHERE d.metadata -> 'classification_chain' ->> 'confidence_tier' = 'low')::bigint AS tier_low,
      COUNT(*) FILTER (
        WHERE COALESCE(d.metadata -> 'classification_chain' ->> 'confidence_tier', 'none') = 'none'
      )::bigint AS tier_none
    FROM platform.ocsf_devices AS d
    WHERE #{where_sql}
    """

    families_sql = """
    SELECT
      COALESCE(d.metadata -> 'classification_chain' ->> 'winning_family', 'unknown') AS family,
      COUNT(*)::bigint AS device_count
    FROM platform.ocsf_devices AS d
    WHERE #{where_sql}
      AND d.metadata -> 'classification_chain' ->> 'winning_family' IS NOT NULL
    GROUP BY family
    ORDER BY device_count DESC, family ASC
    """

    sources_sql = """
    SELECT
      COALESCE(NULLIF(btrim(d.metadata ->> 'classification_source'), ''), 'unclassified') AS source,
      COUNT(*)::bigint AS device_count
    FROM platform.ocsf_devices AS d
    WHERE #{where_sql}
    GROUP BY source
    ORDER BY device_count DESC, source ASC
    """

    with {:ok, %{rows: [[total, classified, unclassified, high, medium, low, none]]}} <-
           Repo.query(totals_sql, params),
         {:ok, %{rows: family_rows}} <- Repo.query(families_sql, params),
         {:ok, %{rows: source_rows}} <- Repo.query(sources_sql, params) do
      family_counts = Map.new(family_rows, fn [fam, count] -> {fam, count} end)

      evidence_families =
        Enum.map(ClassificationRulePack.evidence_families(), fn family ->
          %{
            "family" => family,
            "device_count" => Map.get(family_counts, family, 0),
            "drilldown_query" =>
              "in:devices metadata.classification_chain.winning_family:#{family}"
          }
        end)

      sources =
        Enum.map(source_rows, fn [source, count] ->
          drilldown =
            if source == "unclassified",
              do: "in:devices unclassified:true",
              else: "in:devices classification_source:#{source}"

          %{
            "source" => source,
            "device_count" => count,
            "drilldown_query" => drilldown
          }
        end)

      {:ok,
       %{
         "partition" => ctx.partition,
         "time_window" => ctx.time_window,
         "rule_pack_version" => rule_pack_version(),
         "total_devices" => total,
         "classified_count" => classified,
         "unclassified_count" => unclassified,
         "confidence_tiers" => %{
           "high" => high,
           "medium" => medium,
           "low" => low,
           "none" => none
         },
         "evidence_families" => evidence_families,
         "sources" => sources
       }}
    end
  end

  defp do_fingerprints(ctx, kind, min_count, search) do
    {where_sql, params} = device_where(ctx, "d")
    {expr_sql, os_family_sql, drilldown_prefix} = fingerprint_expr(kind)

    next_idx = length(params) + 1

    {search_clause, params} =
      if search do
        {"AND #{expr_sql} ILIKE $#{next_idx}", params ++ ["%#{escape_like(search)}%"]}
      else
        {"", params}
      end

    count_idx = length(params) + 1
    limit_idx = count_idx + 1
    offset_idx = count_idx + 2
    query_params = params ++ [min_count, ctx.limit, ctx.offset]

    sql = """
    WITH grouped AS (
      SELECT
        #{expr_sql} AS fp_value,
        #{os_family_sql} AS os_family,
        COUNT(DISTINCT d.uid)::bigint AS device_count,
        COUNT(DISTINCT NULLIF(btrim(d.agent_id), ''))::bigint AS sensor_count,
        MIN(d.first_seen_time) AS first_observed_at,
        MAX(d.last_seen_time) AS last_observed_at
      FROM platform.ocsf_devices AS d
      WHERE #{where_sql}
        AND NULLIF(btrim(#{expr_sql}), '') IS NOT NULL
        #{search_clause}
      GROUP BY fp_value, os_family
      HAVING COUNT(DISTINCT d.uid) >= $#{count_idx}
    )
    SELECT
      fp_value,
      os_family,
      device_count,
      sensor_count,
      first_observed_at,
      last_observed_at,
      COUNT(*) OVER ()::bigint AS total_rows
    FROM grouped
    ORDER BY device_count DESC, fp_value ASC
    LIMIT $#{limit_idx} OFFSET $#{offset_idx}
    """

    with {:ok, %{rows: rows}} <- Repo.query(sql, query_params) do
      total =
        case rows do
          [[_, _, _, _, _, _, t] | _] -> t
          [] -> 0
        end

      items =
        Enum.map(rows, fn [value, os_family, device_count, sensor_count, first_obs, last_obs, _t] ->
          %{
            "kind" => kind,
            "value" => value,
            "label" => value,
            "os_family" => os_family,
            "device_count" => device_count,
            "sensor_count" => sensor_count,
            "first_observed_at" => format_dt(first_obs),
            "last_observed_at" => format_dt(last_obs),
            "drilldown_query" => "in:devices #{drilldown_prefix}:#{value}"
          }
        end)

      {:ok, pagination_response(items, total, ctx.limit, ctx.offset)}
    end
  end

  defp fingerprint_expr("ja4") do
    {
      "d.metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4'",
      "COALESCE(d.os -> 'passive_fingerprint' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'os' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family')",
      "ja4"
    }
  end

  defp fingerprint_expr("ja4s") do
    {
      "d.metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4s'",
      "COALESCE(d.os -> 'passive_fingerprint' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'os' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family')",
      "ja4s"
    }
  end

  defp fingerprint_expr("hassh") do
    {
      "d.metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh'",
      "COALESCE(d.os -> 'passive_fingerprint' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'os' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family')",
      "hassh"
    }
  end

  defp fingerprint_expr("passive_os") do
    expr =
      "COALESCE(d.os -> 'passive_fingerprint' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'os' ->> 'family', d.metadata -> 'passive_fingerprint' -> 'tcp' ->> 'os_family')"

    {expr, expr, "passive_os"}
  end

  defp do_sensors(ctx, include_profiles?) do
    sql = """
    SELECT
      aa.agent_uid,
      a.name AS agent_name,
      a.last_seen_time AS last_report_at,
      COUNT(DISTINCT d.uid)::bigint AS observed_device_count,
      COUNT(DISTINCT proto_key)::bigint AS observed_protocol_count
    FROM platform.addon_assignments AS aa
    LEFT JOIN platform.ocsf_agents AS a ON a.uid = aa.agent_uid
    LEFT JOIN platform.ocsf_devices AS d
      ON d.agent_id = aa.agent_uid
     AND d.partition = $1
     AND d.deleted_at IS NULL
    LEFT JOIN LATERAL jsonb_object_keys(
      CASE WHEN jsonb_typeof(d.metadata -> 'dpi') = 'object'
           THEN d.metadata -> 'dpi' ELSE '{}'::jsonb END
    ) AS proto_key ON true
    WHERE aa.enabled = true AND aa.addon_id = 'netprobe'
    GROUP BY aa.agent_uid, a.name, a.last_seen_time
    ORDER BY aa.agent_uid ASC
    LIMIT $2 OFFSET $3
    """

    profiles = if include_profiles?, do: load_profiles(ctx.partition), else: []

    with {:ok, %{rows: rows}} <- Repo.query(sql, [ctx.partition, ctx.limit, ctx.offset]) do
      sensors =
        Enum.map(rows, fn [agent_uid, agent_name, last_report_at, dev_count, proto_count] ->
          base = %{
            "agent_id" => agent_uid,
            "agent_name" => agent_name || agent_uid,
            "last_report_at" => format_dt(last_report_at),
            "observed_device_count" => dev_count,
            "observed_protocol_count" => proto_count
          }

          if include_profiles? do
            profile_entries = format_profile_bindings(profiles)

            Map.merge(base, %{
              "profiles" => profile_entries,
              "capture_interfaces" => merge_profile_interfaces(profiles),
              "capture_mode" => primary_capture_mode(profiles)
            })
          else
            base
          end
        end)

      {:ok,
       %{
         "partition" => ctx.partition,
         "items" => sensors,
         "guidance" => deployment_guidance(),
         "pagination" => %{
           "limit" => ctx.limit,
           "offset" => ctx.offset,
           "total" => length(sensors),
           "has_more" => length(sensors) == ctx.limit
         }
       }}
    end
  end

  defp load_profiles(partition) do
    actor = SystemActor.system(:passive_visibility)

    VisibilityProfile
    |> Ash.Query.for_read(:list_targeting_profiles, %{}, actor: actor)
    |> Ash.Query.filter(partition_id == ^partition)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end

  defp format_profile_bindings(profiles) do
    Enum.map(profiles, fn profile ->
      %{
        "id" => profile.id,
        "name" => profile.name,
        "capture_mode" => if(profile.capture_mode, do: Atom.to_string(profile.capture_mode)),
        "capture_interfaces" =>
          Enum.map(List.wrap(profile.capture_interfaces), fn iface ->
            %{"name" => iface, "kind" => classify_interface_kind(iface)}
          end)
      }
    end)
  end

  defp merge_profile_interfaces(profiles) do
    profiles
    |> Enum.flat_map(&List.wrap(&1.capture_interfaces))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn iface -> %{"name" => iface, "kind" => classify_interface_kind(iface)} end)
  end

  defp primary_capture_mode(profiles) do
    Enum.find_value(profiles, fn profile ->
      if profile.capture_mode, do: Atom.to_string(profile.capture_mode)
    end)
  end

  defp do_changes(scope, ctx, event_code) do
    codes =
      if event_code && event_code in @passive_change_codes do
        [event_code]
      else
        @passive_change_codes
      end

    query =
      OcsfEvent
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.sort(time: :desc)
      |> Ash.Query.filter(log_provider == "passive_visibility" or status_code in ^codes)
      |> maybe_filter_since(ctx.since)
      |> Ash.Query.limit(ctx.limit)
      |> Ash.Query.offset(ctx.offset)

    case Ash.read(query, scope: scope) do
      {:ok, page} ->
        events = extract_results(page)

        items =
          Enum.map(events, fn event ->
            %{
              "id" => event.id,
              "time" => format_dt(event.time),
              "event_code" => get_in(event.metadata || %{}, ["event_code"]) || event.status_code,
              "severity" => event.severity,
              "severity_id" => event.severity_id,
              "message" => event.message,
              "device_uid" => get_in(event.device || %{}, ["uid"]),
              "device_ip" => get_in(event.device || %{}, ["ip"]),
              "passive_change" =>
                event.unmapped
                |> get_map("passive_change")
                |> redact_map()
            }
          end)

        {:ok, pagination_response(items, length(items), ctx.limit, ctx.offset)}

      {:error, _reason} ->
        {:ok, pagination_response([], 0, ctx.limit, ctx.offset)}
    end
  end

  defp count_recent_changes(scope, ctx) do
    query =
      OcsfEvent
      |> Ash.Query.for_read(:read, %{}, scope: scope)
      |> Ash.Query.filter(
        log_provider == "passive_visibility" or status_code in ^@passive_change_codes
      )
      |> maybe_filter_since(ctx.since)
      |> Ash.Query.limit(500)

    case Ash.read(query, scope: scope) do
      {:ok, page} -> page |> extract_results() |> length()
      {:error, _} -> 0
    end
  end

  defp maybe_filter_since(query, nil), do: query
  defp maybe_filter_since(query, since), do: Ash.Query.filter(query, time >= ^since)

  defp extract_results(%Ash.Page.Keyset{results: results}), do: results
  defp extract_results(%Ash.Page.Offset{results: results}), do: results
  defp extract_results(results) when is_list(results), do: results
  defp extract_results(_), do: []

  defp fetch_device(scope, partition, uid) do
    Device
    |> Ash.Query.for_read(:read, %{}, scope: scope)
    |> Ash.Query.filter(uid == ^uid and partition == ^partition and is_nil(deleted_at))
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %Device{} = device} -> {:ok, device}
      {:ok, nil} -> {:error, :not_found}
      {:error, %Ash.Error.Query.NotFound{}} -> {:error, :not_found}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- Per-device shaping helpers ----------------------------------------------

  defp build_dpi_list(dpi_map, metadata) do
    dpi_map
    |> Enum.flat_map(fn {key, value} ->
      with {:ok, normalized_key} <- DpiProtocolCatalog.normalize_key(key),
           true <- is_map(value) do
        entry = DpiProtocolCatalog.lookup(normalized_key)

        [
          %{
            "protocol" => entry.key,
            "label" => entry.label,
            "category" => entry.category,
            "sensitivity" => entry.sensitivity,
            "count" => value["count"],
            "confidence" => value["confidence"],
            "last_observed_at" => value["last_observed_at"],
            "first_observed_at" => value["first_observed_at"],
            "source" => value["source"] || metadata["dpi.source"],
            "interface" => value["interface"] || metadata["dpi.interface"],
            "drilldown_query" => "in:devices dpi_protocol:#{entry.key}"
          }
        ]
      else
        _ -> []
      end
    end)
    |> Enum.sort_by(fn row -> {-(row["count"] || 0), row["protocol"]} end)
  end

  defp build_passive_fingerprint_detail(pf, os, metadata, mac) do
    os_pf = get_map(os, "passive_fingerprint")
    pf_os = get_map(pf, "os")
    pf_tcp = get_map(pf, "tcp")
    pf_tls = get_map(pf, "tls")
    pf_ssh = get_map(pf, "ssh")
    pf_http = get_map(pf, "http")
    pf_recog = get_map(pf, "recog")
    pf_dhcp = get_map(pf, "dhcp")

    randomized? =
      pf_dhcp["mac_randomized"] == true or
        metadata["mac_randomized"] == true or
        (is_binary(mac) and Mac.locally_administered_mac?(mac))

    %{
      "os" => %{
        "family" => pf_os["family"] || os_pf["family"] || pf_tcp["os_family"],
        "name" => pf_os["name"] || os_pf["name"] || pf_tcp["os_name"],
        "version_range" => pf_os["version_range"] || os_pf["version_range"],
        "confidence" => pf_os["confidence"] || os_pf["confidence"] || pf_tcp["confidence"],
        "agreement_count" => pf_os["agreement_count"] || os_pf["agreement_count"],
        "disagreement" => pf_os["disagreement"] || os_pf["disagreement"],
        "observed_at" => pf_os["observed_at"] || os_pf["observed_at"]
      },
      "tcp" =>
        Map.take(pf_tcp, [
          "p0f_signature",
          "signature",
          "os_family",
          "os_name",
          "confidence",
          "source",
          "interface",
          "observed_at"
        ]),
      "tls" =>
        Map.take(pf_tls, ["ja4", "ja4s", "sni_redacted", "source", "interface", "observed_at"]),
      "ssh" =>
        Map.take(pf_ssh, [
          "hassh",
          "hassh_server",
          "hassh_match",
          "source",
          "interface",
          "observed_at"
        ]),
      "http" =>
        Map.take(pf_http, [
          "user_agent",
          "server",
          "accept_language",
          "source",
          "interface",
          "observed_at"
        ]),
      "recog" => pf_recog,
      "dhcp" =>
        pf_dhcp
        |> Map.take([
          "hostname",
          "vendor_class",
          "message_type",
          "option_order",
          "parameter_request_list",
          "source",
          "interface",
          "observed_at"
        ])
        |> Map.put("mac_randomized", randomized?)
    }
  end

  defp normalize_classification_chain(chain) when map_size(chain) == 0, do: nil

  defp normalize_classification_chain(chain) do
    signals =
      chain
      |> Map.get("signals", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(ClassificationRulePack.max_chain_signals())

    Map.put(chain, "signals", signals)
  end

  defp extract_sensor_provenance(dpi_map, pf) do
    dpi_sensors =
      dpi_map
      |> Map.values()
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn entry ->
        %{
          "source" => entry["source"],
          "interface" => entry["interface"],
          "observed_at" => entry["last_observed_at"]
        }
      end)

    pf_sensors =
      pf
      |> Map.values()
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn entry ->
        %{
          "source" => entry["source"],
          "interface" => entry["interface"],
          "observed_at" => entry["observed_at"]
        }
      end)

    (dpi_sensors ++ pf_sensors)
    |> Enum.reject(fn s -> is_nil(s["source"]) and is_nil(s["interface"]) end)
    |> Enum.uniq_by(fn s -> {s["source"], s["interface"]} end)
  end

  # -- SQL / cache / parsing helpers -------------------------------------------

  defp device_where(ctx, alias_name) do
    clauses = [
      "#{alias_name}.deleted_at IS NULL",
      "#{alias_name}.partition = $1"
    ]

    params = [ctx.partition]

    {clauses, params} =
      case ctx.since do
        %DateTime{} = since ->
          idx = length(params) + 1
          {clauses ++ ["#{alias_name}.last_seen_time >= $#{idx}"], params ++ [since]}

        nil ->
          {clauses, params}
      end

    {clauses, params} =
      if ctx.agent_id do
        idx = length(params) + 1
        {clauses ++ ["#{alias_name}.agent_id = $#{idx}"], params ++ [ctx.agent_id]}
      else
        {clauses, params}
      end

    {Enum.join(clauses, " AND "), params}
  end

  defp cached(key, fun) do
    now = System.monotonic_time(:millisecond)

    case :ets.whereis(@cache_table) do
      :undefined ->
        fun.()

      table ->
        case :ets.lookup(table, key) do
          [{^key, expires_at, value}] when expires_at > now ->
            value

          _ ->
            result = fun.()

            if match?({:ok, _}, result) do
              maybe_trim_cache(table)
              :ets.insert(table, {key, now + @cache_ttl_ms, result})
            end

            result
        end
    end
  end

  defp maybe_trim_cache(table) do
    if :ets.info(table, :size) >= @cache_max_entries do
      :ets.delete_all_objects(table)
    end
  end

  defp rule_pack_version do
    case DeviceEnrichmentRules.rule_pack_info() do
      %{pack_version: version} -> version
      _ -> nil
    end
  end

  defp parse_partition(nil), do: {:ok, "default"}
  defp parse_partition(""), do: {:ok, "default"}

  defp parse_partition(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> {:ok, "default"}
      Regex.match?(@partition_regex, trimmed) -> {:ok, trimmed}
      true -> {:error, {:invalid, "invalid partition"}}
    end
  end

  defp parse_partition(_), do: {:error, {:invalid, "invalid partition"}}

  defp parse_time_window(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    case Map.fetch(@time_windows, normalized) do
      {:ok, nil} ->
        {:ok, normalized, nil}

      {:ok, seconds} ->
        {:ok, normalized, DateTime.shift(DateTime.utc_now(), second: -seconds)}

      :error ->
        {:error, {:invalid, "time must be one of: #{Enum.join(time_windows(), ", ")}"}}
    end
  end

  defp parse_time_window(_), do: {:error, {:invalid, "invalid time window"}}

  defp parse_fingerprint_kind(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    if normalized in @fingerprint_kinds do
      {:ok, normalized}
    else
      {:error, {:invalid, "kind must be one of: #{Enum.join(@fingerprint_kinds, ", ")}"}}
    end
  end

  defp parse_fingerprint_kind(_), do: {:error, {:invalid, "invalid fingerprint kind"}}

  defp clamp_min_count(nil), do: 1
  defp clamp_min_count(val) when is_integer(val) and val >= 1, do: val

  defp clamp_min_count(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} when parsed >= 1 -> parsed
      _ -> 1
    end
  end

  defp clamp_min_count(_), do: 1

  defp paginate_list(items, limit, offset) do
    total = length(items)
    sliced = items |> Enum.drop(offset) |> Enum.take(limit)
    pagination_response(sliced, total, limit, offset)
  end

  defp pagination_response(items, total, limit, offset) do
    %{
      "items" => items,
      "pagination" => %{
        "limit" => limit,
        "offset" => offset,
        "total" => total,
        "has_more" => offset + length(items) < total
      }
    }
  end

  defp has_permission?(%{permissions: %MapSet{} = permissions}, permission) do
    RBAC.Catalog.holds?(permissions, permission)
  end

  defp has_permission?(%{user: user}, permission) when not is_nil(user) do
    RBAC.has_permission?(user, permission)
  end

  defp has_permission?(_scope, _permission), do: false

  defp scope_partition(%{partition: partition}) when is_binary(partition), do: partition
  defp scope_partition(_), do: nil

  defp opt(opts, key) when is_list(opts), do: Keyword.get(opts, key)

  defp opt(opts, key) when is_map(opts),
    do: Map.get(opts, key, Map.get(opts, Atom.to_string(key)))

  defp get_map(map, key) when is_map(map) do
    case Map.get(map, key) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  defp get_map(_map, _key), do: %{}

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_), do: nil

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp round_optional_float(nil), do: nil
  defp round_optional_float(val) when is_float(val), do: Float.round(val, 4)
  defp round_optional_float(val) when is_integer(val), do: val * 1.0
  defp round_optional_float(_), do: nil

  defp format_dt(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_dt(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt) <> "Z"
  defp format_dt(value), do: value
end
