defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorker.EnrichmentLoaders do
  @moduledoc """
  Production CNPG loaders for the attribution, network-enrichment, AXIS/MQTT,
  and edge revocation D8 snapshots consumed by `rust/snapshot-client`.

  Every loader returns `{:ok, binary}` or `{:error, reason}` without swallowing
  database or Ash failures so `SnapshotSyncWorker` retains the last valid
  snapshot on transient errors.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.FlowEnrichment
  alias ServiceRadar.Observability.NetflowAppClassificationRule
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher

  require Ash.Query

  # Mirrors `ServiceRadar.EventWriter.AxisEventRule` topic patterns because
  # AXIS event classification rules are compiled in Core rather than stored in
  # a CNPG table.
  @axis_high_severity_patterns ~w(
    tampering sabotage videoloss video_loss storagedisruption storagefailure
    hardwarefailure fanfailure temperatureabove casingopen shockdetected
  )

  @axis_low_severity_patterns ~w(
    motion vmd objectanalytics fenceguard loiteringguard crossline
    audio digitalinput trigger pir
  )

  @confirmed_addresses_sql """
  SELECT
    COALESCE(d.partition, 'default') AS partition,
    d.ip AS ip,
    d.uid AS device_uid,
    d.deleted_at
  FROM platform.ocsf_devices d
  WHERE d.deleted_at IS NULL
    AND d.ip IS NOT NULL
    AND d.ip <> ''
    AND d.uid IS NOT NULL
    AND d.uid <> ''
  UNION
  SELECT
    COALESCE(a.partition, d.partition, 'default') AS partition,
    a.alias_value AS ip,
    a.device_id AS device_uid,
    d.deleted_at
  FROM platform.device_alias_states a
  JOIN platform.ocsf_devices d ON d.uid = a.device_id
  WHERE a.alias_type IN ('ip', 'interface_ip')
    AND a.state IN ('confirmed', 'updated')
    AND d.deleted_at IS NULL
    AND a.alias_value IS NOT NULL
    AND a.alias_value <> ''
    AND a.device_id IS NOT NULL
    AND a.device_id <> ''
  ORDER BY partition, ip, device_uid
  """

  @agents_sql """
  SELECT a.uid AS agent_id, a.device_uid, d.deleted_at
  FROM platform.ocsf_agents a
  JOIN platform.ocsf_devices d ON d.uid = a.device_uid
  WHERE a.device_uid IS NOT NULL AND a.device_uid <> ''
  ORDER BY a.uid
  """

  @interfaces_sql """
  SELECT
    i.device_id AS device_uid,
    i.if_index,
    i.if_name,
    COALESCE(i.timestamp BETWEEN now() - interval '24 hours' AND now(), false) AS recent,
    i.if_descr,
    i.if_alias,
    COALESCE(i.speed_bps, i.if_speed) AS speed_bps,
    i.if_phys_address AS mac, d.deleted_at
  FROM platform.discovered_interfaces i
  JOIN platform.ocsf_devices d ON d.uid = i.device_id
  WHERE i.if_index IS NOT NULL
    AND i.device_id IS NOT NULL
    AND i.device_id <> ''
  ORDER BY i.device_id, i.if_index
  """

  @plugin_assignments_sql """
  SELECT
    pa.id::text AS assignment_id,
    pa.agent_uid AS agent_id,
    COALESCE(NULLIF(pa.params->>'device_uid', ''), a.device_uid) AS device_uid,
    pa.plugin_id AS plugin_name, pa.partition_id AS partition, d.deleted_at,
    pkg.manifest AS manifest
  FROM platform.plugin_assignments pa
  LEFT JOIN platform.ocsf_agents a ON a.uid = pa.agent_uid
  LEFT JOIN platform.plugin_packages pkg
    ON pkg.id = COALESCE(pa.rollout_plugin_package_id, pa.plugin_package_id) AND pkg.status = 'approved'
  LEFT JOIN platform.ocsf_devices d
    ON d.uid = COALESCE(NULLIF(pa.params->>'device_uid', ''), a.device_uid)
  WHERE pa.enabled = true
  ORDER BY pa.id
  """

  @identifiers_sql """
  SELECT d.partition, cs.vendor || ':camera:' || cs.vendor_camera_id AS ref, d.uid, 0 AS priority
  FROM platform.camera_sources cs
  JOIN platform.ocsf_devices d ON d.uid = cs.device_uid AND d.deleted_at IS NULL
  UNION ALL
  SELECT di.partition, di.identifier_value, d.uid, 1
  FROM platform.device_identifiers di
  JOIN platform.ocsf_devices d ON d.uid = di.device_id AND d.partition = di.partition
  WHERE di.identifier_type = 'integration_id' AND d.deleted_at IS NULL
  ORDER BY priority, partition, ref
  """

  @active_oui_snapshot_sql """
  SELECT id::text AS id, source_sha256, record_count, promoted_at
  FROM platform.netflow_oui_dataset_snapshots
  WHERE is_active = TRUE
  LIMIT 1
  """

  @oui_by_snapshot_sql """
  SELECT p.oui_prefix_hex, p.organization
  FROM platform.netflow_oui_prefixes p
  WHERE p.snapshot_id = $1::uuid
  ORDER BY p.oui_prefix_hex
  """

  @active_provider_snapshot_sql """
  SELECT id::text AS id, source_sha256, record_count, promoted_at
  FROM platform.netflow_provider_dataset_snapshots
  WHERE is_active = TRUE
  LIMIT 1
  """

  @providers_by_snapshot_sql """
  SELECT c.cidr::text AS cidr, c.provider
  FROM platform.netflow_provider_cidrs c
  WHERE c.snapshot_id = $1::uuid
  ORDER BY c.cidr::text
  """

  @active_prefix_tags_sql """
  SELECT host(t.prefix) || '/' || masklen(t.prefix) AS cidr, t.tags, s.source
  FROM platform.prefix_tags t
  JOIN platform.prefix_tag_snapshots s ON s.id = t.snapshot_id
  WHERE s.is_active = TRUE
  ORDER BY t.prefix, s.source, t.vrf
  """

  @geo_cache_sql """
  SELECT ip, country_iso2, region, city, asn, latitude, longitude
  FROM platform.ip_geo_enrichment_cache
  WHERE error IS NULL
    AND is_private = false
    AND expires_at > NOW()
  ORDER BY ip
  """

  @mqtt_devices_sql """
  SELECT DISTINCT
    cs.vendor_camera_id AS client_id,
    cs.device_uid,
    cs.metadata ->> 'partition' AS partition,
    cs.metadata ->> 'topic_prefix' AS topic_prefix
  FROM platform.camera_sources cs
  JOIN platform.ocsf_devices d ON d.uid = cs.device_uid AND d.deleted_at IS NULL
  WHERE LOWER(cs.vendor) LIKE 'axis%'
    AND cs.vendor_camera_id IS NOT NULL
    AND cs.vendor_camera_id <> ''
    AND cs.device_uid IS NOT NULL
    AND cs.device_uid <> ''
  UNION
  SELECT DISTINCT
    di.identifier_value AS client_id,
    cs.device_uid,
    cs.metadata ->> 'partition' AS partition,
    cs.metadata ->> 'topic_prefix' AS topic_prefix
  FROM platform.camera_sources cs
  JOIN platform.ocsf_devices d ON d.uid = cs.device_uid AND d.deleted_at IS NULL
  JOIN platform.device_identifiers di
    ON di.device_id = cs.device_uid
   AND di.identifier_type IN ('hardware_serial', 'mac')
  WHERE LOWER(cs.vendor) LIKE 'axis%'
    AND di.identifier_value IS NOT NULL
    AND di.identifier_value <> ''
    AND cs.device_uid IS NOT NULL
    AND cs.device_uid <> ''
  ORDER BY client_id, device_uid
  """

  @revoked_intervals_sql """
  SELECT
    h.id::text AS revocation_id,
    h.agent_id,
    COALESCE(p.slug, 'default') AS partition,
    h.network_scope_id::text AS spool_id,
    CASE
      WHEN EXTRACT(EPOCH FROM h.active_from) < 0 THEN 0::bigint
      ELSE (EXTRACT(EPOCH FROM h.active_from) * 1000000000)::bigint
    END AS start_ns,
    CASE
      WHEN EXTRACT(EPOCH FROM h.active_until) > 9000000000 THEN 9000000000000000000::bigint
      WHEN EXTRACT(EPOCH FROM h.active_until) < 0 THEN 0::bigint
      ELSE (EXTRACT(EPOCH FROM h.active_until) * 1000000000)::bigint
    END AS end_ns,
    h.ended_reason AS reason
  FROM platform.edge_authority_history h
  LEFT JOIN platform.partitions p ON p.id = h.network_scope_id
  WHERE h.ended_reason IN ('certificate_revoked', 'revoked_cause_unknown')
  ORDER BY h.id
  """

  @doc "AXIS topic classification rules mirroring `ServiceRadar.EventWriter.AxisEventRule`."
  @spec axis_event_rules() :: [map()]
  def axis_event_rules do
    high =
      Enum.map(@axis_high_severity_patterns, fn pattern ->
        %{
          "rule_id" => "axis-high-#{pattern}",
          "topic_match" => pattern,
          "event_type" => "ip_camera",
          "severity_id" => 4
        }
      end)

    low =
      Enum.map(@axis_low_severity_patterns, fn pattern ->
        %{
          "rule_id" => "axis-low-#{pattern}",
          "topic_match" => pattern,
          "event_type" => "ip_camera",
          "severity_id" => 2
        }
      end)

    high ++ low
  end

  @doc "Loads live primary and confirmed/updated alias addresses, agents, interfaces, and enabled plugin assignments."
  @spec load_device_attribution(function(), function()) :: {:ok, binary()} | {:error, term()}
  def load_device_attribution(query_maps, q) do
    with {:ok, addr_rows} <- query_maps.(q, @confirmed_addresses_sql),
         {:ok, agent_rows} <- query_maps.(q, @agents_sql),
         {:ok, iface_rows} <- query_maps.(q, @interfaces_sql),
         {:ok, plugin_rows} <- query_maps.(q, @plugin_assignments_sql),
         {:ok, identifiers} <- query_maps.(q, @identifiers_sql) do
      live = fn rows -> Enum.filter(rows, &is_nil(&1["deleted_at"])) end

      refs =
        identifiers
        |> Enum.filter(&(&1["partition"] && &1["ref"]))
        |> Enum.group_by(& &1["partition"])
        |> Map.new(fn {partition, rows} ->
          {partition, Map.new(rows, &{&1["ref"], &1["uid"]})}
        end)

      addresses =
        addr_rows
        |> live.()
        |> Enum.filter(&valid_ip?(&1["ip"]))
        |> Enum.map(fn row ->
          %{
            partition: to_string(row["partition"] || "default"),
            ip: String.trim(to_string(row["ip"])),
            device_uid: to_string(row["device_uid"]),
            confirmed: true
          }
        end)
        |> Enum.uniq_by(&{&1.partition, &1.ip, &1.device_uid})

      interfaces =
        Enum.map(live.(iface_rows), fn row ->
          %{
            device_uid: to_string(row["device_uid"]),
            if_index: int_or(row["if_index"], 0),
            if_name: row["if_name"],
            recent: row["recent"] == true,
            if_descr: row["if_descr"],
            if_alias: row["if_alias"],
            speed_bps: non_neg_int_or_nil(row["speed_bps"]),
            mac: row["mac"]
          }
        end)

      assignments =
        Enum.map(live.(plugin_rows), fn row ->
          %{
            partition: row["partition"] || "",
            sources: approved_sources(row["manifest"]),
            assignment_id: to_string(row["assignment_id"] || ""),
            agent_id: to_string(row["agent_id"] || ""),
            device_uid: row["device_uid"],
            plugin_name: to_string(row["plugin_name"] || "")
          }
        end)

      {:ok,
       SnapshotPublisher.encode_device_attribution_snapshot(%{
         addresses: addresses,
         identifiers: refs,
         agents: live.(agent_rows),
         interfaces: interfaces,
         plugin_assignments: assignments
       })}
    end
  end

  defp approved_sources(manifest) when is_map(manifest) do
    case ServiceRadar.Plugins.Manifest.from_map(manifest) do
      {:ok, parsed} ->
        parsed.integrations
        |> Map.get("inventory_sources", [])
        |> Enum.map(& &1["source"])
        |> Enum.filter(&is_binary/1)

      _ ->
        []
    end
  end

  defp approved_sources(_), do: []

  @doc "Loads OUI prefixes from the active `netflow_oui_dataset_snapshots` row, reusing `cache` when metadata is unchanged."
  @spec load_oui_table(function(), function(), map()) ::
          {{:ok, binary()} | {:error, term()}, map()}
  def load_oui_table(query_maps, q, cache \\ %{}) do
    load_cached_snapshot(
      query_maps,
      q,
      cache,
      :oui,
      @active_oui_snapshot_sql,
      @oui_by_snapshot_sql,
      SnapshotPublisher.encode_oui_snapshot(%{}),
      &encode_oui_snapshot_rows/1,
      :oui
    )
  end

  @doc "Loads enabled `NetflowAppClassificationRule` rows, propagating Ash/DB errors."
  @spec load_flow_app_rules((-> {:ok, list() | map()} | {:error, term()})) ::
          {:ok, binary()} | {:error, term()}
  def load_flow_app_rules(flow_rules_fun) do
    case flow_rules_fun.() do
      {:ok, list} when is_list(list) ->
        encode_flow_app_rules(list)

      {:ok, %{results: list}} when is_list(list) ->
        encode_flow_app_rules(list)

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_flow_app_rules_result, other}}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp encode_flow_app_rules(list) do
    rules =
      Enum.map(list, fn rule ->
        %{
          "name" => to_string(rule.id),
          "app_name" => rule.app_label,
          "priority" => rule.priority || 0,
          "protocol" => rule.protocol_num,
          "dst_port" => rule.dst_port,
          "src_port" => Map.get(rule, :src_port),
          "partition" => Map.get(rule, :partition),
          "src_cidr" => rule.src_cidr && to_string(rule.src_cidr),
          "dst_cidr" => rule.dst_cidr && to_string(rule.dst_cidr)
        }
      end)

    {:ok, Jason.encode!(%{"rules" => rules})}
  end

  @doc "Default Ash loader for enabled `NetflowAppClassificationRule` rows."
  @spec default_flow_app_rules() :: {:ok, list()} | {:error, term()}
  def default_flow_app_rules do
    actor = SystemActor.system(:snapshot_sync_worker)

    NetflowAppClassificationRule
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(actor: actor)
  end

  @default_geo_cache_ttl_ms to_timeout(minute: 15)

  @doc """
  Loads active provider CIDRs (cached by snapshot metadata), active prefix tags,
  and unexpired IP geo cache entries (cached for `geo_cache_ttl_ms`, default 15
  minutes, so individual IP expirations do not churn the `network_tries` object).
  """
  @spec load_network_tries(function(), function(), map(), keyword()) ::
          {{:ok, binary()} | {:error, term()}, map()}
  def load_network_tries(query_maps, q, cache \\ %{}, opts \\ []) do
    {providers_result, cache} =
      load_cached_snapshot(
        query_maps,
        q,
        cache,
        :providers,
        @active_provider_snapshot_sql,
        @providers_by_snapshot_sql,
        "[]",
        &encode_providers_json/1,
        :providers
      )

    {geo_result, cache} = load_cached_geo(query_maps, q, cache, opts)

    result =
      with {:ok, providers_json} <- providers_result,
           {:ok, tag_rows} <- query_maps.(q, @active_prefix_tags_sql, []),
           {:ok, geo} <- geo_result do
        prefix_tags =
          tag_rows
          |> Enum.reject(
            &(&1["source"] == "provider" and not FlowEnrichment.provider_trie_enabled?())
          )
          |> Enum.map(fn row ->
            %{
              "cidr" => to_string(row["cidr"]),
              "tags" => row["tags"] |> string_list() |> Enum.sort()
            }
          end)
          |> Enum.sort_by(&{&1["cidr"], &1["tags"]})

        {:ok,
         Jason.encode!(%{
           "prefix_tag_enrichment_enabled" => FlowEnrichment.prefix_tag_enrichment_enabled?(),
           "geo_tag_derivation_enabled" => FlowEnrichment.geo_tag_derivation_enabled?(),
           "providers" => Jason.Fragment.new(providers_json),
           "prefix_tags" => prefix_tags,
           "geo" => geo
         })}
      end

    {result, cache}
  end

  defp load_cached_geo(query_maps, q, cache, opts) do
    now_ms = Keyword.get(opts, :now_ms, System.monotonic_time(:millisecond))

    ttl_ms =
      Keyword.get(
        opts,
        :geo_cache_ttl_ms,
        Application.get_env(
          :serviceradar_core,
          :network_tries_geo_cache_ttl_ms,
          @default_geo_cache_ttl_ms
        )
      )

    case Map.get(cache, :geo) do
      {fetched_at_ms, cached_geo}
      when is_integer(fetched_at_ms) and is_list(cached_geo) and now_ms - fetched_at_ms < ttl_ms ->
        {{:ok, cached_geo}, cache}

      _ ->
        case query_maps.(q, @geo_cache_sql, []) do
          {:ok, geo_rows} ->
            geo =
              geo_rows
              |> Enum.flat_map(&encode_geo_entry/1)
              |> Enum.sort_by(& &1["cidr"])

            {{:ok, geo}, Map.put(cache, :geo, {now_ms, geo})}

          {:error, reason} ->
            {{:error, reason}, cache}
        end
    end
  end

  defp load_cached_snapshot(
         query_maps,
         q,
         cache,
         cache_key,
         meta_sql,
         data_sql,
         empty_bin,
         encode_fun,
         kind
       ) do
    case query_maps.(q, meta_sql, []) do
      {:ok, []} ->
        {{:ok, empty_bin}, Map.put(cache, cache_key, :none)}

      {:ok, [meta | _]} ->
        snapshot_key = {
          to_string(meta["id"] || ""),
          meta["source_sha256"],
          meta["record_count"],
          meta["promoted_at"]
        }

        case Map.get(cache, cache_key) do
          {^snapshot_key, cached_bin} ->
            {{:ok, cached_bin}, cache}

          _ ->
            fetch_and_cache_snapshot(
              query_maps,
              q,
              cache,
              cache_key,
              snapshot_key,
              data_sql,
              encode_fun,
              kind
            )
        end

      {:error, reason} ->
        {{:error, reason}, cache}
    end
  end

  defp fetch_and_cache_snapshot(
         query_maps,
         q,
         cache,
         cache_key,
         {id, _sha, record_count, _promoted_at} = snapshot_key,
         data_sql,
         encode_fun,
         kind
       ) do
    with {:ok, dumped_id} <- dump_snapshot_id(id),
         {:ok, rows} <- query_maps.(q, data_sql, [dumped_id]) do
      if is_integer(record_count) and record_count > 0 and rows == [] do
        {{:error, {:active_snapshot_empty, kind, id}}, cache}
      else
        encoded = encode_fun.(rows)
        {{:ok, encoded}, Map.put(cache, cache_key, {snapshot_key, encoded})}
      end
    else
      :error -> {{:error, {:invalid_snapshot_id, kind, id}}, cache}
      {:error, reason} -> {{:error, reason}, cache}
    end
  end

  defp dump_snapshot_id(id) when is_binary(id), do: Ecto.UUID.dump(id)

  defp encode_oui_snapshot_rows(rows) do
    entries =
      Map.new(rows, fn row ->
        {to_string(row["oui_prefix_hex"]), to_string(row["organization"])}
      end)

    SnapshotPublisher.encode_oui_snapshot(entries)
  end

  defp encode_providers_json(rows) do
    rows
    |> Enum.map(fn row ->
      %{"cidr" => to_string(row["cidr"]), "provider" => to_string(row["provider"])}
    end)
    |> Enum.sort_by(&{&1["cidr"], &1["provider"]})
    |> Jason.encode!()
  end

  @doc "Loads compiled AXIS topic rules and camera MQTT device attributions."
  @spec load_axis_mqtt(function(), function()) :: {:ok, binary()} | {:error, term()}
  def load_axis_mqtt(query_maps, q) do
    with {:ok, devices} <- query_maps.(q, @mqtt_devices_sql) do
      mqtt_devices =
        Enum.map(devices, fn row ->
          %{
            "client_id" => to_string(row["client_id"]),
            "device_uid" => to_string(row["device_uid"]),
            "partition" => row["partition"],
            "topic_prefix" => row["topic_prefix"]
          }
        end)

      {:ok,
       Jason.encode!(%{
         "axis_event_rules" => axis_event_rules(),
         "mqtt_devices" => mqtt_devices
       })}
    end
  end

  # `revoked_intervals` comes from terminal rows in `platform.edge_authority_history`.
  # Active `grants` stay empty because `ServiceRadar.Edge.LateAdmission.issue/3`
  # mints ephemeral signed per-sequence tokens with no persistent CNPG table;
  # fabricating unsigned wildcard grants from `edge_output_grants` would bypass
  # late-admission verification.
  @doc "Loads terminal revoked authority intervals from `platform.edge_authority_history`."
  @spec load_edge_grants(function(), function()) :: {:ok, binary()} | {:error, term()}
  def load_edge_grants(query_maps, q) do
    with {:ok, scopes} <-
           query_maps.(q, "SELECT id::text AS scope_id, slug FROM platform.partitions"),
         {:ok, revoked} <- query_maps.(q, @revoked_intervals_sql) do
      partitions = Map.new(scopes, &{&1["scope_id"], &1["slug"]})
      {:ok, SnapshotPublisher.encode_edge_grants_snapshot(revoked, partitions)}
    end
  end

  defp encode_geo_entry(row) do
    case host_cidr(row["ip"]) do
      nil ->
        []

      cidr ->
        [
          %{
            "cidr" => cidr,
            "geo" => %{
              "country_code" => row["country_iso2"],
              "region" => row["region"],
              "city" => row["city"],
              "asn" => positive_int_or_nil(row["asn"]),
              "lat" => row["latitude"],
              "lon" => row["longitude"]
            }
          }
        ]
    end
  end

  defp string_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp string_list(_), do: []

  defp int_or(v, _default) when is_integer(v), do: v
  defp int_or(_v, default), do: default

  defp non_neg_int_or_nil(v) when is_integer(v) and v >= 0, do: v
  defp non_neg_int_or_nil(_), do: nil

  defp positive_int_or_nil(v) when is_integer(v) and v > 0, do: v
  defp positive_int_or_nil(_), do: nil

  defp valid_ip?(ip) when is_binary(ip) do
    match?({:ok, _}, ip |> String.trim() |> String.to_charlist() |> :inet.parse_address())
  end

  defp valid_ip?(_), do: false

  defp host_cidr(ip) when is_binary(ip) do
    trimmed = String.trim(ip)

    case trimmed |> String.to_charlist() |> :inet.parse_address() do
      {:ok, {_, _, _, _}} -> "#{trimmed}/32"
      {:ok, {_, _, _, _, _, _, _, _}} -> "#{trimmed}/128"
      _ -> nil
    end
  end

  defp host_cidr(_), do: nil
end
