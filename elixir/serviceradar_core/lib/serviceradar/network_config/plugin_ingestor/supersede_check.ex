defmodule ServiceRadar.NetworkConfig.PluginIngestor.SupersedeCheck do
  @moduledoc """
  Phased cut-over anti-flapping check for external Wasm NCM configuration
  imports.

  When an enabled native `ServiceRadar.NetworkConfig.Profile` has
  `supersede_external_ncm: true`, covers the effective `config_kind`
  (including `scoped_gnmi` for non-root gNMI/auto profiles), currently targets
  the device via its valid SRQL `target_query`, and has recorded at least one
  successful native (`ssh`, `telnet`, or `gnmi`) capture for that device and
  kind, incoming external Wasm configs are settled without writing a
  conflicting revision and a structured counter metric is published through
  JetStream (`metrics.ncm.external_ingest`) for `rust/telemetry-writer`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.Repo

  require Logger

  @native_transports ["ssh", "telnet", "gnmi"]
  @metric_name "serviceradar.ncm.external_ingest.superseded"
  @metric_subject "metrics.ncm.external_ingest"

  @doc """
  Returns `{:ok, true}` when an incoming external config should be settled as
  superseded, `{:ok, false}` when it should be ingested normally, or
  `{:error, reason}` on a transient lookup error.
  """
  @spec superseded?(String.t(), atom(), String.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def superseded?(device_uid, config_kind, source, opts \\ []) do
    result =
      case Keyword.get(opts, :supersede_checker) do
        checker when is_function(checker, 3) ->
          normalize_result(checker.(device_uid, config_kind, opts))

        checker when is_function(checker, 2) ->
          normalize_result(checker.(device_uid, config_kind))

        _ ->
          check_database(device_uid, config_kind, opts)
      end

    case result do
      {:ok, true} ->
        emit_superseded_telemetry(device_uid, config_kind, source, opts)
        {:ok, true}

      other ->
        other
    end
  end

  @doc """
  Returns the effective config kinds produced by a native backup `profile`,
  accounting for `scoped_gnmi` produced by non-root gNMI paths.
  """
  @spec effective_config_kinds(Profile.t() | map()) :: [String.t()]
  def effective_config_kinds(profile) when is_map(profile) do
    kinds = Map.get(profile, :config_kinds) || []
    paths = Map.get(profile, :gnmi_paths) || ["/"]
    transport = Map.get(profile, :transport)
    scoped_gnmi? = transport in ["gnmi", "auto"] and "running" in kinds and paths != ["/"]

    case {transport, scoped_gnmi?} do
      {"gnmi", true} -> ["scoped_gnmi"]
      {"auto", true} -> Enum.uniq(["scoped_gnmi" | kinds])
      _ -> kinds
    end
  end

  defp normalize_result(true), do: {:ok, true}
  defp normalize_result(false), do: {:ok, false}
  defp normalize_result({:ok, bool}) when is_boolean(bool), do: {:ok, bool}
  defp normalize_result({:error, _reason} = err), do: err
  defp normalize_result(_other), do: {:ok, false}

  defp check_database(device_uid, config_kind, opts) do
    kind_str = to_string(config_kind)

    with {:ok, captured_profile_ids} <- native_capture_profile_ids(device_uid, kind_str, opts),
         true <- MapSet.size(captured_profile_ids) > 0,
         {:ok, profiles} <- load_enabled_profiles(opts) do
      superseding_profiles =
        Enum.filter(profiles, fn p ->
          p.supersede_external_ncm == true and
            MapSet.member?(captured_profile_ids, to_string(p.id)) and
            kind_str in effective_config_kinds(p)
        end)

      if superseding_profiles == [] do
        {:ok, false}
      else
        any_profile_matches?(superseding_profiles, device_uid, opts)
      end
    else
      false -> {:ok, false}
      {:error, _reason} = err -> err
    end
  end

  defp native_capture_profile_ids(device_uid, kind_str, opts) do
    query_fn = Keyword.get(opts, :capture_query_fn, &Repo.query/2)

    sql = """
    SELECT DISTINCT e.metadata->>'profile_id'
    FROM platform.network_config_captures c
    INNER JOIN platform.ncm_execution_targets t ON t.id = c.execution_target_id
    INNER JOIN platform.ncm_executions e ON e.id = t.execution_id
    WHERE c.device_uid = $1
      AND c.config_kind = $2
      AND c.transport_used = ANY($3)
      AND e.metadata->>'profile_id' IS NOT NULL
    """

    case query_fn.(sql, [device_uid, kind_str, @native_transports]) do
      {:ok, %{rows: rows}} ->
        ids =
          rows
          |> Enum.flat_map(fn
            [id] when is_binary(id) and id != "" -> [id]
            _ -> []
          end)
          |> MapSet.new()

        {:ok, ids}

      {:error, reason} ->
        {:error, {:ncm_supersede_check_failed, reason}}
    end
  end

  defp load_enabled_profiles(opts) do
    case Keyword.get(opts, :profiles_loader) do
      loader when is_function(loader, 0) ->
        loader.()

      _ ->
        actor = Keyword.get(opts, :actor, SystemActor.system(:network_config_plugin_ingestor))
        Profile.list_enabled(actor: actor)
    end
  end

  defp any_profile_matches?(profiles, device_uid, opts) do
    srql_opts = Keyword.take(opts, [:actor, :srql_resolver])

    Enum.reduce_while(profiles, {:ok, false}, fn profile, acc ->
      case TargetResolver.resolve_target_query(
             profile.target_query,
             profile.vendor_syntax,
             srql_opts
           ) do
        {:ok, targets} ->
          if Enum.any?(targets, &(&1.device_uid == device_uid)) do
            {:halt, {:ok, true}}
          else
            {:cont, acc}
          end

        {:error, reason} ->
          Logger.warning("NCM supersede profile match failed",
            profile_id: profile.id,
            device_uid: device_uid,
            reason: inspect(reason)
          )

          {:halt, {:error, {:ncm_supersede_profile_match_failed, reason}}}
      end
    end)
  end

  defp emit_superseded_telemetry(device_uid, config_kind, source, opts) do
    kind_str = to_string(config_kind)

    :telemetry.execute(
      [:serviceradar, :ncm, :external_ingest, :superseded],
      %{count: 1},
      %{
        device_uid: device_uid,
        config_kind: kind_str,
        source: source
      }
    )

    publish_metric(device_uid, kind_str, source, opts)
  end

  defp publish_metric(device_uid, kind_str, source, opts) do
    now = DateTime.to_unix(DateTime.utc_now(), :nanosecond)

    body =
      MetricBatch.encode(%MetricBatch{
        schema_version: "serviceradar.metric.v1",
        emitted_at_unix_nano: now,
        resource: %MetricResource{
          gateway_id: "core:#{node()}",
          service_name: "core",
          service_type: "ncm"
        },
        ingest_identity: %IngestIdentity{
          source: "ncm-plugin-ingestor",
          producer_kind: "core",
          payload_kind: "metrics"
        },
        metrics: [
          %Metric{
            name: @metric_name,
            kind: :METRIC_KIND_SUM,
            temporality: :METRIC_TEMPORALITY_DELTA,
            is_monotonic: true,
            tags: [
              %StringMapEntry{key: "device_uid", value: to_string(device_uid)},
              %StringMapEntry{key: "config_kind", value: kind_str},
              %StringMapEntry{key: "source", value: to_string(source)}
            ],
            points: [%MetricPoint{value: 1.0, observed_at_unix_nano: now}]
          }
        ]
      })

    publish_opts =
      opts
      |> Keyword.get(:metric_publish_opts, [])
      |> Keyword.put_new(:timeout, 500)

    case JetStreamPublish.publish(@metric_subject, body, publish_opts) do
      :ok ->
        :ok

      {:error, reason} when reason in [:timeout, :no_responders] ->
        Logger.debug("NCM superseded metric was not stored",
          device_uid: device_uid,
          config_kind: kind_str
        )

        :ok

      {:error, reason} ->
        Logger.warning("NCM superseded metric publish failed",
          device_uid: device_uid,
          config_kind: kind_str,
          reason: inspect(reason)
        )

        :ok
    end
  rescue
    _error ->
      Logger.warning("NCM superseded metric publisher raised", device_uid: device_uid)
      :ok
  catch
    :exit, _reason ->
      Logger.warning("NCM superseded metric publisher exited", device_uid: device_uid)
      :ok
  end
end
