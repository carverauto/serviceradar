defmodule ServiceRadar.NetworkConfig.PluginIngestor.DeviceLookup do
  @moduledoc """
  Deterministic, fail-closed DIRE correlation for `serviceradar.ncm_config_batch.v1`
  entries that omit `device_uid` and supply `device_lookup`.

  Resolution evaluates strong-to-weak identifiers in priority order:

    1. `external_device_id` (optionally scoped by `external_source`)
    2. `serial` (`hardware_serial`)
    3. `management_ip`
    4. `hostname` (case-insensitive)

  Any tier matching more than one distinct active device fails closed with
  `{:error, :ncm_config_device_ambiguous}`. If no supplied field matches an
  active device, resolution fails closed with `{:error, :ncm_config_device_not_found}`.
  """

  alias ServiceRadar.Repo

  @external_id_types ["integration_id", "armis_device_id", "netbox_device_id"]

  @doc """
  Resolves a canonical `device_uid` from either an explicit `device_uid` or a
  `device_lookup` map. Accepts an injectable `:device_resolver` option for tests.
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
        resolve_via_dire(lookup)
    end
  end

  def resolve(_ref, _opts), do: {:error, :ncm_config_device_not_found}

  defp normalize_resolver_result({:ok, uid}) when is_binary(uid) and uid != "", do: {:ok, uid}

  defp normalize_resolver_result({:error, reason})
       when reason in [:ncm_config_device_not_found, :ncm_config_device_ambiguous],
       do: {:error, reason}

  defp normalize_resolver_result({:error, _reason} = error), do: error
  defp normalize_resolver_result(_other), do: {:error, :ncm_config_device_not_found}

  defp resolve_via_dire(lookup) do
    external_source =
      string_or_nil(Map.get(lookup, "external_source") || Map.get(lookup, :external_source))

    external_id =
      string_or_nil(Map.get(lookup, "external_device_id") || Map.get(lookup, :external_device_id))

    serial = string_or_nil(Map.get(lookup, "serial") || Map.get(lookup, :serial))

    management_ip =
      string_or_nil(Map.get(lookup, "management_ip") || Map.get(lookup, :management_ip))

    hostname = string_or_nil(Map.get(lookup, "hostname") || Map.get(lookup, :hostname))

    tiers = [
      fn -> lookup_external_id(external_source, external_id) end,
      fn -> lookup_serial(serial) end,
      fn -> lookup_management_ip(management_ip) end,
      fn -> lookup_hostname(hostname) end
    ]

    Enum.reduce_while(tiers, {:error, :ncm_config_device_not_found}, fn fun, acc ->
      case fun.() do
        {:ok, uid} -> {:halt, {:ok, uid}}
        {:error, :ncm_config_device_ambiguous} = err -> {:halt, err}
        {:error, :ncm_config_device_not_found} -> {:cont, acc}
        {:error, _reason} = err -> {:halt, err}
      end
    end)
  end

  defp lookup_external_id(_source, nil), do: {:error, :ncm_config_device_not_found}

  defp lookup_external_id(nil, external_id) do
    sql = """
    SELECT DISTINCT d.uid
    FROM platform.device_identifiers di
    INNER JOIN platform.ocsf_devices d ON d.uid = di.device_id
    WHERE di.identifier_type = ANY($1)
      AND di.identifier_value = $2
      AND d.deleted_at IS NULL
    LIMIT 2
    """

    pick_unique(Repo.query(sql, [@external_id_types, external_id]))
  end

  defp lookup_external_id(external_source, external_id) do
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

    pick_unique(Repo.query(sql, [@external_id_types, external_id, external_source]))
  end

  defp lookup_serial(nil), do: {:error, :ncm_config_device_not_found}

  defp lookup_serial(serial) do
    sql = """
    SELECT DISTINCT d.uid
    FROM platform.device_identifiers di
    INNER JOIN platform.ocsf_devices d ON d.uid = di.device_id
    WHERE di.identifier_type = 'hardware_serial'
      AND di.identifier_value = $1
      AND d.deleted_at IS NULL
    LIMIT 2
    """

    pick_unique(Repo.query(sql, [serial]))
  end

  defp lookup_management_ip(nil), do: {:error, :ncm_config_device_not_found}

  defp lookup_management_ip(ip) do
    sql = """
    SELECT DISTINCT uid
    FROM platform.ocsf_devices
    WHERE ip = $1
      AND deleted_at IS NULL
    LIMIT 2
    """

    pick_unique(Repo.query(sql, [ip]))
  end

  defp lookup_hostname(nil), do: {:error, :ncm_config_device_not_found}

  defp lookup_hostname(hostname) do
    sql = """
    SELECT DISTINCT uid
    FROM platform.ocsf_devices
    WHERE lower(hostname) = lower($1)
      AND deleted_at IS NULL
    LIMIT 2
    """

    pick_unique(Repo.query(sql, [hostname]))
  end

  defp pick_unique({:ok, %{rows: [[uid]]}}) when is_binary(uid) and uid != "", do: {:ok, uid}
  defp pick_unique({:ok, %{rows: []}}), do: {:error, :ncm_config_device_not_found}
  defp pick_unique({:ok, %{rows: [_ | _]}}), do: {:error, :ncm_config_device_ambiguous}
  defp pick_unique({:error, reason}), do: {:error, {:ncm_config_device_lookup_failed, reason}}

  defp string_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp string_or_nil(_value), do: nil
end
