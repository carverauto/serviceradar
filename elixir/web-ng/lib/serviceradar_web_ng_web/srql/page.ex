defmodule ServiceRadarWebNGWeb.SRQL.Page do
  @moduledoc false

  alias ServiceRadarWebNGWeb.SnmpDisplay
  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page.Parameters
  alias ServiceRadarWebNGWeb.SRQL.Page.Queries

  @resource_context_draft_notice "The builder cannot show every part of this query, so resource context stays off. Edit this query in the text editor."

  @resource_context_edit_notice "Resource context accepts one plain value per listed field (letters, digits, spaces, . / @ -, and _ only with equals). Edit this query in the text editor."

  def init(socket, entity, opts \\ []) when is_binary(entity) do
    default_limit = Keyword.get(opts, :default_limit, 100)
    builder_available = Keyword.get(opts, :builder_available, true)

    {builder_supported, builder_sync, builder, query} =
      if builder_available do
        builder = Builder.default_state(entity, default_limit)
        {true, true, builder, Builder.build(builder)}
      else
        {false, false, %{}, Parameters.default_query(entity, default_limit)}
      end

    srql = %{
      enabled: true,
      entity: entity,
      page_path: nil,
      query: query,
      draft: query,
      error: nil,
      loading: false,
      builder_available: builder_available,
      builder_open: false,
      builder_supported: builder_supported,
      builder_sync: builder_sync,
      builder: builder,
      builder_mode_notice: nil,
      default_limit: default_limit
    }

    Phoenix.Component.assign(socket, :srql, srql)
  end

  def load_list(socket, params, uri, list_assign_key, opts \\ []) when is_atom(list_assign_key) do
    socket = sync_from_params(socket, params, uri, opts)
    request = list_request(socket, params, list_assign_key, opts)

    # The disconnected (static) render only paints the page shell: it is
    # thrown away as soon as the socket connects, which runs handle_params
    # again. Querying here ran every list page's SRQL query twice per load.
    if Phoenix.LiveView.connected?(socket) do
      apply_list_result(socket, request, fetch_list(request))
    else
      apply_list_result(socket, request, {[], nil, nil, %{}}, loading: true)
    end
  end

  @doc """
  The list query that `sync_from_params/4` prepared, as plain data.

  `load_list/5` runs it in the LiveView process. A page that must not block on
  it runs `fetch_list/1` in a `start_async/3` task instead and hands the result
  to `apply_list_result/4` from `handle_async/3`. Call `sync_from_params/4`
  first: the query and limit are read from the assigns it sets.
  """
  def list_request(socket, params, list_assign_key, opts \\ []) when is_atom(list_assign_key) do
    srql = Map.get(socket.assigns, :srql, %{})
    limit_assign_key = Keyword.get(opts, :limit_assign_key, :limit)

    # Cursor may arrive from legacy URLs or from session-position paginate/3.
    # New navigation never writes cursor into the shareable address bar.
    cursor = normalize_optional_string(Map.get(params, "cursor"))

    %{
      query: Map.get(srql, :query),
      cursor: cursor,
      limit: Map.get(socket.assigns, limit_assign_key),
      scope: Parameters.get_scope(socket),
      pagination_page: Parameters.resolve_pagination_page(params, socket, cursor),
      list_assign_key: list_assign_key,
      load_opts: %{
        default_limit: Keyword.get(opts, :default_limit, 20),
        max_limit: Keyword.get(opts, :max_limit, 100),
        limit_assign_key: limit_assign_key
      }
    }
  end

  @doc """
  Runs a `list_request/4` query. Touches no socket, so it can run in a task.
  Returns `{results, error, viz, pagination}`.
  """
  def fetch_list(%{query: query, cursor: cursor, limit: limit, scope: scope} = request) do
    {rows, error, viz, pagination} = Parameters.srql_results(Parameters.srql_module(), query, cursor, limit, scope)
    shown = if request[:list_assign_key] == :events, do: Enum.map(rows, &SnmpDisplay.event/1), else: rows
    {shown, error, viz, pagination}
  end

  @doc """
  Assigns a `fetch_list/1` result. Only the result fields change, so a draft
  the user typed while the query ran is kept.
  """
  def apply_list_result(socket, request, {results, error, viz_meta, pagination}, opts \\ []) do
    srql =
      socket.assigns
      |> Map.get(:srql, %{})
      |> Map.merge(%{
        error: error,
        viz: viz_meta,
        loading: Keyword.get(opts, :loading, false),
        pagination: pagination,
        # Session-position pagination context for srql_paginate events.
        list_assign_key: request.list_assign_key,
        load_opts: request.load_opts
      })

    socket
    |> Phoenix.Component.assign(:srql, srql)
    |> Phoenix.Component.assign(request.list_assign_key, results)
    |> Phoenix.Component.assign(:pagination_page, request.pagination_page)
  end

  @doc """
  Advance keyset pagination without encoding cursor/page into the URL.

  Position lives in LiveView assigns (`pagination_page`, SRQL pagination tokens).
  Shareable intent stays as tab + q only.
  """
  def paginate(socket, event_params, opts \\ []) when is_map(event_params) do
    srql = Map.get(socket.assigns, :srql, %{})
    load_opts = Map.get(srql, :load_opts, %{})

    list_assign_key =
      Keyword.get(opts, :list_assign_key) ||
        Map.get(srql, :list_assign_key) ||
        raise ArgumentError, "paginate/3 requires list_assign_key (pass opts or load_list first)"

    default_limit =
      Keyword.get(opts, :default_limit) || Map.get(load_opts, :default_limit, 20)

    max_limit = Keyword.get(opts, :max_limit) || Map.get(load_opts, :max_limit, 100)

    limit_assign_key =
      Keyword.get(opts, :limit_assign_key) || Map.get(load_opts, :limit_assign_key, :limit)

    cursor = normalize_optional_string(Map.get(event_params, "cursor"))
    page = Parameters.parse_pagination_page(Map.get(event_params, "page"), 1)

    query = Map.get(srql, :query, "")
    page_path = Map.get(srql, :page_path) || Keyword.get(opts, :fallback_path, "/")

    params =
      then(%{"q" => query, "page" => Integer.to_string(page)}, fn p ->
        if cursor, do: Map.put(p, "cursor", cursor), else: p
      end)

    load_list(socket, params, page_path, list_assign_key,
      default_limit: default_limit,
      max_limit: max_limit,
      limit_assign_key: limit_assign_key
    )
  end

  def sync_from_params(socket, params, uri, opts \\ []) do
    srql = Map.get(socket.assigns, :srql, %{})
    entity = Parameters.srql_entity(srql, opts)
    builder_available = Parameters.builder_available?(srql)

    default_limit = Keyword.get(opts, :default_limit, 20)
    max_limit = Keyword.get(opts, :max_limit, 100)
    limit_assign_key = Keyword.get(opts, :limit_assign_key, :limit)

    provisional_limit = Parameters.resolve_limit(nil, Map.get(params, "limit"), default_limit, max_limit)
    builder = Parameters.build_builder_state(params, srql, entity, provisional_limit, builder_available)
    default_query = Parameters.default_query_for(builder_available, builder, entity, provisional_limit)

    query =
      params
      |> Map.get("q")
      |> Parameters.normalize_query_param(default_query)
      |> Parameters.ensure_default_time_window(entity)

    display_limit = Parameters.resolve_limit(query, Map.get(params, "limit"), default_limit, max_limit)

    {builder_supported, builder_sync, builder_state} =
      Parameters.parse_builder_state(builder_available, query, builder)

    page_path = uri |> Parameters.normalize_uri() |> URI.parse() |> Map.get(:path)

    srql =
      Map.merge(srql, %{
        enabled: true,
        entity: entity,
        page_path: page_path,
        query: query,
        draft: query,
        error: nil,
        loading: true,
        builder_available: builder_available,
        builder_supported: builder_supported,
        builder_sync: builder_sync,
        builder: builder_state,
        builder_mode_notice: nil
      })

    socket
    |> Phoenix.Component.assign(:srql, srql)
    |> Phoenix.Component.assign(limit_assign_key, display_limit)
  end

  defp normalize_optional_string(nil), do: nil
  defp normalize_optional_string(""), do: nil
  defp normalize_optional_string(value) when is_binary(value), do: value
  defp normalize_optional_string(_), do: nil

  def handle_event(socket, event, params, opts \\ [])

  def handle_event(socket, "srql_paginate", params, opts) when is_map(params) do
    paginate(socket, params, opts)
  end

  def handle_event(socket, "srql_change", params, _opts) do
    case Parameters.normalize_param_to_string(Parameters.extract_param(params, "q")) do
      nil ->
        socket

      query ->
        srql = Parameters.update_srql(socket, &Parameters.edit_draft(&1, query))
        Phoenix.Component.assign(socket, :srql, srql)
    end
  end

  def handle_event(socket, "srql_submit", params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})
    fallback_path = Keyword.get(opts, :fallback_path) || "/"
    extra_params = Parameters.normalize_extra_params(Keyword.get(opts, :extra_params, %{}))

    raw_query = Parameters.normalize_param_to_string(Parameters.extract_param(params, "q")) || ""
    query = String.trim(raw_query)
    query = if query == "", do: to_string(srql[:query] || ""), else: query

    query =
      query
      |> Queries.shortcut_query()
      |> Queries.sanitize_query()

    # Extract entity from query and determine the target route
    {target_path, route_params} = Queries.route_target_for_query(query, fallback_path)
    current_path = srql[:page_path] || fallback_path

    # Shareable URL = intent only (tab + q). Limit lives in SRQL (limit:N);
    # cursor/page stay out of navigation patches.
    nav_params = Parameters.navigation_params(extra_params, route_params, target_path, current_path, query)

    socket
    |> Phoenix.Component.assign(:srql, Map.put(srql, :builder_open, false))
    |> Parameters.navigate_to_path(target_path, current_path, nav_params)
  end

  def handle_event(socket, "srql_reset", _params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})
    fallback_path = Keyword.get(opts, :fallback_path) || "/"

    extra_params =
      opts
      |> Keyword.get(:extra_params, %{})
      |> Parameters.normalize_extra_params()
      |> Map.drop(["q", "cursor", "page", "nf"])

    query = Parameters.reset_query(srql, opts)
    current_path = srql[:page_path] || fallback_path

    nav_params = Parameters.navigation_params(extra_params, %{}, current_path, current_path, query)

    socket
    |> Phoenix.Component.assign(:srql, Map.put(srql, :builder_open, false))
    |> Parameters.navigate_to_path(current_path, current_path, nav_params)
  end

  def handle_event(socket, "srql_builder_toggle", _params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})

    if Parameters.builder_available?(srql) do
      Parameters.toggle_builder(socket, srql, opts)
    else
      Phoenix.Component.assign(socket, :srql, Map.put(srql, :builder_open, false))
    end
  end

  def handle_event(socket, "srql_builder_change", params, _opts) do
    srql = Map.get(socket.assigns, :srql, %{})

    if Parameters.builder_available?(srql) do
      builder_params =
        case Parameters.extract_param(params, "builder") do
          %{} = v -> v
          _ -> %{}
        end

      previous = Map.get(srql, :builder, %{})
      {builder, stripped} = Builder.update_meta(previous, builder_params)

      {builder, notice, accepted} =
        cond do
          Builder.drops_resource_context?(previous, builder, builder_params) ->
            {previous, @resource_context_edit_notice, false}

          builder["context"] == "resource" and previous["context"] != "resource" and
              not Builder.represents?(previous, srql[:draft]) ->
            {previous, @resource_context_draft_notice, false}

          true ->
            {builder, Queries.mode_strip_notice(stripped, Builder.mode(builder)), true}
        end

      updated =
        srql
        |> Map.put(:builder, builder)
        |> Map.put(:builder_mode_notice, notice)

      updated =
        if accepted and updated[:builder_supported] and updated[:builder_sync] do
          Map.put(updated, :draft, Builder.build(builder))
        else
          updated
        end

      Phoenix.Component.assign(socket, :srql, updated)
    else
      Phoenix.Component.assign(socket, :srql, srql)
    end
  end

  def handle_event(socket, "srql_builder_add_filter", _params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})

    if Parameters.builder_available?(srql) do
      entity = Parameters.current_builder_entity(srql, opts)
      builder = Map.get(srql, :builder, Builder.default_state(entity))

      filters =
        builder
        |> Map.get("filters", [])
        |> List.wrap()

      field = Parameters.default_filter_field(entity, builder)
      config = Catalog.entity(entity)
      boolean_fields = Map.get(config, :boolean_fields, [])

      # Use appropriate defaults based on field type. `default_filter_op/2` keeps
      # the seeded operator in step with the operator list the UI offers for the
      # field -- notably `equals` for addresses, where `contains` would substring
      # match (10.0.0.1 also matching 110.0.0.1).
      default_op = Catalog.default_filter_op(config, field)
      default_value = if field in boolean_fields, do: "true", else: ""

      next = %{
        "field" => field,
        "op" => default_op,
        "value" => default_value
      }

      updated_builder = Map.put(builder, "filters", filters ++ [next])

      updated =
        srql
        |> Map.put(:builder, updated_builder)
        |> Parameters.maybe_sync_builder_to_draft()

      Phoenix.Component.assign(socket, :srql, updated)
    else
      Phoenix.Component.assign(socket, :srql, srql)
    end
  end

  def handle_event(socket, "srql_builder_remove_filter", params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})

    if Parameters.builder_available?(srql) do
      entity = Parameters.current_builder_entity(srql, opts)
      builder = Map.get(srql, :builder, Builder.default_state(entity))

      filters =
        builder
        |> Map.get("filters", [])
        |> List.wrap()

      idx = Parameters.extract_param(params, "idx")
      raw_idx = Parameters.normalize_param_to_string(idx) || ""

      index =
        case Integer.parse(raw_idx) do
          {i, ""} -> i
          _ -> -1
        end

      updated_filters =
        filters
        |> Enum.with_index()
        |> Enum.reject(fn {_f, i} -> i == index end)
        |> Enum.map(fn {f, _i} -> f end)

      updated_builder = Map.put(builder, "filters", updated_filters)

      updated =
        srql
        |> Map.put(:builder, updated_builder)
        |> Parameters.maybe_sync_builder_to_draft()

      Phoenix.Component.assign(socket, :srql, updated)
    else
      Phoenix.Component.assign(socket, :srql, srql)
    end
  end

  def handle_event(socket, "srql_builder_apply", _params, _opts) do
    srql = Map.get(socket.assigns, :srql, %{})

    if Parameters.builder_available?(srql) do
      builder = Map.get(srql, :builder, %{})
      query = Builder.build(builder)

      updated =
        srql
        |> Map.put(:builder_supported, true)
        |> Map.put(:builder_sync, true)
        |> Map.put(:draft, query)

      Phoenix.Component.assign(socket, :srql, updated)
    else
      Phoenix.Component.assign(socket, :srql, srql)
    end
  end

  def handle_event(socket, "srql_builder_run", _params, opts) do
    srql = Map.get(socket.assigns, :srql, %{})
    fallback_path = Keyword.get(opts, :fallback_path) || "/"
    extra_params = Parameters.normalize_extra_params(Keyword.get(opts, :extra_params, %{}))

    if Parameters.builder_available?(srql) and Map.get(srql, :builder_supported, true) and
         Map.get(srql, :builder_sync, true) do
      # Build query from current builder state
      builder = Map.get(srql, :builder, %{})
      query = builder |> Builder.build() |> Queries.sanitize_query()

      # Extract entity from builder and determine the target route
      queried_entity = Map.get(builder, "entity", "devices")
      {target_path, route_params} = Queries.route_target_for_entity(queried_entity, fallback_path)
      current_path = srql[:page_path] || fallback_path

      nav_params = Parameters.navigation_params(extra_params, route_params, target_path, current_path, query)

      # Close builder and navigate with the new query
      socket
      |> Phoenix.Component.assign(:srql, Map.put(srql, :builder_open, false))
      |> Parameters.navigate_to_path(target_path, current_path, nav_params)
    else
      socket
    end
  end

  def handle_event(socket, _event, _params, _opts), do: socket

  defdelegate shortcut_query(query), to: Queries
  defdelegate route_for_query(query, fallback_path), to: Queries
  defdelegate route_target_for_query(query, fallback_path), to: Queries
  defdelegate query_shape(query), to: Queries
  defdelegate route_target_for_entity(entity, fallback_path), to: Queries
  defdelegate sanitize_query(query), to: Queries
  defdelegate entity_from_query(query), to: Queries
end
