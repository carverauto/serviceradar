defmodule ServiceRadarWebNG.Diagnostics.MtrRunner do
  @moduledoc """
  Shared validation, SRQL target resolution, and `AgentCommandBus` dispatch
  for on-demand single and bulk MTR traces.
  """

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.CurrentUserAuthority
  alias ServiceRadar.Observability.MtrAutomationDispatcher
  alias ServiceRadarWebNG.SRQL.EntityAccess

  @run_permission "scans.execute"
  @protocols ~w(icmp udp tcp)
  @execution_profiles ~w(fast balanced deep)
  @default_concurrency 64
  @max_concurrency 256
  @default_selector_limit 100
  @max_selector_limit 500
  @max_hops_limit 64

  @spec protocols() :: [String.t()]
  def protocols, do: @protocols

  @spec execution_profiles() :: [String.t()]
  def execution_profiles, do: @execution_profiles

  @doc "Dispatches a single on-demand `mtr.run` trace."
  @spec run_single(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_single(scope, params, opts \\ []) when is_map(params) do
    strict? = Keyword.get(opts, :strict?, false)

    with {:ok, _refreshed_scope, actor} <- authorize(scope),
         {:ok, agent_id} <- validate_agent(params["agent_id"]),
         {:ok, target} <- validate_target(params["target"]),
         {:ok, protocol} <- parse_protocol(params["protocol"], strict?) do
      payload = %{"target" => target, "protocol" => protocol}

      case command_bus().dispatch(agent_id, "mtr.run", payload,
             required_capability: "mtr",
             actor: actor
           ) do
        {:ok, command_id} ->
          {:ok,
           %{
             command_id: to_string(command_id),
             command_type: "mtr.run",
             agent_id: agent_id,
             target: target,
             protocol: protocol
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Dispatches a bulk `mtr.bulk_run` job from manual targets or an SRQL target query."
  @spec run_bulk(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_bulk(scope, params, opts \\ []) when is_map(params) do
    strict? = Keyword.get(opts, :strict?, false)

    with {:ok, refreshed_scope, actor} <- authorize(scope),
         {:ok, agent_id} <- validate_agent(params["agent_id"]),
         {:ok, protocol} <- parse_protocol(params["protocol"], strict?),
         {:ok, execution_profile} <- parse_execution_profile(params["execution_profile"], strict?),
         {:ok, concurrency} <-
           parse_bounded_int(
             params["concurrency"],
             @default_concurrency,
             1,
             @max_concurrency,
             strict?,
             :invalid_concurrency
           ),
         {:ok, selector_limit} <-
           parse_bounded_int(
             params["selector_limit"],
             @default_selector_limit,
             1,
             @max_selector_limit,
             strict?,
             :invalid_selector_limit
           ),
         {:ok, tcp_port} <- parse_optional_tcp_port(params["tcp_port"], protocol, strict?),
         {:ok, max_hops} <- parse_optional_max_hops(params["max_hops"], strict?),
         :ok <- validate_target_selection(params, strict?),
         {:ok, targets} <- resolve_targets(params, selector_limit, refreshed_scope) do
      bus_opts =
        [
          protocol: protocol,
          execution_profile: execution_profile,
          concurrency: concurrency,
          target_query: target_query(params),
          selector_limit: selector_limit,
          actor: actor
        ]
        |> maybe_put_opt(:tcp_port, tcp_port)
        |> maybe_put_opt(:max_hops, max_hops)

      case command_bus().dispatch_bulk_mtr(agent_id, targets, bus_opts) do
        {:ok, command_id} ->
          {:ok,
           %{
             command_id: to_string(command_id),
             command_type: "mtr.bulk_run",
             agent_id: agent_id,
             protocol: protocol,
             execution_profile: execution_profile,
             concurrency: concurrency,
             selector_limit: selector_limit,
             target_count: length(targets)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Resolves bulk MTR targets from either manual `targets` or `target_query` (SRQL).
  """
  @spec resolve_targets(map(), pos_integer(), map()) :: {:ok, [String.t()]} | {:error, term()}
  def resolve_targets(params, selector_limit, scope) when is_map(params) and is_integer(selector_limit) do
    case target_query(params) do
      nil -> params |> manual_targets() |> wrap_manual_targets()
      query -> query |> with_entity() |> srql_targets(selector_limit, scope)
    end
  end

  @spec target_query(map()) :: String.t() | nil
  def target_query(params) when is_map(params) do
    case params["target_query"] do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  @spec normalize_protocol(term()) :: String.t()
  def normalize_protocol(value) do
    normalized = value |> to_string() |> String.trim() |> String.downcase()
    if normalized in @protocols, do: normalized, else: "icmp"
  rescue
    _ -> "icmp"
  end

  @spec normalize_execution_profile(term()) :: String.t()
  def normalize_execution_profile(value) do
    normalized = value |> to_string() |> String.trim() |> String.downcase()
    if normalized in @execution_profiles, do: normalized, else: "fast"
  rescue
    _ -> "fast"
  end

  defp authorize(scope) do
    case CurrentUserAuthority.authorize(scope, [@run_permission]) do
      {:ok, %{user: user} = refreshed_scope} -> {:ok, refreshed_scope, user}
      {:error, _reason} -> {:error, :permission_revoked}
    end
  end

  defp validate_agent(agent_id) when is_binary(agent_id) do
    case String.trim(agent_id) do
      "" -> {:error, :missing_agent}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_agent(_), do: {:error, :missing_agent}

  defp validate_target(target) when is_binary(target) do
    case String.trim(target) do
      "" -> {:error, :missing_target}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_target(_), do: {:error, :missing_target}

  defp parse_protocol(nil, _strict?), do: {:ok, "icmp"}
  defp parse_protocol("", _strict?), do: {:ok, "icmp"}

  defp parse_protocol(value, true) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @protocols, do: {:ok, normalized}, else: {:error, :invalid_protocol}
  end

  defp parse_protocol(_value, true), do: {:error, :invalid_protocol}
  defp parse_protocol(value, false), do: {:ok, normalize_protocol(value)}

  defp parse_execution_profile(nil, _strict?), do: {:ok, "fast"}
  defp parse_execution_profile("", _strict?), do: {:ok, "fast"}

  defp parse_execution_profile(value, true) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @execution_profiles, do: {:ok, normalized}, else: {:error, :invalid_execution_profile}
  end

  defp parse_execution_profile(_value, true), do: {:error, :invalid_execution_profile}
  defp parse_execution_profile(value, false), do: {:ok, normalize_execution_profile(value)}

  defp parse_bounded_int(nil, default, _min, _max, _strict?, _err), do: {:ok, default}
  defp parse_bounded_int("", default, _min, _max, _strict?, _err), do: {:ok, default}

  defp parse_bounded_int(value, _default, min_val, max_val, strict?, err) when is_integer(value) do
    cond do
      value >= min_val and value <= max_val -> {:ok, value}
      strict? -> {:error, err}
      true -> {:ok, min(max(value, min_val), max_val)}
    end
  end

  defp parse_bounded_int(value, default, min_val, max_val, strict?, err) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parse_bounded_int(parsed, default, min_val, max_val, strict?, err)
      _ -> if strict?, do: {:error, err}, else: {:ok, default}
    end
  end

  defp parse_bounded_int(_value, default, _min, _max, strict?, err) do
    if strict?, do: {:error, err}, else: {:ok, default}
  end

  defp parse_optional_tcp_port(nil, _protocol, _strict?), do: {:ok, nil}
  defp parse_optional_tcp_port("", _protocol, _strict?), do: {:ok, nil}

  defp parse_optional_tcp_port(port, "tcp", strict?) do
    parse_bounded_int(port, nil, 1, 65_535, strict?, :invalid_tcp_port)
  end

  defp parse_optional_tcp_port(port, _protocol, true) do
    with {:ok, _valid_port} <- parse_bounded_int(port, nil, 1, 65_535, true, :invalid_tcp_port) do
      {:ok, nil}
    end
  end

  defp parse_optional_tcp_port(_port, _protocol, false), do: {:ok, nil}

  defp validate_target_selection(_params, false), do: :ok

  defp validate_target_selection(params, true) do
    query = Map.get(params, "target_query")
    targets = Map.get(params, "targets")

    cond do
      not (is_nil(query) or is_binary(query)) -> {:error, :invalid_target_query}
      not (is_nil(targets) or valid_target_list?(targets)) -> {:error, :invalid_targets}
      target_query(params) != nil and targets not in [nil, []] -> {:error, :invalid_targets}
      true -> :ok
    end
  end

  defp valid_target_list?(targets) when is_list(targets) do
    Enum.all?(targets, &(is_binary(&1) and String.trim(&1) != ""))
  end

  defp valid_target_list?(_targets), do: false

  defp parse_optional_max_hops(nil, _strict?), do: {:ok, nil}
  defp parse_optional_max_hops("", _strict?), do: {:ok, nil}

  defp parse_optional_max_hops(hops, strict?) do
    parse_bounded_int(hops, nil, 1, @max_hops_limit, strict?, :invalid_max_hops)
  end

  defp manual_targets(%{"targets" => targets}) when is_list(targets) do
    targets
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp manual_targets(%{"targets" => raw}) when is_binary(raw) do
    raw
    |> String.split(~r/[\r\n,]+/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp manual_targets(_params), do: []

  defp wrap_manual_targets([]), do: {:error, :missing_targets}
  defp wrap_manual_targets(targets), do: {:ok, targets}

  defp with_entity("in:" <> _ = query), do: query
  defp with_entity(query), do: "in:devices " <> query

  defp srql_targets(query, selector_limit, scope) do
    with :ok <- EntityAccess.authorize(query, scope) do
      query |> MtrAutomationDispatcher.target_contexts_from_srql(selector_limit) |> wrap_srql_targets()
    end
  end

  defp wrap_srql_targets({:ok, []}), do: {:error, :empty_srql_targets}
  defp wrap_srql_targets({:error, reason}), do: {:error, {:srql_query_failed, reason}}

  defp wrap_srql_targets({:ok, target_contexts}) do
    target_contexts
    |> Enum.map(&target_from_ctx/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> case do
      [] -> {:error, :empty_srql_targets}
      targets -> {:ok, targets}
    end
  end

  defp target_from_ctx(target_ctx) when is_map(target_ctx) do
    value =
      Map.get(target_ctx, :target) ||
        Map.get(target_ctx, "target") ||
        Map.get(target_ctx, :target_ip) ||
        Map.get(target_ctx, "target_ip")

    case value do
      s when is_binary(s) ->
        case String.trim(s) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp target_from_ctx(_), do: nil

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

  defp command_bus do
    Application.get_env(:serviceradar_web_ng, :mtr_command_bus, AgentCommandBus)
  end
end
