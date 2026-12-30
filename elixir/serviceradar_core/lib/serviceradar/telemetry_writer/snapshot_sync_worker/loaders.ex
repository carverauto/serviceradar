defmodule ServiceRadar.TelemetryWriter.SnapshotSyncWorker.Loaders do
  @moduledoc """
  Coordinator and core rule/settings/Zen CNPG loaders for the nine D8 snapshots
  consumed by `rust/snapshot-client`.

  Every loader propagates database and Ash failures as `{:error, reason}` so
  `SnapshotSyncWorker` retains the last valid published payload for any failed
  family instead of overwriting it with an empty or default snapshot.
  """

  alias ServiceRadar.Observability.AnomalyDetectionConfig
  alias ServiceRadar.Observability.Zen.RuleBundle
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TelemetryWriter.SnapshotSyncWorker.EnrichmentLoaders

  @anomaly_config_sql """
  SELECT
    n_sigma,
    window_size,
    min_samples,
    confirm_slots,
    COALESCE(metric_class_overrides, '{}'::jsonb) AS metric_class_overrides,
    COALESCE(metric_denylist, ARRAY[]::text[]) AS metric_denylist,
    COALESCE(emission, '{}'::jsonb) AS emission
  FROM platform.anomaly_detection_configs
  WHERE key = 'default'
  LIMIT 1
  """

  @stateful_rules_sql """
  SELECT
    id::text AS rule_id,
    name,
    enabled,
    COALESCE(priority, 100)::bigint AS priority,
    signal,
    COALESCE(match, '{}'::jsonb) AS match,
    COALESCE(group_by, ARRAY[]::text[]) AS group_by,
    COALESCE(event, '{}'::jsonb) AS event,
    COALESCE(alert, '{}'::jsonb) AS alert,
    COALESCE(GREATEST((EXTRACT(EPOCH FROM updated_at) * 1000000)::bigint, 0), 0) AS rule_revision
  FROM platform.stateful_alert_rules
  WHERE enabled = true
  ORDER BY priority ASC, inserted_at ASC
  """

  @event_promotion_rules_sql """
  SELECT
    id::text AS rule_id,
    name,
    enabled,
    COALESCE(priority, 100)::bigint AS priority,
    COALESCE(match, '{}'::jsonb) AS match,
    COALESCE(event, '{}'::jsonb) AS event,
    COALESCE(GREATEST((EXTRACT(EPOCH FROM updated_at) * 1000000)::bigint, 0), 0) AS rule_revision
  FROM platform.event_rules
  WHERE enabled = true AND source_type = 'log'
  ORDER BY priority ASC, inserted_at ASC
  """

  @zen_rules_sql """
  SELECT stream_name, subject, name, compiled_jdm, jdm_definition
  FROM platform.zen_rules
  WHERE enabled = true
  ORDER BY stream_name, subject, "order" ASC, inserted_at ASC
  """

  @type load_result :: {:ok, binary()} | {:error, term()}
  @type bundle :: %{
          results: %{String.t() => load_result()},
          settings: Settings.t() | nil,
          enrichment_cache: map()
        }

  @doc """
  Loads all nine D8 snapshot payloads independently, returning per-family
  `{:ok, binary}` or `{:error, reason}` entries plus the loaded `Settings`
  struct when available.
  """
  @spec load_all(keyword()) :: {:ok, bundle()} | {:error, :repo_unavailable}
  def load_all(opts \\ []) do
    query_fun = Keyword.get(opts, :query_fun)

    if is_function(query_fun, 2) or Process.whereis(Repo) do
      settings_loader = Keyword.get(opts, :settings_loader, &Settings.get_settings/0)
      anomaly_config_loader = Keyword.get(opts, :anomaly_config_loader)

      flow_rules_fun =
        Keyword.get(opts, :flow_app_rules_fun, &EnrichmentLoaders.default_flow_app_rules/0)

      enrichment_cache = Keyword.get(opts, :enrichment_cache, %{})
      q = query_fun || (&default_query/2)

      {settings_result, settings_struct} = load_settings(settings_loader, q)
      revision = if settings_struct, do: settings_struct.version

      {oui_result, enrichment_cache} =
        EnrichmentLoaders.load_oui_table(&query_maps/3, q, enrichment_cache)

      {network_tries_result, enrichment_cache} =
        EnrichmentLoaders.load_network_tries(&query_maps/3, q, enrichment_cache)

      results = %{
        "settings" => settings_result,
        "rule_set" => load_rule_set(q, revision),
        "zen_bundle" => load_zen_bundle(q),
        "device_attribution" => EnrichmentLoaders.load_device_attribution(&query_maps/2, q),
        "oui_table" => oui_result,
        "flow_app_rules" => EnrichmentLoaders.load_flow_app_rules(flow_rules_fun),
        "network_tries" => network_tries_result,
        "axis_mqtt" => EnrichmentLoaders.load_axis_mqtt(&query_maps/2, q),
        "edge_grants" => EnrichmentLoaders.load_edge_grants(&query_maps/2, q),
        "anomaly_config" => load_anomaly_config(anomaly_config_loader, q)
      }

      {:ok, %{results: results, settings: settings_struct, enrichment_cache: enrichment_cache}}
    else
      {:error, :repo_unavailable}
    end
  end

  defdelegate axis_event_rules(), to: EnrichmentLoaders

  defp load_settings(loader, query) do
    with {:ok, value} <- loader.(),
         {:ok, subjects} <- ServiceRadar.TelemetryWriter.OtlpLogSubjects.load(query) do
      settings = value || Settings.defaults()
      {{:ok, SnapshotPublisher.encode_settings_snapshot(settings, subjects)}, settings}
    else
      {:error, reason} -> {{:error, reason}, nil}
    end
  rescue
    error -> {{:error, error}, nil}
  catch
    :exit, reason -> {{:error, reason}, nil}
  end

  defp load_anomaly_config(loader, _q) when is_function(loader, 0) do
    case loader.() do
      {:ok, nil} ->
        {:ok, SnapshotPublisher.encode_anomaly_config_snapshot(%AnomalyDetectionConfig{})}

      {:ok, config} when is_map(config) ->
        {:ok, SnapshotPublisher.encode_anomaly_config_snapshot(config)}

      {:error, _} = error ->
        error
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp load_anomaly_config(_loader, q) do
    with {:ok, rows} <- query_maps(q, @anomaly_config_sql) do
      config =
        case rows do
          [row | _] -> row
          [] -> %AnomalyDetectionConfig{}
        end

      {:ok, SnapshotPublisher.encode_anomaly_config_snapshot(config)}
    end
  end

  defp load_rule_set(q, revision) do
    with {:ok, stateful_rows} <- query_maps(q, @stateful_rules_sql),
         {:ok, event_promo_rows} <- query_maps(q, @event_promotion_rules_sql) do
      stateful = Enum.map(stateful_rows, &encode_stateful_rule/1)
      promotions = Enum.map(event_promo_rows, &encode_promotion_rule/1)

      payload =
        SnapshotPublisher.encode_rule_set_snapshot(%{
          revision: revision,
          promotion_rules: promotions,
          event_rules: Enum.filter(stateful, &(&1["signal"] == "event")),
          metric_rules: Enum.filter(stateful, &(&1["signal"] == "metric")),
          log_rules: Enum.filter(stateful, &(&1["signal"] == "log"))
        })

      {:ok, payload}
    end
  end

  defp encode_stateful_rule(row) do
    %{
      "rule_id" => to_string(row["rule_id"] || ""),
      "rule_revision" => non_neg_int(row["rule_revision"], 0),
      "name" => to_string(row["name"] || ""),
      "enabled" => row["enabled"] == true,
      "priority" => int_or(row["priority"], 100),
      "signal" => normalize_signal(row["signal"]),
      "match" => map_or_empty(row["match"]),
      "group_by" => string_list(row["group_by"]),
      "event" => map_or_empty(row["event"]),
      "alert" => map_or_empty(row["alert"])
    }
  end

  defp encode_promotion_rule(row) do
    %{
      "rule_id" => to_string(row["rule_id"] || ""),
      "rule_revision" => non_neg_int(row["rule_revision"], 0),
      "name" => to_string(row["name"] || ""),
      "enabled" => row["enabled"] == true,
      "priority" => int_or(row["priority"], 100),
      "match" => map_or_empty(row["match"]),
      "event" => map_or_empty(row["event"])
    }
  end

  defp load_zen_bundle(q) do
    with {:ok, rows} <- query_maps(q, @zen_rules_sql) do
      bundles =
        rows
        |> Enum.group_by(&{to_string(&1["stream_name"] || ""), to_string(&1["subject"] || "")})
        |> Enum.sort_by(fn {key, _} -> key end)
        |> Enum.flat_map(fn {{stream, subject}, group} ->
          build_zen_bundle_entry(stream, subject, group)
        end)

      {:ok, Jason.encode!(%{"schema" => "serviceradar.zen.ruleset.v1", "bundles" => bundles})}
    end
  end

  defp build_zen_bundle_entry(stream, subject, group) do
    rules =
      Enum.map(group, fn row ->
        jdm = non_empty_map(row["compiled_jdm"]) || non_empty_map(row["jdm_definition"])
        {to_string(row["name"] || ""), Jason.encode!(jdm)}
      end)

    {:ok, encoded} = RuleBundle.encode(stream, subject, rules)
    [Jason.decode!(encoded)]
  end

  defp default_query(sql, params), do: Repo.query(sql, params)

  defp query_maps(q, sql, params \\ []) do
    case q.(sql, params) do
      {:ok, %{columns: cols, rows: rows}} when is_list(cols) and is_list(rows) ->
        {:ok, Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)}

      {:ok, other} ->
        {:error, {:unexpected_query_result, other}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp normalize_signal(sig) when sig in ["log", "event", "metric"], do: sig
  defp normalize_signal(sig) when sig in [:log, :event, :metric], do: Atom.to_string(sig)
  defp normalize_signal(_), do: "log"

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_), do: %{}

  defp non_empty_map(%{} = map) when map_size(map) > 0, do: map
  defp non_empty_map(_), do: nil

  defp string_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp string_list(_), do: []

  defp int_or(v, _default) when is_integer(v), do: v
  defp int_or(_v, default), do: default

  defp non_neg_int(v, _default) when is_integer(v) and v >= 0, do: v
  defp non_neg_int(_v, default), do: default
end
