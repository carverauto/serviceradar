defmodule ServiceRadarWebNGWeb.DeviceLive.SnmpTrapData do
  @moduledoc """
  Shared helpers for separating SNMP traps from generic device logs and loading
  translated SNMP traps for the Device Details `SNMP Traps` tab.
  """

  alias ServiceRadar.Analytics.StarRocks.LogEventConsumers
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo
  alias ServiceRadar.SNMP.MibTranslator
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData

  require Logger

  @snmp_services ~w(snmp snmp-trap trapd)
  @max_srql_list_values 200

  @doc "Returns true when a log row represents an SNMP trap."
  @spec snmp_trap_row?(term()) :: boolean()
  def snmp_trap_row?(%{} = log) do
    service = log |> Map.get("service_name") |> normalize_token()
    source = log |> Map.get("source") |> normalize_token()

    service in @snmp_services or source in @snmp_services or has_snmp_attributes?(log)
  end

  def snmp_trap_row?(_), do: false

  @doc "Splits a log list into `{snmp_traps, non_snmp_logs}` preserving order."
  @spec partition_logs([map()]) :: {[map()], [map()]}
  def partition_logs(logs) when is_list(logs) do
    Enum.split_with(logs, &snmp_trap_row?/1)
  end

  @doc "Removes SNMP trap rows from a generic device logs list."
  @spec reject_snmp_traps([map()]) :: [map()]
  def reject_snmp_traps(logs) when is_list(logs) do
    Enum.reject(logs, &snmp_trap_row?/1)
  end

  @doc "Builds the SRQL query linking a device's SNMP Traps tab to Observability -> SNMP."
  @spec observability_snmp_query(String.t(), String.t() | nil) :: String.t()
  def observability_snmp_query(device_uid, device_ip \\ nil) do
    case normalized_ip(device_ip) do
      ip when is_binary(ip) ->
        "in:logs source:snmp source_ip:\"#{QueryData.escape_value(ip)}\" time:last_24h sort:timestamp:desc"

      nil ->
        "in:logs source:snmp device_id:\"#{QueryData.escape_value(device_uid)}\" time:last_24h sort:timestamp:desc"
    end
  end

  @doc "Builds deduplicated SRQL queries for SNMP traps matching a device UID or confirmed IPs."
  @spec snmp_trap_queries(String.t(), [term()]) :: [String.t()]
  def snmp_trap_queries(device_uid, identities \\ []) do
    ip_queries =
      identities
      |> normalize_identities()
      |> Enum.filter(&ip_identity?/1)
      |> Enum.map(fn ip ->
        "in:logs source:snmp source_ip:\"#{QueryData.escape_value(ip)}\" time:last_24h sort:timestamp:desc"
      end)

    Enum.uniq([observability_snmp_query(device_uid, nil) | ip_queries])
  end

  @doc "Loads and MIB-translates SNMP traps for a device."
  @spec load_snmp_traps(module(), String.t(), term(), String.t() | nil, pos_integer(), [term()]) ::
          {[map()], map(), String.t() | nil}
  def load_snmp_traps(srql_module, device_uid, scope, cursor, limit, identities \\ []) do
    opts = %{scope: scope, limit: limit, cursor: cursor}

    {results, pagination, error} =
      device_uid
      |> snmp_trap_queries(identities)
      |> Enum.reduce({[], %{}, nil}, fn query, {acc, page, err} ->
        case query_page(srql_module, query, opts) do
          {:ok, rows, next_page} ->
            {acc ++ rows, merge_pagination(page, next_page), err}

          {:error, reason} ->
            {acc, page, err || reason}
        end
      end)

    traps =
      results
      |> dedupe_rows()
      |> MibTranslator.translate_logs()

    {traps, pagination, error}
  end

  @doc "Lightweight presence probe for showing the `SNMP Traps` tab."
  @spec has_snmp_traps?(module(), String.t(), term(), [term()]) :: boolean()
  def has_snmp_traps?(srql_module, device_uid, scope, identities \\ []) do
    case cheap_snmp_trap_presence(device_uid, identities) do
      {:ok, present} -> present
      :error -> srql_has_snmp_traps?(srql_module, device_uid, scope, identities)
    end
  end

  defp cheap_snmp_trap_presence(device_uid, identities) when is_binary(device_uid) and device_uid != "" do
    case Readers.backend(:logs) do
      :starrocks ->
        with {:ok, {db_ips, hostnames}} <- device_log_identities(device_uid) do
          extra_ips = identities |> normalize_identities() |> Enum.filter(&ip_identity?/1)
          ips = Enum.uniq(db_ips ++ extra_ips)

          case LogEventConsumers.snmp_traps_present?(ips, hostnames, snmp_trap_probe_since()) do
            {:ok, present} when is_boolean(present) -> {:ok, present}
            {:error, _reason} -> :error
          end
        end

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  defp cheap_snmp_trap_presence(_device_uid, _identities), do: {:ok, false}

  defp device_log_identities(device_uid) do
    case Repo.query(
           """
           SELECT 'ip' AS kind, d.ip AS val
           FROM platform.ocsf_devices d
           WHERE (d.uid = $1 OR d.uid_alt = $1) AND d.ip IS NOT NULL AND d.ip <> ''
           UNION
           SELECT 'ip', di.identifier_value
           FROM platform.device_identifiers di
           WHERE di.device_id = $1
             AND di.identifier_type = 'ip'
             AND di.identifier_value IS NOT NULL
             AND di.identifier_value <> ''
           UNION
           SELECT 'ip', unnest(di_if.ip_addresses)
           FROM platform.discovered_interfaces di_if
           WHERE di_if.device_id = $1
           UNION
           SELECT 'ip', di_if.device_ip
           FROM platform.discovered_interfaces di_if
           WHERE di_if.device_id = $1
             AND di_if.device_ip IS NOT NULL
             AND di_if.device_ip <> ''
           UNION
           SELECT 'hostname', d.hostname
           FROM platform.ocsf_devices d
           WHERE (d.uid = $1 OR d.uid_alt = $1) AND d.hostname IS NOT NULL AND d.hostname <> ''
           UNION
           SELECT 'hostname', di.identifier_value
           FROM platform.device_identifiers di
           WHERE di.device_id = $1
             AND di.identifier_type = 'hostname'
             AND di.identifier_value IS NOT NULL
             AND di.identifier_value <> ''
           """,
           [device_uid]
         ) do
      {:ok, %{rows: rows}} ->
        {ips, hostnames} =
          Enum.reduce(rows, {[], []}, fn
            ["ip", value], {ip_acc, host_acc} when is_binary(value) -> {[value | ip_acc], host_acc}
            ["hostname", value], {ip_acc, host_acc} when is_binary(value) -> {ip_acc, [value | host_acc]}
            _other, acc -> acc
          end)

        {:ok, {Enum.uniq(ips), Enum.uniq(hostnames)}}

      {:error, _reason} ->
        :error
    end
  end

  defp snmp_trap_probe_since, do: DateTime.shift(DateTime.utc_now(), day: -1)

  defp srql_has_snmp_traps?(srql_module, device_uid, scope, identities) do
    opts = %{scope: scope, limit: 1}

    device_uid
    |> snmp_trap_probe_queries(identities)
    |> Enum.any?(fn query ->
      case query_page(srql_module, query, opts) do
        {:ok, [_ | _], _pagination} -> true
        _ -> false
      end
    end)
  rescue
    _ -> false
  end

  defp snmp_trap_probe_queries(device_uid, identities) do
    ip_queries =
      identities
      |> normalize_identities()
      |> Enum.filter(&ip_identity?/1)
      |> Enum.chunk_every(@max_srql_list_values)
      |> Enum.map(fn
        [ip] ->
          ~s(in:logs source:snmp source_ip:"#{QueryData.escape_value(ip)}" time:last_24h limit:1)

        ips ->
          list = Enum.map_join(ips, ",", fn ip -> ~s("#{QueryData.escape_value(ip)}") end)
          "in:logs source:snmp source_ip:(#{list}) time:last_24h limit:1"
      end)

    device_query =
      ~s(in:logs source:snmp device_id:"#{QueryData.escape_value(device_uid)}" time:last_24h limit:1)

    Enum.uniq(ip_queries ++ [device_query])
  end

  @doc "Normalizes device IP/hostname/name identities for SRQL log/trap lookups."
  @spec device_identities(String.t() | nil, map() | nil) :: [String.t()]
  def device_identities(device_ip, device_row) do
    normalize_identities([
      device_ip,
      row_value(device_row, "ip"),
      row_value(device_row, "hostname"),
      row_value(device_row, "name")
    ])
  end

  defp query_page(srql_module, query, opts) do
    case srql_module.query(query, opts) do
      {:ok, %{"results" => results, "pagination" => pagination}} when is_list(results) ->
        {:ok, Enum.filter(results, &is_map/1), pagination || %{}}

      {:ok, %{"results" => results}} when is_list(results) ->
        {:ok, Enum.filter(results, &is_map/1), %{}}

      {:ok, %{"error" => error}} when is_binary(error) ->
        {:error, error}

      {:ok, other} ->
        Logger.warning("Unexpected SRQL SNMP traps response: #{inspect(other)}")
        {:error, "Failed to load SNMP traps"}

      {:error, reason} ->
        Logger.warning("Failed to load device SNMP traps: #{inspect(reason)}")
        {:error, "Failed to load SNMP traps"}
    end
  end

  defp merge_pagination(%{} = left, %{} = right) when map_size(left) == 0, do: right
  defp merge_pagination(left, _right), do: left

  defp dedupe_rows(rows) do
    {deduped, _seen} =
      Enum.reduce(rows, {[], MapSet.new()}, fn row, {acc, seen} ->
        key =
          Map.get(row, "id") || Map.get(row, :id) ||
            {Map.get(row, "timestamp"), Map.get(row, "body"), Map.get(row, "source_ip")}

        if MapSet.member?(seen, key) do
          {acc, seen}
        else
          {acc ++ [row], MapSet.put(seen, key)}
        end
      end)

    deduped
  end

  defp has_snmp_attributes?(log) do
    case Map.get(log, "attributes") || Map.get(log, :attributes) do
      %{} = attrs ->
        is_map(Map.get(attrs, "snmp")) or is_map(Map.get(attrs, :snmp))

      json when is_binary(json) ->
        case Jason.decode(json) do
          {:ok, %{} = attrs} -> is_map(Map.get(attrs, "snmp"))
          _ -> false
        end

      _ ->
        false
    end
  end

  defp normalize_identities(values) when is_list(values) do
    values
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp normalized_ip(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed != "" and ip_identity?(trimmed), do: trimmed
  end

  defp normalized_ip(_), do: nil

  defp ip_identity?(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp normalize_token(nil), do: ""
  defp normalize_token(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_token(value), do: value |> to_string() |> normalize_token()

  defp row_value(row, "ip") when is_map(row), do: Map.get(row, "ip") || Map.get(row, :ip)

  defp row_value(row, "hostname") when is_map(row), do: Map.get(row, "hostname") || Map.get(row, :hostname)

  defp row_value(row, "name") when is_map(row), do: Map.get(row, "name") || Map.get(row, :name)
  defp row_value(_row, _key), do: nil
end
