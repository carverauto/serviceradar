defmodule ServiceRadarWebNG.SRQL.Results do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.EventDocuments
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.TelemetryWriter.Settings
  alias ServiceRadarSRQL.Redaction
  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNG.SRQL.Native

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

  def response(translation, %Postgrex.Result{columns: columns} = result, results) do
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
  def warehouse_shape(query, mode) when is_binary(query) and mode in ["starrocks", "starrocks_raw"] do
    entity = EntityAccess.extract_entity(query)
    &EventDocuments.decode_rows(&1, entity)
  end

  def warehouse_shape(_query, _mode), do: & &1

  def encode_result_arrow(%Postgrex.Result{columns: columns, rows: rows}, query, shape) do
    row_maps = columns |> build_arrow_rows(rows) |> shape.()

    with {:ok, row_maps} <- redact(row_maps, %{"_query" => query}),
         {:ok, rows_json} <- Jason.encode(row_maps) do
      Native.encode_arrow_json(columns, rows_json)
    end
  end

  def redact(rows, translation) do
    policy = default_redaction_policy()
    # Trap communities are always private, even if general masking is off.
    # Apply this before policy matching can hide only the first word.
    masked = Enum.map(rows, &SecretRedaction.redact_snmp_trap/1)
    Redaction.redact_rows(masked, Map.get(translation, "_query"), policy)
  end

  defp default_redaction_policy do
    Application.get_env(:serviceradar_web_ng, :srql_redaction_policy, &Settings.redaction_policy/0)
  end

  def build_arrow_rows(columns, rows) do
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

  def extract_viz(translation) do
    case Map.get(translation, "viz") do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  def build_pagination(translation, %Postgrex.Result{} = result) do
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
end
