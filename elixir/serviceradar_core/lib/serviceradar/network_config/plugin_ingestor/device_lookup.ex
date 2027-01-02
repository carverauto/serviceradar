defmodule ServiceRadar.NetworkConfig.PluginIngestor.DeviceLookup do
  @moduledoc """
  Deterministic, fail-closed DIRE correlation for `serviceradar.ncm_config_batch.v1`
  entries that omit `device_uid` and supply `device_lookup`.

  Evaluates every supplied identifier across:

    1. `external_device_id` (optionally scoped by `external_source`)
    2. `serial` (`hardware_serial`)
    3. `management_ip`
    4. `hostname` (case-insensitive)

  Reconciles all distinct active device UIDs matched across every supplied
  identifier. Fails closed with `{:error, :ncm_config_device_ambiguous}` if any
  tier matches multiple devices or two supplied identifiers resolve to
  different devices, and `{:error, :ncm_config_device_not_found}` if no
  supplied identifier matches an active device.
  """

  alias ServiceRadar.Repo

  @external_id_types ["integration_id", "armis_device_id", "netbox_device_id"]

  @doc """
  Resolves a canonical `device_uid` from either an explicit `device_uid` or a
  `device_lookup` map. Accepts `:device_resolver` or `:query_fn` options for tests.
  """
  @spec resolve(map(), keyword()) ::
          {:ok, String.t()}
          | {:error, :ncm_config_device_not_found | :ncm_config_device_ambiguous | term()}
  def resolve(%{device_uid: uid}, _opts) when is_binary(uid) and uid != "" do
    {:ok, uid}
  end

  def resolve(%{device_lookup: lookup}, opts) when is_map(lookup) do
    case Keyword.get(opts, :device_resolver) do
      resolver when is_function(resolver, 1) ->
        normalize_resolver_result(resolver.(lookup))

      _ ->
        resolve_via_dire(lookup, opts)
    end
  end

  def resolve(_ref, _opts), do: {:error, :ncm_config_device_not_found}

  defp normalize_resolver_result({:ok, uid}) when is_binary(uid) and uid != "", do: {:ok, uid}

  defp normalize_resolver_result({:error, reason})
       when reason in [:ncm_config_device_not_found, :ncm_config_device_ambiguous],
       do: {:error, reason}

  defp normalize_resolver_result({:error, _reason} = error), do: error
  defp normalize_resolver_result(_other), do: {:error, :ncm_config_device_not_found}

  defp resolve_via_dire(lookup, opts) do
    query_fn = Keyword.get(opts, :query_fn, &Repo.query/2)

    external_source =
      string_or_nil(Map.get(lookup, "external_source") || Map.get(lookup, :external_source))

    external_id =
      string_or_nil(Map.get(lookup, "external_device_id") || Map.get(lookup, :external_device_id))

    serial = string_or_nil(Map.get(lookup, "serial") || Map.get(lookup, :serial))

    management_ip =
      string_or_nil(Map.get(lookup, "management_ip") || Map.get(lookup, :management_ip))

    hostname = string_or_nil(Map.get(lookup, "hostname") || Map.get(lookup, :hostname))

    tiers = [
      fn -> lookup_external_id(external_source, external_id, query_fn) end,
      fn -> lookup_serial(serial, query_fn) end,
      fn -> lookup_management_ip(management_ip, query_fn) end,
      fn -> lookup_hostname(hostname, query_fn) end
    ]

    tiers
    |> Enum.reduce_while({:ok, MapSet.new()}, fn fun, {:ok, candidates} ->
      case fun.() do
        {:ok, uids} ->
          merged = Enum.reduce(uids, candidates, &MapSet.put(&2, &1))

          if MapSet.size(merged) > 1 do
            {:halt, {:error, :ncm_config_device_ambiguous}}
          else
            {:cont, {:ok, merged}}
          end

        {:error, _reason} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, candidates} ->
        case MapSet.to_list(candidates) do
          [uid] -> {:ok, uid}
          [] -> {:error, :ncm_config_device_not_found}
          [_ | _] -> {:error, :ncm_config_device_ambiguous}
        end

      {:error, _reason} = err ->
        err
    end
  end

  defp lookup_external_id(_source, nil, _query_fn), do: {:ok, []}

  defp lookup_external_id(nil, external_id, query_fn) do
    sql = """
    SELECT DISTINCT d.uid
    FROM platform.device_identifiers di
    INNER JOIN platform.ocsf_devices d ON d.uid = di.device_id
    WHERE di.identifier_type = ANY($1)
      AND di.identifier_value = $2
      AND d.deleted_at IS NULL
    LIMIT 2
    """

    collect_uids(query_fn.(sql, [@external_id_types, external_id]))
  end

  defp lookup_external_id(external_source, external_id, query_fn) do
    sql = """
    SELECT DISTINCT d.uid
    FROM platform.device_identifiers di
    INNER JOIN platform.ocsf_devices d ON d.uid = di.device_id
    WHERE di.identifier_type = ANY($1)
      AND di.identifier_value = $2
      AND di.source = $3
      AND d.deleted_at IS NULL
    LIMIT 2
    """

    collect_uids(query_fn.(sql, [@external_id_types, external_id, external_source]))
  end

  defp lookup_serial(nil, _query_fn), do: {:ok, []}

  defp lookup_serial(serial, query_fn) do
    sql = """
    SELECT DISTINCT d.uid
    FROM platform.device_identifiers di
    INNER JOIN platform.ocsf_devices d ON d.uid = di.device_id
    WHERE di.identifier_type = 'hardware_serial'
      AND di.identifier_value = $1
      AND d.deleted_at IS NULL
    LIMIT 2
    """

    collect_uids(query_fn.(sql, [serial]))
  end

  defp lookup_management_ip(nil, _query_fn), do: {:ok, []}

  defp lookup_management_ip(ip, query_fn) do
    sql = """
    SELECT DISTINCT uid
    FROM platform.ocsf_devices
    WHERE ip = $1
      AND deleted_at IS NULL
    LIMIT 2
    """

    collect_uids(query_fn.(sql, [ip]))
  end

  defp lookup_hostname(nil, _query_fn), do: {:ok, []}

  defp lookup_hostname(hostname, query_fn) do
    sql = """
    SELECT DISTINCT uid
    FROM platform.ocsf_devices
    WHERE lower(hostname) = lower($1)
      AND deleted_at IS NULL
    LIMIT 2
    """

    collect_uids(query_fn.(sql, [hostname]))
  end

  defp collect_uids({:ok, %{rows: rows}}) when is_list(rows) do
    uids =
      rows
      |> Enum.flat_map(fn
        [uid] when is_binary(uid) and uid != "" -> [uid]
        _ -> []
      end)
      |> Enum.uniq()

    {:ok, uids}
  end

  defp collect_uids({:error, reason}), do: {:error, {:ncm_config_device_lookup_failed, reason}}

  defp string_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp string_or_nil(_value), do: nil
end
