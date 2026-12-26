defmodule ServiceRadarWebNG.Inventory.EndpointInventoryRunner do
  @moduledoc """
  Shared orchestration for on-demand endpoint-inventory cache queries and scans.

  Used by both `ServiceRadarWebNGWeb.Api.EndpointInventoryCommandController`
  and `ServiceRadarWebNGWeb.DeviceLive.SoftwareRuntime` so RBAC checks, payload
  validation, device-to-agent resolution, and `AgentCommandBus` dispatch share
  one path.
  """

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.EndpointInventoryScan

  @ask_permission "endpoint_inventory.query"
  @scan_permission "endpoint_inventory.force_fresh_scan"
  @default_limit 20
  @max_limit 100
  @max_asked_hosts 128
  @default_timeout_ms 5_000
  @min_timeout_ms 1_000
  @max_timeout_ms 15_000
  @ask_ttl_seconds 30
  @scan_ttl_seconds 120
  @default_sources ["os_packages"]
  @max_sources 16
  @uid_pattern ~r/^[A-Za-z0-9][A-Za-z0-9:._-]*$/

  @doc "Dispatches a device-scoped `endpoint_inventory.cache_query` command."
  @spec query_device(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_device(scope, device_uid, params, opts \\ []) when is_map(params) do
    source = Keyword.get(opts, :source, "api")

    with {:ok, actor} <- authorize(scope, @ask_permission),
         {:ok, uid} <- validate_uid(device_uid),
         {:ok, target} <- resolve_device_agent(scope, uid),
         {:ok, mode} <- parse_mode(params["mode"], "detail"),
         {:ok, query} <- package_query(params, mode, source),
         {:ok, command_id} <-
           command_bus().dispatch_endpoint_inventory_cache_query(
             target.agent_id,
             query,
             command_opts(actor, uid, target.partition_id, @ask_ttl_seconds, source)
           ) do
      {:ok,
       %{
         command_id: to_string(command_id),
         command_type: "endpoint_inventory.cache_query",
         device_uid: uid,
         agent_id: target.agent_id,
         partition_id: target.partition_id,
         mode: mode
       }}
    end
  end

  @doc "Dispatches a cohort-wide `endpoint_inventory.cohort_cache_query` and awaits bounded replies."
  @spec query_cohort(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_cohort(scope, params, opts \\ []) when is_map(params) do
    source = Keyword.get(opts, :source, "api")

    with {:ok, actor} <- authorize(scope, @ask_permission),
         {:ok, query} <- package_query(params, "count", source),
         {:ok, agent_ids} <- asked_agents(params),
         {:ok, partition_id} <- parse_partition_id(params["partition_id"]),
         {:ok, timeout_ms} <- parse_timeout_ms(params["timeout_ms"]) do
      bus_opts =
        actor
        |> command_opts(nil, partition_id, @ask_ttl_seconds, source)
        |> Keyword.update!(:context, &Map.delete(&1, :device_uid))
        |> Keyword.merge(
          partition_id: partition_id,
          agent_ids: agent_ids,
          cohort_cap: @max_asked_hosts,
          timeout_ms: timeout_ms
        )

      case command_bus().dispatch_endpoint_inventory_cohort_cache_query(query, bus_opts) do
        {:ok, answer} -> {:ok, answer}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Dispatches a device-scoped `endpoint_inventory.force_fresh_scan` command."
  @spec force_fresh_scan(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def force_fresh_scan(scope, device_uid, params \\ %{}, opts \\ []) when is_map(params) do
    source = Keyword.get(opts, :source, "api")

    with {:ok, actor} <- authorize(scope, @scan_permission),
         {:ok, uid} <- validate_uid(device_uid),
         {:ok, target} <- resolve_device_agent(scope, uid),
         {:ok, sources} <- parse_sources(params["sources"]),
         payload = %{sources: sources, query: nil, metadata: command_metadata(source)},
         {:ok, command_id} <-
           command_bus().dispatch_endpoint_inventory_force_fresh_scan(
             target.agent_id,
             payload,
             command_opts(actor, uid, target.partition_id, @scan_ttl_seconds, source)
           ) do
      {:ok,
       %{
         command_id: to_string(command_id),
         command_type: "endpoint_inventory.force_fresh_scan",
         device_uid: uid,
         agent_id: target.agent_id,
         partition_id: target.partition_id,
         sources: sources
       }}
    end
  end

  @doc "Builds a validated package query payload for `endpoint_inventory.*_cache_query`."
  @spec package_query(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def package_query(params, mode, source \\ "api") when is_map(params) do
    with {:ok, name} <- package_name(params["name"]),
         {:ok, version} <- optional_filter(params["version"]),
         {:ok, package_manager} <- optional_filter(params["source"]),
         {:ok, limit} <- parse_limit(params["limit"]) do
      predicate =
        [name: name, version: version, package_manager: package_manager]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      {:ok, %{mode: mode, predicate: predicate, limit: limit, metadata: command_metadata(source)}}
    end
  end

  @doc """
  Parses target agent selection (`:all` or a non-empty list of agent IDs).

  `hosts` may be omitted, `"all"`/`"connected"` (every connected agent), or
  `"selected"` (requires `agent_ids`). `agent_ids` is an array of non-blank
  strings and may only accompany an omitted or `"selected"` `hosts`.
  """
  @spec asked_agents(map()) :: {:ok, :all | [String.t()]} | {:error, :missing_agent_ids | :invalid_hosts}
  def asked_agents(params) when is_map(params) do
    with {:ok, agent_ids} <- parse_agent_ids(params["agent_ids"]) do
      case {params["hosts"], agent_ids} do
        {hosts, nil} when hosts in [nil, "all", "connected"] -> {:ok, :all}
        {"selected", nil} -> {:error, :missing_agent_ids}
        {hosts, ids} when hosts in [nil, "selected"] -> {:ok, ids}
        _ -> {:error, :invalid_hosts}
      end
    end
  end

  defp parse_agent_ids(nil), do: {:ok, nil}

  defp parse_agent_ids(ids) when is_list(ids) and ids != [] do
    if Enum.all?(ids, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok, ids |> Enum.map(&String.trim/1) |> Enum.uniq()}
    else
      {:error, :missing_agent_ids}
    end
  end

  defp parse_agent_ids(_ids), do: {:error, :missing_agent_ids}

  defp package_name(name) when is_binary(name) do
    case text(name) do
      nil -> {:error, :missing_package_name}
      trimmed -> {:ok, trimmed}
    end
  end

  defp package_name(nil), do: {:error, :missing_package_name}
  defp package_name(_name), do: {:error, :invalid_package_filter}

  defp optional_filter(nil), do: {:ok, nil}

  defp optional_filter(value) when is_binary(value) do
    case text(value) do
      nil -> {:error, :invalid_package_filter}
      trimmed -> {:ok, trimmed}
    end
  end

  defp optional_filter(_value), do: {:error, :invalid_package_filter}

  defp authorize(scope, permission) do
    case CurrentUserAuthority.authorize(scope, [permission]) do
      {:ok, %{user: user}} -> {:ok, user}
      {:error, _reason} -> {:error, :forbidden}
    end
  end

  defp resolve_device_agent(scope, uid) do
    case Device.get_by_uid(uid, false, scope: scope) do
      {:ok, device} ->
        scan_agent_id = current_scan_agent_id(scope, uid)
        agent_id = text(scan_agent_id) || text(Map.get(device, :agent_id))
        partition_id = text(Map.get(device, :partition)) || "default"

        if is_nil(agent_id) do
          {:error, :no_agent_for_device}
        else
          {:ok, %{device: device, agent_id: agent_id, partition_id: partition_id}}
        end

      {:error, %Ash.Error.Forbidden{}} ->
        {:error, :not_found}

      {:error, _reason} ->
        {:error, :not_found}
    end
  end

  defp current_scan_agent_id(scope, uid) do
    EndpointInventoryScan
    |> Ash.Query.for_read(:current_by_device, %{device_uid: uid}, scope: scope)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, [scan | _]} -> Map.get(scan, :agent_id)
      {:ok, %Ash.Page.Keyset{results: [scan | _]}} -> Map.get(scan, :agent_id)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp validate_uid(uid) when is_binary(uid) do
    trimmed = String.trim(uid)

    if trimmed != "" and String.length(trimmed) <= 200 and Regex.match?(@uid_pattern, trimmed) do
      {:ok, trimmed}
    else
      {:error, :invalid_uid}
    end
  end

  defp validate_uid(_), do: {:error, :invalid_uid}

  defp parse_mode(nil, default), do: {:ok, default}
  defp parse_mode("", default), do: {:ok, default}

  defp parse_mode(mode, _default) when is_binary(mode) do
    case mode |> String.trim() |> String.downcase() do
      m when m in ["detail", "count"] -> {:ok, m}
      _ -> {:error, :invalid_mode}
    end
  end

  defp parse_mode(_, _), do: {:error, :invalid_mode}

  defp parse_limit(nil), do: {:ok, @default_limit}
  defp parse_limit(""), do: {:ok, @default_limit}
  defp parse_limit(n) when is_integer(n) and n > 0, do: {:ok, min(n, @max_limit)}

  defp parse_limit(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, ""} when n > 0 -> {:ok, min(n, @max_limit)}
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_limit(_), do: {:error, :invalid_limit}

  defp parse_partition_id(nil), do: {:ok, "default"}
  defp parse_partition_id(""), do: {:ok, "default"}
  defp parse_partition_id(val) when is_binary(val), do: {:ok, text(val) || "default"}
  defp parse_partition_id(_), do: {:error, :invalid_partition_id}

  defp parse_timeout_ms(nil), do: {:ok, @default_timeout_ms}

  defp parse_timeout_ms(ms) when is_integer(ms) and ms > 0 do
    {:ok, ms |> max(@min_timeout_ms) |> min(@max_timeout_ms)}
  end

  defp parse_timeout_ms(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {ms, ""} when ms > 0 -> parse_timeout_ms(ms)
      _ -> {:error, :invalid_timeout_ms}
    end
  end

  defp parse_timeout_ms(_), do: {:error, :invalid_timeout_ms}

  defp parse_sources(nil), do: {:ok, @default_sources}

  defp parse_sources(sources) when is_list(sources) and sources != [] do
    cleaned = if Enum.all?(sources, &is_binary/1), do: sources |> Enum.map(&String.trim/1) |> Enum.uniq(), else: [""]

    if "" in cleaned or length(cleaned) > @max_sources do
      {:error, :invalid_sources}
    else
      {:ok, cleaned}
    end
  end

  defp parse_sources(_), do: {:error, :invalid_sources}

  defp command_opts(actor, device_uid, partition_id, ttl_seconds, source) do
    context =
      then(%{partition_id: partition_id, source: source}, fn ctx ->
        if device_uid, do: Map.put(ctx, :device_uid, device_uid), else: ctx
      end)

    [
      actor: actor,
      context: context,
      ttl_seconds: ttl_seconds
    ]
  end

  defp command_metadata(source), do: %{"source" => source, "ui" => "endpoint_inventory"}

  defp command_bus do
    Application.get_env(:serviceradar_web_ng, :endpoint_inventory_command_bus, AgentCommandBus)
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_), do: nil
end
