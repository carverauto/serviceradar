defmodule ServiceRadar.NetworkConfig.PluginIngestor.SupersedeCheck do
  @moduledoc """
  Phased cut-over anti-flapping check for external Wasm NCM configuration
  imports.

  When an enabled native `ServiceRadar.NetworkConfig.Profile` has
  `supersede_external_ncm: true` and matches a device that already has at least
  one successful native (`ssh`, `telnet`, or `gnmi`) capture for
  `(device_uid, config_kind)`, incoming external Wasm configs are settled
  without writing a conflicting revision and a structured telemetry event is
  emitted.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.Repo

  require Logger

  @native_transports ["ssh", "telnet", "gnmi"]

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
        :telemetry.execute(
          [:serviceradar, :ncm, :external_ingest, :superseded],
          %{count: 1},
          %{
            device_uid: device_uid,
            config_kind: to_string(config_kind),
            source: source
          }
        )

        {:ok, true}

      other ->
        other
    end
  end

  defp normalize_result(true), do: {:ok, true}
  defp normalize_result(false), do: {:ok, false}
  defp normalize_result({:ok, bool}) when is_boolean(bool), do: {:ok, bool}
  defp normalize_result({:error, _reason} = err), do: err
  defp normalize_result(_other), do: {:ok, false}

  defp check_database(device_uid, config_kind, opts) do
    kind_str = to_string(config_kind)

    with {:ok, true} <- has_native_capture?(device_uid, kind_str),
         {:ok, profiles} <- load_enabled_profiles(opts) do
      superseding_profiles =
        Enum.filter(profiles, fn p ->
          p.supersede_external_ncm == true and kind_str in (p.config_kinds || [])
        end)

      if superseding_profiles == [] do
        {:ok, false}
      else
        any_profile_matches?(superseding_profiles, device_uid, opts)
      end
    end
  end

  defp has_native_capture?(device_uid, kind_str) do
    sql = """
    SELECT 1
    FROM platform.network_config_captures
    WHERE device_uid = $1
      AND config_kind = $2
      AND transport_used = ANY($3)
    LIMIT 1
    """

    case Repo.query(sql, [device_uid, kind_str, @native_transports]) do
      {:ok, %{rows: [[1]]}} -> {:ok, true}
      {:ok, %{rows: []}} -> {:ok, false}
      {:error, reason} -> {:error, {:ncm_supersede_check_failed, reason}}
    end
  end

  defp load_enabled_profiles(opts) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:network_config_plugin_ingestor))
    Profile.list_enabled(actor: actor)
  end

  defp any_profile_matches?(profiles, device_uid, opts) do
    srql_opts = Keyword.take(opts, [:actor, :srql_resolver])

    result =
      Enum.reduce_while(profiles, {:ok, false}, fn profile, acc ->
        query = "(#{profile.target_query}) uid:\"#{escape_srql(device_uid)}\""

        case TargetResolver.resolve_target_query(query, profile.vendor_syntax, srql_opts) do
          {:ok, [_ | _]} ->
            {:halt, {:ok, true}}

          {:ok, []} ->
            {:cont, acc}

          {:error, reason} ->
            Logger.warning("NCM supersede profile match failed",
              profile_id: profile.id,
              device_uid: device_uid,
              reason: inspect(reason)
            )

            {:halt, {:error, {:ncm_supersede_profile_match_failed, reason}}}
        end
      end)

    result
  end

  defp escape_srql(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end
end
