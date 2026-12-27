defmodule ServiceRadarWebNGWeb.SRQL.Builder do
  @moduledoc false

  alias ServiceRadarWebNGWeb.SRQL.Catalog

  # Builder-side safety cap; must be high enough to represent chart queries (e.g. flows downsample uses 4000).
  @max_limit 5000
  @allowed_filter_ops ["contains", "not_contains", "equals", "not_equals", "gt", "gte", "lt", "lte"]
  @allowed_downsample_aggs ["avg", "min", "max", "sum", "count"]
  @non_list_fields_by_entity %{
    "horizon_bgp" => ["pathsense_score"],
    "deleted_device_sightings" => ["acknowledged", "seen_count", "first_seen_at", "last_seen_at", "acknowledged_at"]
  }

  @type state :: map()

  def default_state(entity, limit \\ 100) when is_binary(entity) do
    config = Catalog.entity(entity)

    %{
      "entity" => config.id,
      "time" => config.default_time || "",
      "bucket" => config[:default_bucket] || "",
      "agg" => config[:default_agg] || "avg",
      "value_field" => config[:default_value_field] || "",
      "series" => config[:default_series_field] || "",
      "sort_field" => config.default_sort_field,
      "sort_dir" => config.default_sort_dir,
      "limit" => normalize_limit(limit),
      "filters" => [
        %{
          "field" => config.default_filter_field,
          "op" => Catalog.default_filter_op(config, config.default_filter_field),
          "value" => ""
        }
      ]
    }
  end

  def build(%{} = state) do
    entity = Map.get(state, "entity", "devices")
    time = Map.get(state, "time", "")
    bucket = Map.get(state, "bucket", "")
    agg = Map.get(state, "agg", "avg")
    value_field = Map.get(state, "value_field", "")
    series = Map.get(state, "series", "")
    sort_field = Map.get(state, "sort_field", default_sort_field(entity))
    sort_dir = Map.get(state, "sort_dir", "desc")
    limit = normalize_limit(Map.get(state, "limit", 100))
    filters = normalize_filters(entity, Map.get(state, "filters", []))

    mode =
      if bucket |> safe_to_string() |> String.trim() == "",
        do: :row,
        else: :downsample

    {filters, _stripped} = apply_mode_filter_allowlist(entity, mode, filters)

    tokens =
      ["in:#{entity}"]
      |> maybe_add_context(state, entity, mode)
      |> maybe_add_time(time)
      |> maybe_add_downsample(entity, time, bucket, agg, value_field, series)
      |> maybe_add_filters(entity, filters)
      |> maybe_add_sort(sort_field, sort_dir)
      |> Kernel.++(["limit:#{limit}"])

    Enum.join(tokens, " ")
  end

  def update(%{} = state, %{} = params) do
    {next, _stripped} = update_meta(state, params)
    if drops_resource_context?(state, next, params), do: state, else: next
  end

  @doc """
  Like `update/2`, but also returns one field-name entry per filter row stripped
  by mode allowlists (e.g. enabling chart mode drops `tag` on flows).
  """
  def update_meta(%{} = state, %{} = params) do
    state
    |> Map.merge(stringify_map(params))
    |> reset_resource_sort(state)
    |> default_boolean_filter_values(state)
    |> normalize_state_meta()
  end

  defp default_boolean_filter_values(next, previous) do
    entity = Map.get(next, "entity", "devices")
    bool_fields = boolean_fields(entity)

    if bool_fields == [] do
      next
    else
      prev_filters = previous |> Map.get("filters", []) |> filters_list()

      updated_filters =
        next
        |> Map.get("filters", [])
        |> filters_list()
        |> Enum.with_index()
        |> Enum.map(fn {filter, idx} ->
          normalize_switched_boolean_filter(filter, Enum.at(prev_filters, idx), bool_fields)
        end)

      Map.put(next, "filters", updated_filters)
    end
  end

  defp normalize_switched_boolean_filter(filter, prev_filter, bool_fields) when is_map(filter) do
    field = filter |> Map.get("field") |> safe_to_string() |> String.trim()
    prev_field = if is_map(prev_filter), do: prev_filter |> Map.get("field") |> safe_to_string() |> String.trim()
    value = filter |> Map.get("value") |> safe_to_string() |> String.trim()

    if field in bool_fields and (value == "" or (prev_field != field and value not in ["true", "false"])) do
      Map.put(filter, "value", "true")
    else
      filter
    end
  end

  defp normalize_switched_boolean_filter(filter, _prev_filter, _bool_fields), do: filter

  defp reset_resource_sort(%{"context" => "resource", "entity" => entity} = next, %{"entity" => previous})
       when entity != previous do
    case Catalog.resource_builder(Catalog.entity(entity).id) do
      %{sorts: [default | _] = sorts} ->
        if Map.get(next, "sort_field") in sorts,
          do: next,
          else: Map.merge(next, %{"sort_field" => default, "sort_dir" => "desc"})

      nil ->
        next
    end
  end

  defp reset_resource_sort(next, _state), do: next

  @doc """
  Active query mode for builder composition: `:downsample` when `bucket` is set,
  otherwise `:row`. Stats-mode builder support is not wired yet.
  """
  def mode(%{} = state) do
    bucket =
      state
      |> Map.get("bucket", "")
      |> safe_to_string()
      |> String.trim()

    if bucket == "", do: :row, else: :downsample
  end

  def mode(_), do: :row

  @doc """
  Filter field options for the current builder state (mode-aware).
  Returns a list, or `nil` when the entity does not constrain fields.
  """
  def filter_fields_for(%{"context" => "resource", "entity" => entity}), do: Catalog.resource_builder(entity).filters

  def filter_fields_for(%{} = state) do
    entity = Map.get(state, "entity", "devices")
    Catalog.filter_fields(entity, mode(state))
  end

  def filter_fields_for(_), do: nil

  def filter_ops_for(%{"context" => "resource"}, _field), do: Catalog.resource_filter_ops()
  def filter_ops_for(state, field), do: Catalog.filter_ops(Map.get(state, "entity", "devices"), field)

  def sort_fields_for(%{"context" => "resource", "entity" => entity}), do: Catalog.resource_builder(entity).sorts
  def sort_fields_for(_), do: nil

  def parse(query) when is_binary(query) do
    tokens =
      query
      |> String.trim()
      |> tokenize()

    with {:ok, context, tokens} <- split_context(tokens),
         {:ok, parts} <- parse_tokens(tokens),
         :ok <- reject_unknown_tokens(tokens, parts),
         :ok <- validate_filter_fields(parts.entity, parts.filters),
         :ok <- validate_non_list_fields(parts.entity, parts.filters),
         :ok <- reject_unsupported_lists(parts.filters),
         :ok <-
           validate_downsample(
             parts.entity,
             parts.bucket,
             parts.agg,
             parts.value_field,
             parts.series
           ) do
      case normalize_state_meta(%{
             "entity" => parts.entity,
             "context" => context,
             "time" => parts.time,
             "bucket" => parts.bucket,
             "agg" => parts.agg,
             "value_field" => parts.value_field,
             "series" => parts.series,
             "sort_field" => parts.sort_field,
             "sort_dir" => parts.sort_dir,
             "limit" => parts.limit,
             "filters" => parts.filters
           }) do
        {state, []} -> validate_context_round_trip(context, query, state)
        {_state, stripped} -> {:error, {:unsupported_mode_filter_fields, stripped}}
      end
    end
  end

  def parse(_), do: {:error, :invalid_query}

  def with_time_range(query, time_range, opts \\ []) when is_binary(query) and is_binary(time_range) do
    tokens = tokenize(query)
    bucket = Keyword.get(opts, :bucket)
    replace_bucket? = is_binary(bucket) and Enum.any?(tokens, &(token_key(&1) == "bucket"))

    tokens =
      Enum.reject(tokens, fn token ->
        token_key(token) in ["time", "timeframe"] or
          (replace_bucket? and token_key(token) == "bucket")
      end)

    tokens = tokens ++ ["time:#{time_range}"]
    tokens = if replace_bucket?, do: tokens ++ ["bucket:#{bucket}"], else: tokens
    Enum.join(tokens, " ")
  end

  defp token_key(token), do: token |> String.trim_leading("!") |> String.split(":", parts: 2) |> hd() |> String.downcase()

  @doc """
  Splits an SRQL query into tokens on whitespace outside double quotes. A list that
  follows a field's colon is one token up to its closing delimiter, and inside it
  single quotes group text as well.
  """
  @spec tokenize(String.t()) :: [String.t()]
  def tokenize(""), do: []

  def tokenize(query) when is_binary(query) do
    {tokens_rev, current, _quote, _depth, _escaped} =
      query
      |> String.graphemes()
      |> Enum.reduce({[], "", nil, 0, false}, &tokenize_char/2)

    tokens_rev
    |> finalize_tokens(current)
    |> Enum.reverse()
  end

  defp tokenize_char(ch, {tokens_rev, current, quote, depth, true}), do: {tokens_rev, current <> ch, quote, depth, false}

  defp tokenize_char("\\", {tokens_rev, current, quote, depth, false}),
    do: {tokens_rev, current <> "\\", quote, depth, true}

  defp tokenize_char(ch, {tokens_rev, current, quote, depth, false}) when is_binary(quote),
    do: {tokens_rev, current <> ch, if(ch == quote, do: nil, else: quote), depth, false}

  defp tokenize_char(ch, {tokens_rev, current, nil, depth, false}) do
    cond do
      ch == "\"" or (ch == "'" and depth > 0) ->
        {tokens_rev, current <> ch, ch, depth, false}

      ch in ["(", "["] and (depth > 0 or list_start?(current)) ->
        {tokens_rev, current <> ch, nil, depth + 1, false}

      ch in [")", "]"] and depth > 0 ->
        {tokens_rev, current <> ch, nil, depth - 1, false}

      depth == 0 and String.match?(ch, ~r/\s/) ->
        {push_token(tokens_rev, current), "", nil, 0, false}

      true ->
        {tokens_rev, current <> ch, nil, depth, false}
    end
  end

  defp list_start?(current), do: String.match?(current, ~r/^!?[^\s:]+:$/)

  defp push_token(tokens_rev, ""), do: tokens_rev
  defp push_token(tokens_rev, current), do: [current | tokens_rev]
  defp finalize_tokens(tokens_rev, ""), do: tokens_rev
  defp finalize_tokens(tokens_rev, current), do: [current | tokens_rev]

  defp normalize_state_meta(%{} = state) do
    entity =
      state
      |> Map.get("entity", "devices")
      |> safe_to_string()
      |> String.trim()
      |> case do
        "" -> "devices"
        value -> value
      end

    config = Catalog.entity(entity)

    sort_dir =
      case Map.get(state, "sort_dir") do
        "asc" -> "asc"
        _ -> "desc"
      end

    bucket = normalize_bucket(config, Map.get(state, "bucket"))
    agg = normalize_agg(config, Map.get(state, "agg"))
    value_field = normalize_value_field(config, Map.get(state, "value_field"))
    series = normalize_series_field(config, Map.get(state, "series"))

    time =
      state
      |> Map.get("time", "")
      |> normalize_time()
      |> ensure_downsample_time(config, bucket)

    mode = if bucket == "", do: :row, else: :downsample
    raw_filters = normalize_filters(entity, Map.get(state, "filters", []))
    {filters, stripped} = apply_mode_filter_allowlist(entity, mode, raw_filters)

    normalized = %{
      "entity" => config.id,
      "time" => time,
      "bucket" => bucket,
      "agg" => agg,
      "value_field" => value_field,
      "series" => series,
      "sort_field" => normalize_sort_field(entity, Map.get(state, "sort_field")),
      "sort_dir" => sort_dir,
      "limit" => normalize_limit(Map.get(state, "limit", 100)),
      "filters" => filters
    }

    if Map.get(state, "context") == "resource" and resource_context_supported?(normalized) do
      {Map.put(normalized, "context", "resource"), stripped}
    else
      {normalized, stripped}
    end
  end

  @doc """
  Whether the builder can show this row state under `context:resource`:
  the source supports it, its sort is one the context builder offers, and
  every filter is an editable field whose value serializes literally.
  """
  def resource_context_supported?(%{"entity" => entity, "filters" => filters} = state) do
    case Catalog.resource_builder(entity) do
      %{filters: fields, sorts: sorts} ->
        set = Enum.reject(filters, &(String.trim(&1["value"]) == ""))

        mode(state) == :row and state["sort_field"] in sorts and
          Enum.all?(filters, &(&1["field"] in fields and literal_value?(&1))) and
          Enum.uniq_by(set, & &1["field"]) == set

      nil ->
        false
    end
  end

  def resource_context_supported?(_), do: false

  @doc """
  Whether `state` builds exactly the tokens of `query`, so the builder shows
  the draft without dropping or rewriting any part of it.
  """
  def represents?(%{} = state, query) when is_binary(query) do
    Enum.sort(tokenize(String.trim(query))) == Enum.sort(tokenize(build(state)))
  end

  def represents?(_state, _query), do: false

  @doc """
  Whether the builder may offer `context:resource` for `draft`: the state is
  already projected, or it is a supported plain state that shows the draft losslessly.
  """
  def resource_context_available?(%{"context" => "resource"}, _draft), do: true

  def resource_context_available?(state, draft), do: resource_context_supported?(state) and represents?(state, draft)

  defp literal_value?(%{"op" => op, "value" => value}) do
    op in Catalog.resource_filter_ops() and value == String.trim(value) and
      String.match?(value, ~r/^[A-Za-z0-9 _.\/@-]*$/) and
      (op in ~w(equals not_equals) or not String.contains?(value, "_"))
  end

  @doc """
  Whether `next` would lose a resource context the user kept selected on the
  same source. Such an edit is not representable and is rejected whole.
  """
  def drops_resource_context?(%{"context" => "resource", "entity" => entity}, %{"entity" => entity} = next, params) do
    next["context"] != "resource" and Map.get(stringify_map(params), "context", "resource") == "resource"
  end

  def drops_resource_context?(_previous, _next, _params), do: false

  defp maybe_add_context(tokens, %{"context" => "resource"}, entity, :row) do
    if Catalog.resource_source?(entity), do: tokens ++ ["context:resource"], else: tokens
  end

  defp maybe_add_context(tokens, _, _, _), do: tokens

  defp validate_context_round_trip("resource", query, state) do
    if represents?(state, query), do: {:ok, state}, else: {:error, :unsupported_context_shape}
  end

  defp validate_context_round_trip(_, _, state), do: {:ok, state}

  defp split_context(tokens) do
    case Enum.split_with(tokens, &(token_key(&1) == "context")) do
      {[], _} -> {:ok, nil, tokens}
      {["context:resource"], rest} -> resource_tokens(rest)
      _ -> {:error, :invalid_context}
    end
  end

  defp resource_tokens(tokens) do
    with ["in:" <> source] <- Enum.filter(tokens, &(token_key(&1) == "in")),
         true <- Catalog.resource_source?(source) do
      {:ok, "resource", tokens}
    else
      _ -> {:error, :invalid_context}
    end
  end

  # Drop filters whose field is illegal for the active mode. Unrestricted
  # entities (`filter_fields` empty → nil allowlist) keep every filter.
  defp apply_mode_filter_allowlist(entity, mode, filters) when is_list(filters) do
    case Catalog.filter_fields(entity, mode) do
      nil ->
        {filters, []}

      allowed when is_list(allowed) ->
        allowed_set = MapSet.new(allowed)

        {kept, removed} =
          Enum.split_with(filters, fn filter ->
            field = filter |> Map.get("field") |> safe_to_string() |> String.trim()
            field == "" or MapSet.member?(allowed_set, field)
          end)

        stripped =
          removed
          |> Enum.map(fn filter -> filter |> Map.get("field") |> safe_to_string() end)
          |> Enum.reject(&(&1 == ""))

        # If every filter was illegal, seed one empty legal row so the UI still
        # has a place to type — matching default_state's single empty filter.
        kept =
          if kept == [] and stripped != [] do
            field = default_mode_filter_field(entity, mode, allowed)

            [
              %{
                "field" => field,
                "op" => Catalog.default_filter_op(entity, field),
                "value" => ""
              }
            ]
          else
            kept
          end

        {kept, stripped}
    end
  end

  defp apply_mode_filter_allowlist(_entity, _mode, _), do: {[], []}

  defp default_mode_filter_field(entity, _mode, allowed) when is_list(allowed) do
    config = Catalog.entity(entity)
    preferred = safe_to_string(config.default_filter_field || "")

    if preferred != "" and preferred in allowed do
      preferred
    else
      List.first(allowed) || preferred || "field"
    end
  end

  defp normalize_time(nil), do: ""

  defp normalize_time(time) when time in ["", "last_1h", "last_6h", "last_12h", "last_24h", "last_7d", "last_30d"] do
    time
  end

  # Allow absolute ranges like: time:[2026-02-07T22:50:00Z,2026-02-07T22:55:00Z]
  # These are common when clicking into time buckets in charts.
  defp normalize_time(time) when is_binary(time) do
    time = String.trim(time)

    if bracketed_time_range?(time) do
      time
    else
      ""
    end
  end

  defp normalize_time(_), do: ""

  defp bracketed_time_range?(value) when is_binary(value) do
    # Keep this intentionally permissive; SRQL parsing is the source of truth.
    String.starts_with?(value, "[") and String.ends_with?(value, "]") and
      String.contains?(value, ",")
  end

  defp normalize_bucket(%{downsample: true} = config, value) do
    candidate =
      value
      |> safe_to_string()
      |> String.trim()

    default = safe_to_string(Map.get(config, :default_bucket) || "")

    cond do
      # `default_state/2` seeds the initial chart bucket. Once a bucket is
      # explicitly cleared, preserve that row-mode choice instead of silently
      # re-enabling the default chart mode.
      candidate == "" -> ""
      Regex.match?(~r/^\d+(?:s|m|h|d)$/, candidate) -> candidate
      true -> default
    end
  end

  defp normalize_bucket(_config, _), do: ""

  defp normalize_agg(%{downsample: true} = config, value) do
    candidate =
      value
      |> safe_to_string()
      |> String.trim()
      |> String.downcase()

    default = safe_to_string(Map.get(config, :default_agg) || "avg")

    if candidate in @allowed_downsample_aggs, do: candidate, else: default
  end

  defp normalize_agg(_config, _), do: "avg"

  defp normalize_series_field(%{downsample: true} = config, value) do
    candidate =
      value
      |> safe_to_string()
      |> String.trim()

    allowed = Map.get(config, :series_fields) || Map.get(config, "series_fields")
    default = safe_to_string(Map.get(config, :default_series_field) || "")

    cond do
      candidate == "" -> default
      is_list(allowed) and candidate in allowed -> candidate
      is_nil(allowed) -> candidate
      true -> default
    end
  end

  defp normalize_series_field(_config, _), do: ""

  defp normalize_value_field(%{downsample: true} = config, value) do
    candidate = value |> safe_to_string() |> String.trim()
    allowed = Map.get(config, :value_fields) || Map.get(config, "value_fields") || []
    default = safe_to_string(Map.get(config, :default_value_field) || "")

    first = if is_list(allowed), do: List.first(allowed) || "", else: ""
    fallback = if default != "" and default in allowed, do: default, else: first

    cond do
      not is_list(allowed) or allowed == [] -> ""
      candidate in allowed -> candidate
      true -> fallback
    end
  end

  defp normalize_value_field(_config, _), do: ""

  defp ensure_downsample_time(time, %{downsample: true} = config, bucket) do
    if bucket != "" and time == "" do
      safe_to_string(config.default_time || "last_24h")
    else
      time
    end
  end

  defp ensure_downsample_time(time, _config, _bucket), do: time

  defp normalize_sort_field(entity, field) when is_binary(field) do
    field = String.trim(field)
    allowed = allowed_sort_fields(entity)

    cond do
      is_list(allowed) and Enum.member?(allowed, field) -> field
      field != "" and is_nil(allowed) -> field
      true -> default_sort_field(entity)
    end
  end

  defp normalize_sort_field(entity, _), do: default_sort_field(entity)

  defp normalize_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  defp normalize_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {value, ""} -> normalize_limit(value)
      _ -> 100
    end
  end

  defp normalize_limit(_), do: 100

  defp allowed_sort_fields(entity) do
    case Catalog.entity(entity) do
      %{id: "gateways"} ->
        ["last_seen", "gateway_id", "status", "agent_count", "checker_count"]

      %{id: "devices"} ->
        ["last_seen", "hostname", "ip", "uid", "is_available"]

      %{id: "horizon_bgp"} ->
        ["time", "kind", "level", "origin_asn", "pathsense_score"]

      _ ->
        nil
    end
  end

  defp allowed_search_fields(entity) do
    # Parse/validate against the row allowlist (superset). Mode stripping happens
    # later in normalize so freeform-illegal-for-chart fields can still parse,
    # then get dropped when the builder is in downsample mode.
    Catalog.filter_fields(entity, :row)
  end

  defp default_sort_field(entity) do
    Catalog.entity(entity).default_sort_field
  end

  defp default_search_field(entity) do
    case Catalog.entity(entity).default_filter_field do
      "" -> "field"
      value -> value
    end
  end

  defp maybe_add_time(tokens, ""), do: tokens
  defp maybe_add_time(tokens, nil), do: tokens
  defp maybe_add_time(tokens, time), do: tokens ++ ["time:#{time}"]

  defp maybe_add_downsample(tokens, entity, time, bucket, agg, value_field, series) do
    config = Catalog.entity(entity)

    cond do
      not Map.get(config, :downsample, false) ->
        tokens

      bucket |> safe_to_string() |> String.trim() == "" ->
        tokens

      time |> safe_to_string() |> String.trim() == "" ->
        tokens

      true ->
        bucket = bucket |> safe_to_string() |> String.trim()
        agg = agg |> safe_to_string() |> String.trim() |> String.downcase()
        value_field = value_field |> safe_to_string() |> String.trim()
        series = series |> safe_to_string() |> String.trim()

        tokens =
          tokens
          |> Kernel.++(["bucket:#{bucket}"])
          |> Kernel.++(if agg == "", do: [], else: ["agg:#{agg}"])
          |> Kernel.++(maybe_value_field_token(config, value_field))

        if series == "" do
          tokens
        else
          tokens ++ ["series:#{series}"]
        end
    end
  end

  defp maybe_value_field_token(config, value_field) do
    allowed = Map.get(config, :value_fields) || Map.get(config, "value_fields") || []

    if value_field != "" and is_list(allowed) and allowed != [] do
      ["value_field:#{value_field}"]
    else
      []
    end
  end

  defp maybe_add_sort(tokens, "", _dir), do: tokens
  defp maybe_add_sort(tokens, nil, _dir), do: tokens
  defp maybe_add_sort(tokens, field, dir), do: tokens ++ ["sort:#{field}:#{dir}"]

  defp maybe_add_filters(tokens, entity, filters) when is_list(filters) do
    # Group filters by field and operator type for merging
    non_list_fields = get_non_list_fields(entity)
    grouped = group_filters_for_merge(filters, non_list_fields)
    array_fields = get_array_fields(entity)

    Enum.reduce(grouped, tokens, fn filter_group, acc ->
      case build_merged_filter_token(filter_group, array_fields) do
        nil -> acc
        token -> acc ++ [token]
      end
    end)
  end

  defp get_array_fields(entity) do
    case Catalog.entity(entity) do
      %{array_fields: fields} when is_list(fields) -> fields
      _ -> []
    end
  end

  defp get_non_list_fields(entity) do
    canonical_id = Catalog.entity(entity).id
    Map.get(@non_list_fields_by_entity, canonical_id, [])
  end

  # Group filters that can be merged (same field, compatible operators, list-capable field)
  defp group_filters_for_merge(filters, non_list_fields) do
    # Separate filters into mergeable (equals/not_equals on list-capable fields) and non-mergeable
    {mergeable, non_mergeable} =
      Enum.split_with(filters, fn %{"field" => field, "op" => op} ->
        op in ["equals", "not_equals"] and
          (field |> safe_to_string() |> String.trim()) not in non_list_fields
      end)

    # Group mergeable filters by {field, op}
    merged =
      mergeable
      |> Enum.group_by(fn %{"field" => field, "op" => op} -> {field, op} end)
      |> Enum.map(fn {{field, op}, group} ->
        values = group |> Enum.map(&Map.get(&1, "value")) |> Enum.filter(&(&1 != ""))
        %{"field" => field, "op" => op, "values" => values, "allow_list" => true}
      end)

    # Non-mergeable filters stay as single-value
    singles =
      Enum.map(non_mergeable, fn %{"field" => field, "op" => op, "value" => value} ->
        allow_list = (field |> safe_to_string() |> String.trim()) not in non_list_fields
        %{"field" => field, "op" => op, "values" => [value], "allow_list" => allow_list}
      end)

    merged ++ singles
  end

  defp build_merged_filter_token(%{"field" => field, "op" => op, "values" => values} = group, array_fields) do
    field = field |> safe_to_string() |> String.trim()
    allow_list = Map.get(group, "allow_list", true)

    if field == "", do: nil, else: build_filter_by_op(field, op, values, array_fields, allow_list)
  end

  defp build_filter_by_op(field, "equals", values, _array_fields, false = _allow_list) do
    value = values |> List.first() |> safe_to_string() |> String.trim()
    if value == "", do: nil, else: build_equals_token(field, [value], false)
  end

  defp build_filter_by_op(field, "equals", values, array_fields, true = _allow_list) do
    expanded = expand_comma_values(values)
    is_array_field = field in array_fields
    build_equals_token(field, expanded, is_array_field)
  end

  defp build_filter_by_op(field, "not_equals", values, _array_fields, false = _allow_list) do
    value = values |> List.first() |> safe_to_string() |> String.trim()
    if value == "", do: nil, else: build_not_equals_token(field, [value], false)
  end

  defp build_filter_by_op(field, "not_equals", values, array_fields, true = _allow_list) do
    expanded = expand_comma_values(values)
    is_array_field = field in array_fields
    build_not_equals_token(field, expanded, is_array_field)
  end

  defp build_filter_by_op(field, "contains", values, _array_fields, _allow_list) do
    value = values |> List.first() |> safe_to_string() |> String.trim()
    if value == "", do: nil, else: "#{field}:#{escape_value("%#{value}%")}"
  end

  defp build_filter_by_op(field, "not_contains", values, _array_fields, _allow_list) do
    value = values |> List.first() |> safe_to_string() |> String.trim()
    if value == "", do: nil, else: "!#{field}:#{escape_value("%#{value}%")}"
  end

  defp build_filter_by_op(field, "gt", values, _array_fields, _allow_list) do
    build_comparison_token(field, ">", values)
  end

  defp build_filter_by_op(field, "gte", values, _array_fields, _allow_list) do
    build_comparison_token(field, ">=", values)
  end

  defp build_filter_by_op(field, "lt", values, _array_fields, _allow_list) do
    build_comparison_token(field, "<", values)
  end

  defp build_filter_by_op(field, "lte", values, _array_fields, _allow_list) do
    build_comparison_token(field, "<=", values)
  end

  defp build_filter_by_op(_field, _op, _values, _array_fields, _allow_list), do: nil

  defp build_comparison_token(field, op, values) do
    value = values |> List.first() |> safe_to_string() |> String.trim()
    if value == "", do: nil, else: "#{field}:#{op}#{escape_value(value)}"
  end

  # Expand comma-separated values into individual items (for equals/not_equals only)
  defp expand_comma_values(values) do
    values
    |> Enum.flat_map(fn v ->
      v |> safe_to_string() |> String.split(",") |> Enum.map(&String.trim/1)
    end)
    |> Enum.filter(&(&1 != ""))
  end

  defp build_equals_token(_field, [], _is_array_field), do: nil

  # For array fields, always use list syntax even for single values
  defp build_equals_token(field, [value], true = _is_array_field) do
    "#{field}:(#{escape_value(value)})"
  end

  defp build_equals_token(field, [value], false = _is_array_field) do
    "#{field}:#{escape_value(value)}"
  end

  defp build_equals_token(field, values, _is_array_field) do
    escaped = Enum.map(values, &escape_value/1)
    "#{field}:(#{Enum.join(escaped, ",")})"
  end

  defp build_not_equals_token(_field, [], _is_array_field), do: nil

  # For array fields, always use list syntax even for single values
  defp build_not_equals_token(field, [value], true = _is_array_field) do
    "!#{field}:(#{escape_value(value)})"
  end

  defp build_not_equals_token(field, [value], false = _is_array_field) do
    "!#{field}:#{escape_value(value)}"
  end

  defp build_not_equals_token(field, values, _is_array_field) do
    escaped = Enum.map(values, &escape_value/1)
    "!#{field}:(#{Enum.join(escaped, ",")})"
  end

  defp escape_value(value) do
    if String.match?(value, ~r/\s/) do
      escaped = value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
      "\"#{escaped}\""
    else
      value
    end
  end

  defp stringify_map(%{} = map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp parse_tokens(tokens) do
    parts = %{
      entity: nil,
      time: "",
      bucket: "",
      agg: "avg",
      value_field: "",
      series: "",
      sort_field: nil,
      sort_dir: "desc",
      limit: 100,
      filters: []
    }

    tokens
    |> Enum.reduce_while({:ok, parts}, fn token, {:ok, acc} ->
      case parse_token(token, acc) do
        {:ok, updated} -> {:cont, {:ok, updated}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, %{entity: nil}} ->
        {:error, :missing_entity}

      {:ok, %{sort_field: nil} = parts} ->
        {:ok, %{parts | sort_field: default_sort_field(parts.entity)}}

      other ->
        other
    end
  end

  defp parse_token(token, acc) do
    case parse_known_token(token, acc) do
      {:ok, updated} -> {:ok, updated}
      :unknown -> parse_filter_token(token, acc)
    end
  end

  defp parse_known_token(token, acc) do
    cond do
      String.starts_with?(token, "in:") ->
        entity = String.replace_prefix(token, "in:", "")
        {:ok, %{acc | entity: entity}}

      String.starts_with?(token, "time:") ->
        time = String.replace_prefix(token, "time:", "")
        {:ok, %{acc | time: time}}

      String.starts_with?(token, "bucket:") ->
        bucket = String.replace_prefix(token, "bucket:", "")
        {:ok, %{acc | bucket: bucket}}

      String.starts_with?(token, "agg:") ->
        agg = String.replace_prefix(token, "agg:", "")
        {:ok, %{acc | agg: agg}}

      String.starts_with?(token, "value_field:") ->
        value_field = String.replace_prefix(token, "value_field:", "")
        {:ok, %{acc | value_field: value_field}}

      String.starts_with?(token, "series:") ->
        series = String.replace_prefix(token, "series:", "")
        {:ok, %{acc | series: series}}

      String.starts_with?(token, "sort:") ->
        parse_sort_token(token, acc)

      String.starts_with?(token, "limit:") ->
        limit = String.replace_prefix(token, "limit:", "")
        {:ok, %{acc | limit: normalize_limit(limit)}}

      true ->
        :unknown
    end
  end

  defp parse_sort_token(token, acc) do
    sort = String.replace_prefix(token, "sort:", "")

    case String.split(sort, ":", parts: 2) do
      [field, dir] -> {:ok, %{acc | sort_field: field, sort_dir: dir}}
      _ -> {:error, :invalid_sort}
    end
  end

  defp parse_filter_token(token, acc) do
    case String.split(token, ":", parts: 2) do
      [field, value] ->
        {field, negated} = parse_filter_field(field)
        raw_value = String.trim(value)
        list = list_kind(raw_value)

        case parse_filter_value(negated, raw_value, list, String.downcase(field)) do
          {:ok, op, final_value} ->
            filter = %{
              "field" => String.downcase(field),
              "op" => op,
              "value" => final_value,
              "list" => list
            }

            {:ok, %{acc | filters: acc.filters ++ [filter]}}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :invalid_token}
    end
  end

  defp list_kind("(" <> rest) do
    case read_list_items(String.graphemes(rest), "", [], false) do
      {:ok, items} -> if Enum.all?(items, &editable_list_item?/1), do: :editable, else: :unsupported
      :error -> :unsupported
    end
  end

  defp list_kind("[" <> _rest), do: :unsupported
  defp list_kind(_value), do: nil

  defp read_list_items([")"], current, items, false), do: {:ok, Enum.reverse([current | items])}
  defp read_list_items([], _current, _items, _quoted), do: :error
  defp read_list_items(["\\" | _rest], _current, _items, _quoted), do: :error

  defp read_list_items(["\"" | rest], current, items, quoted),
    do: read_list_items(rest, current <> "\"", items, not quoted)

  defp read_list_items([ch | rest], current, items, true), do: read_list_items(rest, current <> ch, items, true)
  defp read_list_items(["," | rest], current, items, false), do: read_list_items(rest, "", [current | items], false)
  defp read_list_items([ch | _rest], _current, _items, false) when ch in ["'", "(", ")", "[", "]"], do: :error
  defp read_list_items([ch | rest], current, items, false), do: read_list_items(rest, current <> ch, items, false)

  defp editable_list_item?(item) do
    value =
      case item do
        "\"" <> quoted -> if String.ends_with?(quoted, "\""), do: String.slice(quoted, 0..-2//1)
        unquoted -> unquoted
      end

    is_binary(value) and value != "" and not String.contains?(value, "\"") and
      not String.match?(value, ~r/[\s%,]/u) and not String.starts_with?(value, ["<", ">"])
  end

  defp unwrap_contains_like("%" <> rest) do
    if String.ends_with?(rest, "%") do
      inner = binary_part(rest, 0, byte_size(rest) - 1)
      if inner == "", do: :error, else: {:ok, String.replace(inner, "\\ ", " ")}
    else
      :error
    end
  end

  defp unwrap_contains_like(_value), do: :error

  defp parse_filter_field(field) when is_binary(field) do
    field = String.trim(field)

    if String.starts_with?(field, "!") do
      {String.replace_prefix(field, "!", ""), true}
    else
      {field, false}
    end
  end

  defp parse_filter_value(negated, raw_value, list, field) do
    value = maybe_unquote(raw_value)

    cond do
      list != nil ->
        op = if negated, do: "not_equals", else: "equals"
        {:ok, op, String.slice(raw_value, 1..-2//1)}

      String.starts_with?(value, ">=") ->
        if negated,
          do: {:error, :invalid_filter},
          else: {:ok, "gte", String.replace_prefix(value, ">=", "")}

      String.starts_with?(value, "<=") ->
        if negated,
          do: {:error, :invalid_filter},
          else: {:ok, "lte", String.replace_prefix(value, "<=", "")}

      String.starts_with?(value, ">") ->
        if negated,
          do: {:error, :invalid_filter},
          else: {:ok, "gt", String.replace_prefix(value, ">", "")}

      String.starts_with?(value, "<") ->
        if negated,
          do: {:error, :invalid_filter},
          else: {:ok, "lt", String.replace_prefix(value, "<", "")}

      field != "search" and String.contains?(value, "%") ->
        case unwrap_contains_like(value) do
          {:ok, unwrapped} ->
            op = if negated, do: "not_contains", else: "contains"
            {:ok, op, unwrapped}

          :error ->
            {:error, :unsupported_wildcard}
        end

      true ->
        op = if negated, do: "not_equals", else: "equals"
        {:ok, op, String.replace(value, "\\ ", " ")}
    end
  end

  defp maybe_unquote("\"" <> value) do
    if String.ends_with?(value, "\"") do
      String.trim_trailing(value, "\"")
    else
      "\"" <> value
    end
  end

  defp maybe_unquote(value), do: value

  defp reject_unknown_tokens(tokens, parts) do
    known_prefixes = [
      "in:",
      "time:",
      "bucket:",
      "agg:",
      "value_field:",
      "series:",
      "sort:",
      "limit:"
    ]

    unknown =
      Enum.reject(tokens, fn token ->
        Enum.any?(known_prefixes, &String.starts_with?(token, &1)) or
          Enum.any?(parts.filters, fn %{"field" => field} ->
            String.starts_with?(token, field <> ":") or
              String.starts_with?(token, "!" <> field <> ":")
          end)
      end)

    if unknown == [], do: :ok, else: {:error, {:unsupported_tokens, unknown}}
  end

  defp validate_downsample(entity, bucket, agg, value_field, series) do
    config = Catalog.entity(entity)

    if Map.get(config, :downsample, false) do
      validate_downsample_fields(config, bucket, agg, value_field, series)
    else
      validate_downsample_unsupported(bucket)
    end
  end

  defp validate_downsample_fields(config, bucket, agg, value_field, series) do
    bucket = bucket |> safe_to_string() |> String.trim()
    agg = agg |> safe_to_string() |> String.trim() |> String.downcase()
    value_field = value_field |> safe_to_string() |> String.trim()
    series = series |> safe_to_string() |> String.trim()

    cond do
      bucket == "" ->
        :ok

      not valid_bucket?(bucket) ->
        {:error, {:invalid_bucket, bucket}}

      agg != "" and agg not in @allowed_downsample_aggs ->
        {:error, {:invalid_agg, agg}}

      true ->
        with :ok <- validate_downsample_value_field(config, value_field) do
          validate_downsample_series(config, series)
        end
    end
  end

  defp validate_downsample_value_field(config, value_field) do
    allowed = Map.get(config, :value_fields) || Map.get(config, "value_fields")

    cond do
      value_field == "" ->
        :ok

      is_list(allowed) and allowed != [] and value_field not in allowed ->
        {:error, {:unsupported_value_field, value_field}}

      true ->
        :ok
    end
  end

  defp validate_downsample_series(config, series) do
    allowed = Map.get(config, :series_fields) || Map.get(config, "series_fields")

    if series != "" and is_list(allowed) and series not in allowed do
      {:error, {:unsupported_series_field, series}}
    else
      :ok
    end
  end

  defp validate_downsample_unsupported(bucket) do
    if bucket |> safe_to_string() |> String.trim() == "" do
      :ok
    else
      {:error, :downsample_not_supported}
    end
  end

  defp valid_bucket?(bucket) do
    Regex.match?(~r/^\d+(?:s|m|h|d)$/, bucket)
  end

  defp validate_filter_fields(entity, filters) when entity in ["devices", "gateways"] do
    allowed = allowed_search_fields(entity)

    invalid = invalid_filter_fields(filters, allowed)

    if invalid == [], do: :ok, else: {:error, {:unsupported_filter_fields, invalid}}
  end

  defp validate_filter_fields(entity, filters) do
    case allowed_search_fields(entity) do
      nil ->
        if entity == "" do
          {:error, :missing_entity}
        else
          _ = filters
          :ok
        end

      allowed ->
        invalid = invalid_filter_fields(filters, allowed)

        if invalid == [], do: :ok, else: {:error, {:unsupported_filter_fields, invalid}}
    end
  end

  defp invalid_filter_fields(filters, allowed) do
    filters
    |> Enum.map(&Map.get(&1, "field"))
    |> Enum.reject(fn field -> is_nil(field) or field in allowed end)
  end

  defp validate_non_list_fields(entity, filters) do
    non_list_fields = get_non_list_fields(entity)

    invalid? =
      Enum.any?(filters, fn filter ->
        Map.get(filter, "list") != nil and Map.get(filter, "field") in non_list_fields
      end)

    if invalid?, do: {:error, :invalid_filter}, else: :ok
  end

  defp reject_unsupported_lists(filters) do
    if Enum.any?(filters, &(Map.get(&1, "list") == :unsupported)),
      do: {:error, :unsupported_list},
      else: :ok
  end

  defp normalize_filters(entity, filters) when is_list(filters) do
    Enum.map(filters, fn
      %{"field" => field, "op" => op, "value" => value} ->
        build_normalized_filter(entity, field, op, value)

      %{} = other ->
        build_normalized_filter(
          entity,
          Map.get(other, "field"),
          Map.get(other, "op"),
          Map.get(other, "value", "")
        )

      other ->
        build_normalized_filter(entity, default_search_field(entity), nil, other)
    end)
  end

  defp normalize_filters(entity, %{} = filters_by_index) do
    filters_by_index
    |> filters_list()
    |> then(&normalize_filters(entity, &1))
  end

  defp normalize_filters(entity, _), do: normalize_filters(entity, [])

  defp filters_list(filters) when is_list(filters), do: filters

  defp filters_list(%{} = filters_by_index) do
    filters_by_index
    |> Enum.sort_by(fn {k, _} ->
      case Integer.parse(to_string(k)) do
        {i, ""} -> i
        _ -> 0
      end
    end)
    |> Enum.map(fn {_k, v} -> v end)
  end

  defp filters_list(_), do: []

  defp build_normalized_filter(entity, field, op, value) do
    field = normalize_filter_field(entity, field)

    %{
      "field" => field,
      "op" => normalize_filter_op(entity, field, op),
      "value" => safe_to_string(value)
    }
  end

  defp normalize_filter_field(entity, field) when is_binary(field) do
    field = String.trim(field)

    allowed = allowed_search_fields(entity)

    cond do
      is_list(allowed) and Enum.member?(allowed, field) -> field
      field != "" and is_nil(allowed) -> field
      true -> default_search_field(entity)
    end
  end

  defp normalize_filter_field(entity, _), do: default_search_field(entity)

  defp normalize_filter_op(entity, field, op) do
    cond do
      field in Catalog.exact_fields(entity) or field in boolean_fields(entity) ->
        normalize_exact_filter_op(op)

      op in @allowed_filter_ops ->
        op

      true ->
        Catalog.default_filter_op(entity, field)
    end
  end

  defp boolean_fields(entity) do
    entity |> Catalog.entity() |> Map.get(:boolean_fields, [])
  end

  defp normalize_exact_filter_op(op) when op in ["not_equals", "not_contains"], do: "not_equals"
  defp normalize_exact_filter_op(_op), do: "equals"

  defp safe_to_string(nil), do: ""
  defp safe_to_string(value) when is_binary(value), do: value
  defp safe_to_string(value) when is_integer(value), do: Integer.to_string(value)
  defp safe_to_string(value) when is_float(value), do: :erlang.float_to_binary(value)
  defp safe_to_string(value) when is_atom(value), do: Atom.to_string(value)

  defp safe_to_string(value) when is_list(value) do
    if Enum.all?(value, &is_integer/1) do
      to_string(value)
    else
      inspect(value)
    end
  end

  defp safe_to_string(value), do: inspect(value)
end
