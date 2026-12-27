defmodule ServiceRadarWebNG.SRQL do
  @moduledoc """
  SRQL (ServiceRadar Query Language) module.

  The Rust NIF compiles validated queries to parameterized SQL, fleet read plans,
  or scoped provider read plans. SQL runs through Ecto adapters; agent extension
  fleets use scoped Ash reads; optional provider entities execute through
  `ServiceRadarWebNG.SRQL.Provider`.
  """

  @behaviour ServiceRadarWebNG.SRQLBehaviour

  use Boundary,
    top_level?: true,
    check: [apps: [:serviceradar_core, :serviceradar_srql]],
    deps: [
      ServiceRadar,
      ServiceRadarSRQL,
      ServiceRadarWebNG,
      ServiceRadarWebNG.Accounts,
      ServiceRadarWebNG.Plugins,
      ServiceRadarWebNG.SRQL.EntityAccess,
      ServiceRadarWebNG.SRQL.VulnerabilityNotice
    ],
    exports: :all

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Analytics.StarRocks.CatalogAllowlist
  alias ServiceRadar.Analytics.StarRocks.EventDocuments
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Analytics.StarRocks.RollupFreshness
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadarSRQL.Redaction
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.FleetQuery
  alias ServiceRadarWebNG.SRQL.GraphQuery
  alias ServiceRadarWebNG.SRQL.Native
  alias ServiceRadarWebNG.SRQL.Provider
  alias ServiceRadarWebNG.SRQL.ResourceContext
  alias ServiceRadarWebNG.SRQL.VulnerabilityNotice

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @default_query_timeout_ms 15_000
  @db_timeout_margin_ms 1_000

  @impl true
  def query(query, opts \\ %{}) when is_binary(query) do
    query_request(%{
      "query" => query,
      "limit" => Map.get(opts, :limit),
      "cursor" => Map.get(opts, :cursor),
      "direction" => Map.get(opts, :direction),
      "scope" => Map.get(opts, :scope),
      deadline: Map.get(opts, :deadline)
    })
  end

  @impl true
  def query_arrow(query, opts \\ %{}) when is_binary(query) do
    limit = parse_limit(Map.get(opts, :limit))
    cursor = normalize_optional_string(Map.get(opts, :cursor))
    direction = normalize_direction(Map.get(opts, :direction))
    scope = Map.get(opts, :scope)

    with {:ok, access} <- read_access(query, scope),
         :ok <- require_arrow_entity(query),
         {:ok, mode} <- resolve_backend_mode(query),
         {:ok, translation} <- translate(query, limit, cursor, direction, mode, access),
         {:ok, translation, mode} <-
           RollupFreshness.settle(
             translation,
             mode,
             &translate(query, limit, cursor, direction, &1, access)
           ),
         {:ok, result, translation} <- raw_result(Map.put(translation, "_scope", scope), mode),
         {:ok, pagination} <- build_pagination(translation, result),
         {:ok, payload} <- encode_result_arrow(result, query, warehouse_shape(query, mode)) do
      {:ok,
       %{
         payload: payload,
         schema: %{"columns" => result.columns},
         pagination: pagination,
         viz: extract_viz(translation)
       }}
    end
  end

  @impl true
  def query_request(%{} = request) do
    case normalize_request(request) do
      {:ok, query, limit, cursor, direction} ->
        execute_query(
          query,
          limit,
          cursor,
          direction,
          Map.get(request, "scope") || Map.get(request, :scope),
          statement_deadline(request)
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # Internal server-side helper for rule preview evaluation. Fetches rows
  # without read-time redaction, runs `matcher.(rows)` server-side, and redacts
  # the matched rows before returning. Never reachable via `query/2`,
  # `query_request/1`, HTTP, or MCP.
  def preview_match(query, opts \\ %{}, matcher) when is_binary(query) and is_function(matcher, 1) do
    limit = parse_limit(Map.get(opts, :limit))
    cursor = normalize_optional_string(Map.get(opts, :cursor))
    direction = normalize_direction(Map.get(opts, :direction))
    scope = Map.get(opts, :scope)
    deadline = statement_deadline(opts)

    with {:ok, %{"results" => rows} = response} <-
           execute_query(query, limit, cursor, direction, scope, deadline, false),
         {:ok, %{"results" => matched}} <- matcher.(rows),
         {:ok, redacted} <- Redaction.redact_rows(matched, query, default_redaction_policy()) do
      {:ok, Map.put(response, "results", redacted)}
    end
  end

  defp statement_deadline(%{deadline: deadline}) when is_integer(deadline), do: deadline
  defp statement_deadline(_), do: nil

  defp execute_query(query, limit, cursor, direction, scope, statement_deadline, redact? \\ true) do
    entity = EntityAccess.extract_entity(query)
    start_time = System.monotonic_time()
    deadline = statement_deadline || System.monotonic_time(:millisecond) + srql_query_timeout_ms()

    result =
      case read_access(query, scope) do
        {:error, :forbidden} = denied ->
          denied

        {:ok, access} ->
          cond do
            EntityAccess.dashboards?(entity) and Readers.query_key?(query, "context") ->
              {:error, "context:resource requires a logs, events or alerts row query"}

            EntityAccess.dashboards?(entity) ->
              {:ok, unpaged_response(dashboard_search_rows(scope, query, limit))}

            GraphQuery.entity?(entity) ->
              with {:ok, rows} <- GraphQuery.execute(query), do: {:ok, unpaged_response(rows)}

            true ->
              with {:ok, mode} <- resolve_backend_mode(query),
                   {:ok, translation} <-
                     translate(query, limit, cursor, direction, mode, access),
                   {:ok, translation, mode} <-
                     RollupFreshness.settle(
                       translation,
                       mode,
                       &translate(query, limit, cursor, direction, &1, access)
                     ) do
                translation
                |> Map.put("_deadline", deadline)
                |> Map.put("_statement_deadline", statement_deadline)
                |> Map.put("_query", query)
                |> Map.put("_scope", scope)
                |> Map.put("_redact", redact?)
                |> execute_backend(mode)
              end
          end
      end

    status = if match?({:ok, _}, result), do: :ok, else: :error
    emit_telemetry(entity, start_time, status)

    with {:ok, %{} = response} <- result, do: {:ok, VulnerabilityNotice.add(response, query)}
  end

  defp unpaged_response(rows) do
    %{
      "results" => rows,
      "pagination" => %{"next_cursor" => nil, "previous_cursor" => nil},
      "viz" => nil,
      "error" => nil
    }
  end

  # Dashboards are read only through `dashboard_search_rows/3`, which has no Arrow
  # encoding. `FrameRunner` answers this error by asking for JSON rows instead.
  defp require_arrow_entity(query) do
    if query |> EntityAccess.extract_entity() |> EntityAccess.dashboards?(),
      do: {:error, :arrow_not_supported},
      else: :ok
  end

  defp dashboard_search_rows(scope, query, limit) do
    [ServiceRadarWebNG, Dashboards]
    |> Module.concat()
    |> apply(:search_dashboard_rows, [scope, query, [limit: limit]])
  end

  defp emit_telemetry(entity, start_time, status) do
    duration = System.monotonic_time() - start_time

    :telemetry.execute(
      [:serviceradar, :srql, :query],
      %{duration: duration},
      %{entity: entity, status: status}
    )
  end

  # NetFlow is warehouse-only: an installation without StarRocks is told so,
  # rather than being handed CNPG rows that answer the same question differently.
  defp resolve_backend_mode(query) do
    case query |> EntityAccess.extract_entity() |> Readers.mode_for() do
      {:error, _reason} = error -> error
      mode -> {:ok, mode}
    end
  end

  defp raw_result(%{"read_model" => plan} = translation, _mode), do: execute_read_model(plan, translation)

  defp raw_result(translation, mode) do
    with {:ok, result} <- execute_backend_raw(translation, mode), do: {:ok, result, translation}
  end

  # Never route an unknown or ambiguous plan to fleet or SQL.
  defp execute_read_model(%{"kind" => "provider"} = plan, %{"sql" => "", "_scope" => scope} = translation) do
    with {:ok, result, pagination} <- Provider.execute(plan, scope) do
      {:ok, result, Map.put(translation, "pagination", pagination)}
    end
  end

  defp execute_read_model(%{"entity" => entity} = plan, %{"sql" => "", "_scope" => scope} = translation)
       when entity in ["addon_fleet", "plugin_fleet"] and not is_map_key(plan, "kind") do
    with {:ok, result} <- FleetQuery.execute(plan, scope), do: {:ok, result, translation}
  end

  defp execute_read_model(_, _), do: {:error, :unsupported_read_model}

  defp execute_backend(%{"read_model" => %{"kind" => "resource_context"}} = translation, mode) do
    ResourceContext.execute(translation, &execute_backend(&1, mode))
  end

  defp execute_backend(%{"read_model" => %{"kind" => "provider"} = plan} = translation, _mode) do
    with {:ok, %Postgrex.Result{columns: columns, rows: rows} = result, translated} <-
           execute_read_model(plan, translation) do
      response(translated, result, build_arrow_rows(columns, rows))
    end
  end

  defp execute_backend(%{"read_model" => plan} = translation, _mode) do
    with {:ok, result, translated} <- execute_read_model(plan, translation) do
      build_response(translated, result)
    end
  end

  defp execute_backend(%{"sql" => sql} = translation, mode)
       when is_binary(sql) and mode in ["starrocks", "starrocks_raw"] do
    with :ok <- CatalogAllowlist.assert_sql_executable(sql),
         {:ok, opts} <- statement_opts(translation) do
      case StarRocksQuery.execute(sql, opts) do
        {:ok, result} ->
          build_response(translation, result, mode)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp execute_backend(translation, _mode), do: execute_translation(translation)

  defp execute_backend_raw(%{"sql" => sql}, mode) when is_binary(sql) and mode in ["starrocks", "starrocks_raw"] do
    with :ok <- CatalogAllowlist.assert_sql_executable(sql) do
      StarRocksQuery.execute(sql)
    end
  end

  defp execute_backend_raw(translation, _mode), do: execute_translation_raw(translation)

  # `permitted_signals` is the trusted set from `EntityAccess.authorize_signals/3`,
  # derived from the caller's scope and never from the request. Every translate
  # -- including the re-translation `RollupFreshness.settle/3` performs -- passes
  # it, because SRQL fails a signal-scoped entity closed when the set is nil.
  # StarRocks trace summary queries also pass the summary writer's horizon and
  # the warehouse's trace layout, which select and bound their `day` partition.
  # `camera_scope` limits `in:cameras` to the caller's cameras and fails closed
  # the same way.
  defp translate(query, limit, cursor, direction, mode, {permitted_signals, camera_scope}) do
    query
    |> Native.translate(limit, cursor, direction, mode, permitted_signals, translate_options(query, mode, camera_scope))
    |> decode_translation()
  end

  defp read_access(query, scope) do
    with {:ok, permitted_signals} <- EntityAccess.authorize_signals(query, scope) do
      {:ok, {permitted_signals, EntityAccess.camera_scope(query, scope)}}
    end
  end

  defp translate_options(_query, _mode, camera_scope) when camera_scope != nil, do: %{"camera_scope" => camera_scope}

  defp translate_options(query, mode, nil) do
    if mode in ["starrocks", "starrocks_raw"] and Readers.trace_summary_query?(query),
      do: TraceSummaries.srql_options()
  end

  @doc false
  # SRQL reports a permission failure as a `forbidden: ...` error string. This is
  # the one place that turns it into the `{:error, :forbidden}` every caller (and
  # the HTTP 403 mapping in `Api.QueryController`) already understands; any other
  # error passes through unchanged.
  @spec decode_translation(term()) :: {:ok, map()} | {:error, term()}
  def decode_translation({:ok, json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, other} -> {:error, {:unexpected_srql_translate_result, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  def decode_translation({:error, "forbidden: " <> _reason}), do: {:error, :forbidden}
  def decode_translation({:error, reason}), do: {:error, reason}
  def decode_translation(other), do: {:error, {:unexpected_srql_translate_result, other}}

  defp execute_translation(%{"sql" => sql} = translation) when is_binary(sql) do
    translation
    |> Map.get("params", [])
    |> decode_params()
    |> case do
      {:ok, params} ->
        with {:ok, opts} <- statement_opts(translation),
             {:ok, result} <- run_sql(sql, params, Keyword.get(opts, :timeout, srql_query_timeout_ms())) do
          build_response(translation, result)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp execute_translation(_translation) do
    {:error, :invalid_srql_translation}
  end

  defp execute_translation_raw(%{"sql" => sql} = translation) when is_binary(sql) do
    translation
    |> Map.get("params", [])
    |> decode_params()
    |> case do
      {:ok, params} -> run_sql(sql, params, srql_query_timeout_ms())
      {:error, reason} -> {:error, reason}
    end
  end

  defp execute_translation_raw(_translation) do
    {:error, :invalid_srql_translation}
  end

  @sobelow_skip ["SQL.Query"]
  defp run_sql(sql, params, timeout_ms) do
    with :ok <- ensure_read_only_sql(sql) do
      run_transaction(
        fn ->
          statement_timeout = "#{timeout_ms}ms"
          db_timeout_ms = timeout_ms + @db_timeout_margin_ms

          with {:ok, _} <-
                 SQL.query(Repo, session_setup_sql(), [statement_timeout], timeout: db_timeout_ms),
               {:ok, result} <- SQL.query(Repo, sql, params, timeout: db_timeout_ms) do
            result
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end,
        timeout_ms + @db_timeout_margin_ms
      )
    end
  end

  # A dropped pool checkout does not arrive as `{:error, _}`. `DBConnection`
  # raises it — `rollback_or_raise(other) -> raise(other)` — from inside
  # `Repo.transaction/2`, before the transaction fun ever runs. That is why the
  # error branch below never saw a pool timeout, and why the raise escaped all
  # the way out through the LiveView task fan-outs. Convert it into the error
  # tuple every caller in this module already handles.
  #
  # Still logged: with the raise contained, pool exhaustion would otherwise be
  # completely silent, and it is the symptom worth alerting on.
  defp run_transaction(fun, timeout) do
    case Repo.transaction(fun, timeout: timeout) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error in DBConnection.ConnectionError ->
      Logger.warning("SRQL query could not obtain a database connection: #{Exception.message(error)}")

      {:error, error}
  catch
    :exit, {:timeout, _} = reason ->
      Logger.warning("SRQL query timed out waiting on the database: #{inspect(reason)}")

      {:error, reason}
  end

  # Transaction-local session settings applied immediately before every SRQL
  # query. Both use `set_config(name, value, is_local = true)`, the `SET LOCAL`
  # form: they are scoped to the enclosing SRQL transaction (see `run_sql/2`) and
  # never leak to unrelated queries sharing the pooled connection.
  #
  #   * `statement_timeout` bounds runaway ad-hoc queries.
  #
  #   * `plan_cache_mode = force_custom_plan` defeats PostgreSQL's generic-plan
  #     trap. Postgrex executes SRQL as *named prepared statements*, so after ~5
  #     executions the cached statement can flip to a generic plan that cannot
  #     estimate parameterized `= ANY($n)` / `IN` selectivity. Custom plans keep
  #     the actual values visible to the planner and remain the correct default
  #     for high-variance SRQL analytics.
  #
  #     Custom planning alone does not make every ordered membership query
  #     indexable. In particular, PostgreSQL cannot preserve effective-timestamp
  #     order across multiple values of the leading `lower(severity_text)` index
  #     key. The SRQL logs compiler handles that sparse top-N shape separately by
  #     merging bounded, scalar equality branches; retaining force_custom_plan
  #     still protects that query and all other parameter-sensitive SRQL shapes
  #     from generic-plan regressions.
  #
  # Applied to *all* SRQL executions, not only queries containing `= ANY(`: SRQL
  # is ad-hoc, high-variance analytics where per-execution custom planning is the
  # correct default. The planning cost is negligible next to the data volumes
  # scanned, whereas a mis-estimated generic plan degrades to a full scan. A
  # shape-sniffing heuristic would be fragile (it would miss other
  # selectivity-sensitive predicates) for no measurable benefit.
  @doc false
  def session_setup_sql do
    "SELECT set_config('statement_timeout', $1, true), " <>
      "set_config('plan_cache_mode', 'force_custom_plan', true), " <>
      "set_config('jit', 'off', true)"
  end

  defp statement_opts(translation) do
    case translation["_statement_deadline"] do
      nil ->
        {:ok, []}

      deadline ->
        remaining = deadline - System.monotonic_time(:millisecond)
        if remaining > 0, do: {:ok, [timeout: min(remaining, srql_query_timeout_ms())]}, else: {:error, :deadline}
    end
  end

  defp srql_query_timeout_ms do
    :serviceradar_web_ng
    |> Application.get_env(:srql_query_timeout_ms, @default_query_timeout_ms)
    |> normalize_positive_integer(@default_query_timeout_ms)
  end

  defp normalize_positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  defp normalize_positive_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> int
      _ -> default
    end
  end

  defp normalize_positive_integer(_value, default), do: default

  defp ensure_read_only_sql(sql) when is_binary(sql) do
    normalized =
      sql
      |> String.trim_leading()
      |> String.trim_trailing(";")

    cond do
      normalized == "" ->
        {:error, :empty_sql}

      String.contains?(normalized, ";") ->
        {:error, :multiple_sql_statements_not_allowed}

      Regex.match?(~r/\A(?:select|with)\b/i, normalized) ->
        :ok

      true ->
        {:error, :non_read_only_sql}
    end
  end

  # Public for the example answers in contracts/mobile, which show the apps real rows.
  @doc false
  def build_response(translation, result, mode \\ nil)

  def build_response(translation, %Postgrex.Result{columns: columns, rows: rows} = result, mode)
      when mode in ["starrocks", "starrocks_raw"] do
    results =
      columns
      |> build_arrow_rows(rows)
      |> warehouse_shape(Map.get(translation, "_query"), mode).()
      |> enrich_downsample_aliases(translation)

    response(translation, result, results)
  end

  def build_response(translation, %Postgrex.Result{columns: columns, rows: rows} = result, _mode) do
    results = columns |> build_results(rows) |> enrich_downsample_aliases(translation)
    response(translation, result, results)
  end

  defp response(translation, %Postgrex.Result{columns: columns} = result, results) do
    with {:ok, pagination} <- build_pagination(translation, result),
         {:ok, results} <- maybe_redact(results, translation) do
      {:ok,
       %{
         "results" => results,
         "pagination" => pagination,
         "schema" => %{"columns" => columns},
         "viz" => extract_viz(translation),
         "error" => nil
       }}
    end
  end

  defp maybe_redact(results, %{"_redact" => false}), do: {:ok, results}
  defp maybe_redact(results, translation), do: redact(results, translation)

  # A warehouse event row carries its documents as JSON text; CNPG hands back
  # maps. Rows are reshaped where they are built, so neither the JSON nor the
  # Arrow consumer can tell which backend answered.
  defp warehouse_shape(query, mode) when is_binary(query) and mode in ["starrocks", "starrocks_raw"] do
    entity = EntityAccess.extract_entity(query)
    &EventDocuments.decode_rows(&1, entity)
  end

  defp warehouse_shape(_query, _mode), do: & &1

  defp encode_result_arrow(%Postgrex.Result{columns: columns, rows: rows}, query, shape) do
    row_maps = columns |> build_arrow_rows(rows) |> shape.()

    with {:ok, row_maps} <- redact(row_maps, %{"_query" => query}),
         {:ok, rows_json} <- Jason.encode(row_maps) do
      Native.encode_arrow_json(columns, rows_json)
    end
  end

  defp redact(rows, translation) do
    policy = default_redaction_policy()
    Redaction.redact_rows(rows, Map.get(translation, "_query"), policy)
  end

  defp default_redaction_policy do
    Application.get_env(:serviceradar_web_ng, :srql_redaction_policy, &Settings.redaction_policy/0)
  end

  defp build_arrow_rows(columns, rows) do
    Enum.map(rows, fn row ->
      columns
      |> Enum.zip(row)
      |> Map.new(fn {col, val} -> {col, normalize_value(val)} end)
    end)
  end

  defp build_results([single], rows) when is_binary(single) do
    Enum.map(rows, fn
      [value] -> normalize_value(value)
      other -> normalize_value(other)
    end)
  end

  defp build_results(columns, rows) do
    Enum.map(rows, fn row ->
      columns
      |> Enum.zip(row)
      |> Map.new(fn {col, val} -> {col, normalize_value(val)} end)
      |> normalize_row_aliases()
    end)
  end

  defp extract_viz(translation) do
    case Map.get(translation, "viz") do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  defp build_pagination(translation, %Postgrex.Result{} = result) do
    limit = pagination_limit(translation)

    with {:ok, next} <- next_cursor(translation, limit, result) do
      {:ok,
       %{
         "next_cursor" => next,
         "prev_cursor" => get_in(translation, ["pagination", "prev_cursor"]),
         "limit" => limit
       }}
    end
  end

  defp pagination_limit(translation) do
    case get_in(translation, ["pagination", "limit"]) do
      value when is_integer(value) -> value
      _ -> nil
    end
  end

  # A keyset-paged translation (`pagination.keyset`) carries no cursor: SRQL
  # never sees the rows, so the next cursor is signed here from the last row's
  # key. Failing to mint one for a full page is an error, never a short walk.
  defp next_cursor(%{"pagination" => %{"keyset" => %{} = keyset}}, limit, %Postgrex.Result{} = result)
       when is_integer(limit) do
    if length(result.rows) >= limit do
      mint_keyset_cursor(keyset, result.columns, List.last(result.rows))
    else
      {:ok, nil}
    end
  end

  defp next_cursor(translation, limit, %Postgrex.Result{rows: rows}) do
    candidate = get_in(translation, ["pagination", "next_cursor"])

    if is_integer(limit) and is_binary(candidate) and length(rows) >= limit do
      {:ok, candidate}
    else
      {:ok, nil}
    end
  end

  defp mint_keyset_cursor(%{"entity" => entity, "column" => column, "direction" => direction}, columns, last_row)
       when is_list(last_row) do
    case keyset_key(columns, last_row, column) do
      key when is_binary(key) and key != "" -> Native.keyset_cursor(entity, column, direction, key)
      _ -> {:error, {:keyset_key_missing, column}}
    end
  end

  defp mint_keyset_cursor(_keyset, _columns, _last_row), do: {:error, :invalid_srql_keyset}

  # An entity that returns each row as one JSON document has the key inside it.
  defp keyset_key(columns, row, column) do
    case columns |> Enum.zip(row) |> Map.new() do
      %{^column => key} -> key
      %{"payload" => %{^column => key}} -> key
      _ -> nil
    end
  end

  defp normalize_row_aliases(row) when is_map(row) do
    row
    |> maybe_alias("device_id", "uid")
    |> maybe_alias("type", "device_type")
    |> maybe_alias("first_seen_time", "first_seen")
    |> maybe_alias("last_seen_time", "last_seen")
  end

  # A downsample query may name only one of its two fields.
  defp maybe_alias(row, _from, nil), do: row

  defp maybe_alias(row, from, to) do
    cond do
      Map.has_key?(row, to) -> row
      Map.has_key?(row, from) -> Map.put(row, to, Map.get(row, from))
      true -> row
    end
  end

  defp enrich_downsample_aliases(results, translation) when is_list(results) and is_map(translation) do
    query = Map.get(translation, "_query")
    series_field = extract_query_token(query, "series")

    value_field =
      extract_query_token(query, "value_field") || extract_query_token(query, "value-field")

    if is_nil(series_field) and is_nil(value_field) do
      results
    else
      Enum.map(results, fn
        %{} = row ->
          row
          |> maybe_alias("series", series_field)
          |> maybe_alias("value", value_field)

        other ->
          other
      end)
    end
  end

  defp enrich_downsample_aliases(results, _translation), do: results

  defp extract_query_token(query, key) when is_binary(query) and is_binary(key) do
    regex = ~r/(?:^|\s)#{Regex.escape(key)}:([^\s]+)/i

    case Regex.run(regex, query, capture: :all_but_first) do
      [value] ->
        value
        |> String.trim()
        |> String.trim("\"")
        |> case do
          "" -> nil
          v -> v
        end

      _ ->
        nil
    end
  end

  defp extract_query_token(_, _), do: nil

  @doc false
  def encode_result_value(value), do: normalize_value(value)

  defp normalize_value(%DateTime{} = value), do: DateTime.to_iso8601(value)

  defp normalize_value(%NaiveDateTime{} = value) do
    # Postgrex returns timestamp-without-time-zone as NaiveDateTime. In this
    # schema those columns store UTC. An offset-less ISO string is the same
    # shape as a syslog source wall-clock, so the UI will not localize it.
    value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
  end

  defp normalize_value(%Date{} = value), do: Date.to_iso8601(value)
  defp normalize_value(%Time{} = value), do: Time.to_iso8601(value)
  defp normalize_value(%Decimal{} = value), do: Decimal.to_string(value)

  defp normalize_value(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      case Ecto.UUID.load(value) do
        {:ok, uuid} -> uuid
        :error -> Base.encode16(value)
      end
    end
  end

  defp normalize_value(value), do: value

  defp decode_params(params) when is_list(params) do
    params
    |> Enum.reduce_while({:ok, []}, fn param, {:ok, acc} ->
      case decode_param(param) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_params(_), do: {:error, :invalid_srql_params}

  # `@doc false` (rather than `defp`) so `decode_param/1` can be exercised
  # directly by a `:db_free` unit test, matching `session_setup_sql/0` below.
  @doc false
  def decode_param(%{"t" => "text", "v" => value}) when is_binary(value), do: {:ok, value}

  def decode_param(%{"t" => "bool", "v" => value}) when is_boolean(value), do: {:ok, value}
  def decode_param(%{"t" => "int", "v" => value}) when is_integer(value), do: {:ok, value}

  def decode_param(%{"t" => "int_array", "v" => values}) when is_list(values) do
    if Enum.all?(values, &is_integer/1) do
      {:ok, values}
    else
      {:error, :invalid_int_array_param}
    end
  end

  def decode_param(%{"t" => "float", "v" => value}) when is_float(value), do: {:ok, value}
  def decode_param(%{"t" => "float", "v" => value}) when is_integer(value), do: {:ok, value / 1}

  def decode_param(%{"t" => "text_array", "v" => values}) when is_list(values) do
    if Enum.all?(values, &is_binary/1) do
      {:ok, values}
    else
      {:error, :invalid_text_array_param}
    end
  end

  def decode_param(%{"t" => "timestamptz", "v" => value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> {:error, :invalid_timestamptz_param}
    end
  end

  def decode_param(%{"t" => "date", "v" => value}) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, :invalid_date_param}
    end
  end

  def decode_param(%{"t" => "uuid", "v" => value}) when is_binary(value) do
    # UUID is passed as a string, but Postgrex expects 16-byte binary
    # Use Ecto.UUID.dump to convert string to binary format
    case Ecto.UUID.dump(value) do
      {:ok, binary_uuid} -> {:ok, binary_uuid}
      :error -> {:error, :invalid_uuid_param}
    end
  end

  def decode_param(%{"t" => type, "v" => value}) when type in ["inet", "cidr"] and is_binary(value) do
    case ServiceRadar.Types.Cidr.dump_to_native(value, []) do
      {:ok, inet} -> {:ok, inet}
      _ -> {:error, :invalid_inet_param}
    end
  end

  def decode_param(_), do: {:error, :invalid_srql_param}

  # Backend routing is a server-side decision: a request-supplied "mode" is
  # ignored so a caller cannot read a warehouse dataset from CNPG or skip the
  # rollup-freshness gate.
  defp normalize_request(%{"query" => query} = request) when is_binary(query) do
    limit = parse_limit(Map.get(request, "limit"))
    cursor = normalize_optional_string(Map.get(request, "cursor"))
    direction = normalize_direction(Map.get(request, "direction"))
    {:ok, query, limit, cursor, direction}
  end

  defp normalize_request(%{query: query} = request) when is_binary(query) do
    limit = parse_limit(Map.get(request, :limit))
    cursor = normalize_optional_string(Map.get(request, :cursor))
    direction = normalize_direction(Map.get(request, :direction))
    {:ok, query, limit, cursor, direction}
  end

  defp normalize_request(_request) do
    {:error, "missing required field: query"}
  end

  defp parse_limit(nil), do: nil
  defp parse_limit(limit) when is_integer(limit), do: limit

  defp parse_limit(limit) when is_binary(limit) do
    case Integer.parse(limit) do
      {value, ""} -> value
      _ -> nil
    end
  end

  defp normalize_optional_string(nil), do: nil
  defp normalize_optional_string(""), do: nil
  defp normalize_optional_string(value) when is_binary(value), do: value
  defp normalize_optional_string(value), do: to_string(value)

  defp normalize_direction(nil), do: nil

  defp normalize_direction(direction) when direction in ["next", "prev"] do
    direction
  end

  defp normalize_direction(direction) when direction in [:next, :prev] do
    Atom.to_string(direction)
  end

  defp normalize_direction(_direction), do: nil
end
