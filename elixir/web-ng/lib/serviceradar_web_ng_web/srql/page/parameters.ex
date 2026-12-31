defmodule ServiceRadarWebNGWeb.SRQL.Page.Parameters do
  @moduledoc false

  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page.Queries

  # Navigates to target path - uses push_patch if same path, push_navigate if different
  def navigate_to_path(socket, target_path, current_path, params) do
    url = target_path <> "?" <> URI.encode_query(params)

    if target_path == current_path do
      Phoenix.LiveView.push_patch(socket, to: url)
    else
      Phoenix.LiveView.push_navigate(socket, to: url)
    end
  end

  # Intent-only shareable params: q + scoped extras (e.g. tab). No limit/cursor/page.
  def navigation_params(extra_params, route_params, target_path, current_path, query) do
    extra_params
    |> scoped_extra_params(route_params, target_path, current_path)
    |> Map.merge(route_params)
    |> Map.put("q", query)
    |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
  end

  defp scoped_extra_params(extra_params, route_params, target_path, current_path) do
    route_tab = Map.get(route_params, "tab")
    extra_tab = Map.get(extra_params, "tab")

    cond do
      target_path != current_path -> %{}
      is_binary(route_tab) and extra_tab not in [nil, route_tab] -> %{}
      true -> extra_params
    end
  end

  def normalize_extra_params(%{} = params) do
    params
    |> Enum.reduce(%{}, fn
      {k, v}, acc when is_atom(k) -> Map.put(acc, Atom.to_string(k), v)
      {k, v}, acc when is_binary(k) -> Map.put(acc, k, v)
      _, acc -> acc
    end)
    |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
  end

  def normalize_extra_params(_), do: %{}

  def srql_entity(srql, opts) do
    case Map.get(srql, :entity) || Keyword.get(opts, :entity) do
      value when is_binary(value) and value != "" -> value
      _ -> "devices"
    end
  end

  def update_srql(socket, fun) do
    socket.assigns
    |> Map.get(:srql, %{})
    |> fun.()
  end

  def extract_param(%{} = params, key) when is_binary(key) do
    case key do
      "q" -> Map.get(params, "q") || Map.get(params, :q)
      "builder" -> Map.get(params, "builder") || Map.get(params, :builder)
      "idx" -> Map.get(params, "idx") || Map.get(params, :idx)
      _ -> Map.get(params, key)
    end
  end

  def extract_param(_params, _key), do: nil

  def normalize_param_to_string(nil), do: nil
  def normalize_param_to_string(value) when is_binary(value), do: value

  def normalize_param_to_string([first | _]) when is_binary(first), do: first

  def normalize_param_to_string(value) when is_list(value) do
    if Enum.all?(value, &is_integer/1) do
      to_string(value)
    else
      inspect(value)
    end
  end

  def normalize_param_to_string(value) when is_integer(value), do: Integer.to_string(value)
  def normalize_param_to_string(value) when is_float(value), do: :erlang.float_to_binary(value)
  def normalize_param_to_string(value) when is_atom(value), do: Atom.to_string(value)
  def normalize_param_to_string(value) when is_map(value), do: inspect(value)
  def normalize_param_to_string(value), do: inspect(value)

  def get_scope(socket) do
    Map.get(socket.assigns, :current_scope)
  end

  def normalize_query_param(value, default_query) do
    case normalize_param_to_string(value) do
      nil ->
        default_query

      query ->
        query
        |> String.trim()
        |> case do
          "" -> default_query
          other -> String.slice(other, 0, 4000)
        end
    end
  end

  def ensure_default_time_window(query, "logs") when is_binary(query) do
    tokens = Queries.tokenize_query(query)

    if Queries.entity_from_tokens(tokens) == "logs" and not Enum.any?(tokens, &String.starts_with?(&1, "time:")) do
      insert_log_default_time(tokens)
    else
      query
    end
  end

  def ensure_default_time_window(query, _entity), do: query

  defp insert_log_default_time(tokens) do
    {prefix, suffix} =
      Enum.split_while(tokens, fn token ->
        not (String.starts_with?(token, "sort:") or String.starts_with?(token, "limit:"))
      end)

    Enum.join(prefix ++ ["time:last_24h"] ++ suffix, " ")
  end

  def builder_available?(srql), do: Map.get(srql, :builder_available, false)

  def build_builder_state(params, srql, entity, limit, true) do
    base =
      if Map.has_key?(params, "q") do
        Map.get(srql, :builder, Builder.default_state(entity, limit))
      else
        Builder.default_state(entity, limit)
      end

    base
    |> Map.put("entity", entity)
    |> Map.put("limit", limit)
  end

  def build_builder_state(_params, _srql, _entity, _limit, false), do: %{}

  def default_query_for(true, builder, _entity, _limit), do: Builder.build(builder)
  def default_query_for(false, _builder, entity, limit), do: default_query(entity, limit)

  def reset_query(srql, opts) do
    case Keyword.get(opts, :default_query) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> entity_baseline_query(srql, opts)
          other -> other
        end

      _ ->
        entity_baseline_query(srql, opts)
    end
  end

  defp entity_baseline_query(srql, opts) do
    entity = srql_entity(srql, opts)
    limit = reset_limit(srql, opts)

    if builder_available?(srql) do
      Builder.build(Builder.default_state(entity, limit))
    else
      default_query(entity, limit)
    end
  end

  defp reset_limit(srql, opts) do
    load_opts = Map.get(srql, :load_opts, %{})

    Keyword.get(opts, :default_limit) ||
      Map.get(load_opts, :default_limit) ||
      Map.get(srql, :default_limit) ||
      100
  end

  def parse_builder_state(true, query, builder) do
    case Builder.parse(query) do
      {:ok, parsed} -> {true, true, parsed}
      {:error, _} -> {false, false, builder}
    end
  end

  def parse_builder_state(false, _query, _builder), do: {false, false, %{}}

  def srql_results(srql_module, query, cursor, limit, scope) do
    case srql_module.query(query, %{cursor: cursor, limit: limit, scope: scope}) do
      {:ok, %{"results" => results, "pagination" => pag} = resp} when is_list(results) ->
        {results, nil, extract_viz(resp), pag || %{}}

      {:ok, %{"results" => results} = resp} when is_list(results) ->
        {results, nil, extract_viz(resp), %{}}

      {:ok, other} ->
        {[], "unexpected SRQL response: #{inspect(other)}", nil, %{}}

      {:error, reason} ->
        {[], "SRQL error: #{format_error(reason)}", nil, %{}}
    end
  end

  defp extract_viz(resp) do
    case Map.get(resp, "viz") do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  def edit_draft(%{builder_open: true} = srql, query) do
    case Builder.parse(query) do
      {:ok, builder} ->
        Map.merge(srql, %{
          draft: query,
          builder: builder,
          builder_supported: true,
          builder_sync: true,
          builder_mode_notice: nil
        })

      {:error, _} ->
        Map.merge(srql, %{draft: query, builder_supported: false, builder_sync: false, builder_mode_notice: nil})
    end
  end

  def edit_draft(srql, query), do: Map.put(srql, :draft, query)

  def toggle_builder(socket, srql, opts) do
    if Map.get(srql, :builder_open, false) do
      Phoenix.Component.assign(socket, :srql, Map.put(srql, :builder_open, false))
    else
      entity = srql_entity(srql, opts)
      limit_assign_key = Keyword.get(opts, :limit_assign_key, :limit)
      limit = Map.get(socket.assigns, limit_assign_key, 100)

      current = srql[:draft] || srql[:query] || ""
      current = normalize_param_to_string(current) || ""

      {supported, sync, builder} = parse_builder_for_toggle(current, entity, limit)

      updated =
        srql
        |> Map.put(:builder_open, true)
        |> Map.put(:builder_supported, supported)
        |> Map.put(:builder_sync, sync)
        |> Map.put(:builder, builder)

      Phoenix.Component.assign(socket, :srql, updated)
    end
  end

  defp parse_builder_for_toggle(current, entity, limit) do
    case Builder.parse(current) do
      {:ok, builder} -> {true, true, builder}
      {:error, _} -> {false, false, Builder.default_state(entity, limit)}
    end
  end

  def normalize_uri(uri) when is_binary(uri), do: uri
  def normalize_uri(%URI{} = uri), do: URI.to_string(uri)
  def normalize_uri(nil), do: ""
  def normalize_uri(other), do: inspect(other)

  def maybe_sync_builder_to_draft(srql) do
    if srql[:builder_supported] and srql[:builder_sync] do
      Map.put(srql, :draft, Builder.build(srql[:builder] || %{}))
    else
      srql
    end
  end

  def srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp parse_limit(nil, default, _max), do: default

  defp parse_limit(limit, default, max) when is_binary(limit) do
    case Integer.parse(limit) do
      {value, ""} -> parse_limit(value, default, max)
      _ -> default
    end
  end

  defp parse_limit(limit, _default, max) when is_integer(limit) and limit > 0 do
    min(limit, max)
  end

  defp parse_limit(_limit, default, _max), do: default

  # Prefer limit:N inside the SRQL string; fall back to legacy URL limit=; then default.
  def resolve_limit(query, url_limit, default, max) when is_binary(query) do
    case extract_limit_from_srql(query, max) do
      nil -> parse_limit(url_limit, default, max)
      limit -> limit
    end
  end

  def resolve_limit(_query, url_limit, default, max) do
    parse_limit(url_limit, default, max)
  end

  defp extract_limit_from_srql(query, max) when is_binary(query) do
    case Regex.run(~r/(?:^|\s)limit:(\d+)(?:\s|$)/, query) do
      [_, raw] ->
        case Integer.parse(raw) do
          {value, ""} when value > 0 -> min(value, max)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Intent reloads (no cursor) reset to page 1. Session paginate and legacy
  # ?page= URLs keep an explicit page number.
  def resolve_pagination_page(params, socket, cursor) do
    case Map.get(params, "page") do
      nil when is_nil(cursor) ->
        1

      nil ->
        Map.get(socket.assigns, :pagination_page, 1)

      raw ->
        parse_pagination_page(raw, 1)
    end
  end

  def parse_pagination_page(nil, default), do: default

  def parse_pagination_page(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {page, ""} when page > 0 -> page
      _ -> default
    end
  end

  def parse_pagination_page(value, _default) when is_integer(value) and value > 0, do: value
  def parse_pagination_page(_value, default), do: default

  defp format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  defp format_error(%ArgumentError{} = err), do: Exception.message(err)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  def default_filter_field(entity, builder) when is_map(builder) do
    config = Catalog.entity(entity)
    preferred = config.default_filter_field
    mode = Builder.mode(builder)

    case Catalog.filter_fields(entity, mode) do
      list when is_list(list) ->
        if preferred in list, do: preferred, else: List.first(list) || preferred

      _ ->
        preferred
    end
  end

  def current_builder_entity(srql, opts) do
    candidate =
      srql
      |> Map.get(:builder, %{})
      |> Map.get("entity")
      |> normalize_param_to_string()
      |> case do
        nil -> ""
        value -> value
      end
      |> String.trim()

    if candidate == "" do
      srql_entity(srql, opts)
    else
      candidate
    end
  end

  def default_query(entity, limit) do
    limit = parse_limit(limit, 100, 500)

    tokens =
      ["in:#{entity}"]
      |> maybe_add_default_time(entity)
      |> Kernel.++(["limit:#{limit}"])

    Enum.join(tokens, " ")
  end

  defp maybe_add_default_time(tokens, "logs"), do: tokens ++ ["time:last_24h"]

  defp maybe_add_default_time(tokens, entity) do
    canonical_entity = Catalog.entity(entity).id

    if canonical_entity in [
         "events",
         "bmp_events",
         "otel_metrics",
         "timeseries_metrics",
         "snmp_metrics",
         "netperf_metrics",
         "cpu_metrics",
         "memory_metrics",
         "disk_metrics",
         "process_metrics",
         "attributed_flows",
         "anomaly_episodes",
         "anomaly_transitions",
         "capacity_forecasts"
       ] do
      tokens ++ ["time:last_7d"]
    else
      tokens
    end
  end
end
