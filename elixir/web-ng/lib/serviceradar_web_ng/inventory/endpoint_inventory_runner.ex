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
  @max_sources 16
  @uid_pattern ~r/^[A-Za-z0-9][A-Za-z0-9:._-]*$/
  @device_query_keys ~w(name version source mode limit)
  @cohort_query_keys ~w(name version source hosts agent_ids partition_id timeout_ms)
  @scan_keys ~w(sources)

  @doc "Dispatches a device-scoped `endpoint_inventory.cache_query` command."
  @spec query_device(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def query_device(scope, device_uid, params, opts \\ []) when is_map(params) do
    source = Keyword.get(opts, :source, "api")

    with {:ok, refreshed_scope, actor} <- authorize(scope, @ask_permission),
         :ok <- reject_unknown_keys(params, @device_query_keys),
         {:ok, uid} <- validate_uid(device_uid),
         {:ok, target} <- resolve_device_agent(refreshed_scope, uid),
         {:ok, mode} <- parse_mode(Map.get(params, "mode", :absent)),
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

    with {:ok, _refreshed_scope, actor} <- authorize(scope, @ask_permission),
         :ok <- reject_unknown_keys(params, @cohort_query_keys),
         {:ok, query} <- package_query(params, "count", source),
         {:ok, agent_ids} <- asked_agents(params),
         {:ok, partition_id} <- parse_partition_id(Map.get(params, "partition_id", :absent)),
         {:ok, timeout_ms} <- parse_timeout_ms(Map.get(params, "timeout_ms", :absent)) do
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

    with {:ok, refreshed_scope, actor} <- authorize(scope, @scan_permission),
         :ok <- reject_unknown_keys(params, @scan_keys),
         {:ok, uid} <- validate_uid(device_uid),
         {:ok, target} <- resolve_device_agent(refreshed_scope, uid),
         {:ok, sources} <- parse_sources(Map.get(params, "sources", :absent)),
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

  @doc """
  Builds a validated package query payload for `endpoint_inventory.*_cache_query`.

  `limit` applies only to `detail` mode and is rejected in any other mode.
  """
  @spec package_query(map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def package_query(params, mode, source \\ "api") when is_map(params) do
    with {:ok, name} <- package_name(Map.get(params, "name", :absent)),
         {:ok, version} <- optional_filter(Map.get(params, "version", :absent)),
         {:ok, package_manager} <- optional_filter(Map.get(params, "source", :absent)),
         {:ok, limit} <- parse_limit(mode, Map.get(params, "limit", :absent)) do
      predicate =
        [name: name, version: version, package_manager: package_manager]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      {:ok, %{mode: mode, predicate: predicate, limit: limit, metadata: command_metadata(source)}}
    end
  end

  defp reject_unknown_keys(params, allowed) do
    case params |> Map.keys() |> Enum.reject(&(&1 in allowed)) do
      [] -> :ok
      unknown -> {:error, {:unknown_fields, Enum.sort(unknown)}}
    end
  end

  @doc """
  Parses target agent selection (`:all` or a non-empty list of agent IDs).

  `hosts` may be omitted or `"all"` (every connected agent), or
  `"selected"` (requires `agent_ids`). `agent_ids` is an array of non-blank
  strings and may only accompany an omitted or `"selected"` `hosts`. An
  explicit `null` is rejected rather than treated as omission.
  """
  @spec asked_agents(map()) :: {:ok, :all | [String.t()]} | {:error, :missing_agent_ids | :invalid_hosts}
  def asked_agents(params) when is_map(params) do
    with {:ok, agent_ids} <- parse_agent_ids(Map.get(params, "agent_ids", :absent)) do
      case {Map.get(params, "hosts", :absent), agent_ids} do
        {hosts, :absent} when hosts in [:absent, "all"] -> {:ok, :all}
        {"selected", :absent} -> {:error, :missing_agent_ids}
        {hosts, ids} when hosts in [:absent, "selected"] and is_list(ids) -> {:ok, ids}
        _ -> {:error, :invalid_hosts}
      end
    end
  end

  defp parse_agent_ids(:absent), do: {:ok, :absent}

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

  defp package_name(value) when value in [:absent, nil], do: {:error, :missing_package_name}
  defp package_name(_name), do: {:error, :invalid_package_filter}

  defp optional_filter(:absent), do: {:ok, nil}

  defp optional_filter(value) when is_binary(value) do
    case text(value) do
      nil -> {:error, :invalid_package_filter}
      trimmed -> {:ok, trimmed}
    end
  end

  defp optional_filter(_value), do: {:error, :invalid_package_filter}

  defp authorize(scope, permission) do
    case CurrentUserAuthority.authorize(scope, [permission]) do
      {:ok, %{user: user, permissions: permissions}} ->
        {:ok, refresh_scope(scope, user, permissions), user}

      {:error, _reason} ->
        {:error, :forbidden}
    end
  end

  defp refresh_scope(scope, user, permissions) when is_map(scope) do
    scope
    |> Map.put(:user, user)
    |> Map.put(:permissions, permissions)
  end

  defp resolve_device_agent(scope, uid) do
    with {:ok, device} <- fetch_device(scope, uid),
         {:ok, scan_agent_id} <- current_scan_agent_id(scope, uid) do
      agent_id = text(scan_agent_id) || text(Map.get(device, :agent_id))
      partition_id = text(Map.get(device, :partition)) || "default"

      if is_nil(agent_id) do
        {:error, :no_agent_for_device}
      else
        {:ok, %{device: device, agent_id: agent_id, partition_id: partition_id}}
      end
    end
  end

  defp fetch_device(scope, uid) do
    case Device.get_by_uid(uid, false, scope: scope, not_found_error?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, device} -> {:ok, device}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :not_found}
      {:error, reason} -> {:error, {:inventory_lookup_failed, reason}}
    end
  end

  defp current_scan_agent_id(scope, uid) do
    EndpointInventoryScan
    |> Ash.Query.for_read(:current_by_device, %{device_uid: uid}, scope: scope)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, [scan | _]} -> {:ok, Map.get(scan, :agent_id)}
      {:ok, []} -> {:ok, nil}
      {:error, reason} -> {:error, {:inventory_lookup_failed, reason}}
    end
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

  defp parse_mode(:absent), do: {:ok, "detail"}
  defp parse_mode(mode) when mode in ["detail", "count"], do: {:ok, mode}
  defp parse_mode(_), do: {:error, :invalid_mode}

  defp parse_limit("detail", :absent), do: {:ok, @default_limit}
  defp parse_limit("detail", n) when is_integer(n) and n >= 1 and n <= @max_limit, do: {:ok, n}
  defp parse_limit(_mode, :absent), do: {:ok, nil}
  defp parse_limit(_mode, _), do: {:error, :invalid_limit}

  defp parse_partition_id(:absent), do: {:ok, "default"}

  defp parse_partition_id(val) when is_binary(val) do
    case text(val) do
      nil -> {:error, :invalid_partition_id}
      trimmed -> {:ok, trimmed}
    end
  end

  defp parse_partition_id(_), do: {:error, :invalid_partition_id}

  defp parse_timeout_ms(:absent), do: {:ok, @default_timeout_ms}

  defp parse_timeout_ms(ms) when is_integer(ms) and ms >= @min_timeout_ms and ms <= @max_timeout_ms, do: {:ok, ms}

  defp parse_timeout_ms(_), do: {:error, :invalid_timeout_ms}

  defp parse_sources(:absent), do: {:ok, []}

  defp parse_sources(sources) when is_list(sources) and sources != [] and length(sources) <= @max_sources do
    if Enum.all?(sources, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok, sources |> Enum.map(&String.trim/1) |> Enum.uniq()}
    else
      {:error, :invalid_sources}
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
