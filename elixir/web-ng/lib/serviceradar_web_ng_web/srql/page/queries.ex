defmodule ServiceRadarWebNGWeb.SRQL.Page.Queries do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadarWebNG.SRQL.Provider
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page.Parameters

  @srql_control_fields ~w(in limit sort time bucket agg value_field series stats group by)

  def shortcut_query(query) do
    cond do
      not bare_device_search?(query) ->
        query

      ipv4_address?(query) ->
        ~s(in:devices ip:"#{escape_shortcut_value(query)}")

      hostname?(query) ->
        ~s(in:devices hostname:"#{escape_shortcut_value(query)}")

      true ->
        query
    end
  end

  defp bare_device_search?(query) when is_binary(query) do
    query != "" and not String.contains?(query, [":", " ", "\t", "\n", "\r"])
  end

  defp bare_device_search?(_query), do: false

  defp ipv4_address?(query) do
    case :inet.parse_address(to_charlist(query)) do
      {:ok, {a, b, c, d}} when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255 ->
        true

      _ ->
        false
    end
  end

  defp hostname?(query) do
    String.match?(query, ~r/^[A-Za-z0-9][A-Za-z0-9_.-]{0,252}$/)
  end

  defp escape_shortcut_value(value) do
    value
    |> to_string()
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  def route_for_query(query, fallback_path) when is_binary(query) do
    {path, _params} = route_target_for_query(query, fallback_path)
    path
  end

  def route_for_query(_query, fallback_path), do: fallback_path

  def route_target_for_query(query, fallback_path) when is_binary(query) do
    shape = query_shape(query)

    case entity_from_query(query) do
      nil ->
        {fallback_path, %{}}

      raw_entity ->
        normalized = normalize_entity_token(raw_entity)
        config = Catalog.entity(normalized)
        supported = Catalog.supported_shapes(config)

        if shape != :rows and shape not in supported do
          {"/explore", %{}}
        else
          route_target_for_entity(normalized, fallback_path)
        end
    end
  end

  def route_target_for_query(_query, fallback_path), do: {fallback_path, %{}}

  @doc """
  Classifies an SRQL query string into `:stats`, `:downsample`, or `:rows`
  based on top-level control tokens outside quoted strings.
  """
  @spec query_shape(String.t() | nil) :: :stats | :downsample | :rows
  def query_shape(query) when is_binary(query) do
    tokens = tokenize_query(query)

    cond do
      Enum.any?(tokens, &token_has_prefix?(&1, "stats:")) -> :stats
      Enum.any?(tokens, &token_has_prefix?(&1, "bucket:")) -> :downsample
      Enum.any?(tokens, &token_has_prefix?(&1, "agg:")) -> :downsample
      true -> :rows
    end
  end

  def query_shape(_), do: :rows

  defp normalize_entity_token(raw) do
    raw
    |> String.trim()
    |> String.trim("\"")
    |> String.trim("'")
    |> String.downcase()
  end

  defp token_has_prefix?(token, prefix) when is_binary(token) do
    String.starts_with?(String.downcase(token), prefix)
  end

  def route_target_for_entity(entity, fallback_path) when is_binary(entity) do
    normalized = normalize_entity_token(entity)
    config = Catalog.entity(normalized)
    route = Map.get(config, :route)

    # Blank routes fall back to `/explore` for recognized entities (including
    # provider-backed entities like `cases`/`recommendations`) so queries are
    # never trapped on an unrelated page; unknown strings keep `fallback_path`.
    path =
      cond do
        is_binary(route) and String.trim(route) != "" ->
          route

        Provider.entity?(normalized) ->
          "/explore"

        true ->
          fallback_path
      end

    {
      path,
      config |> Map.get(:route_params, %{}) |> Parameters.normalize_extra_params()
    }
  end

  def route_target_for_entity(_entity, fallback_path), do: {fallback_path, %{}}

  def sanitize_query(query) when is_binary(query) do
    if Provider.entity?(Readers.entity_for_query(query)) do
      query
    else
      tokens = tokenize_query(query)
      entity = entity_from_tokens(tokens)

      tokens
      |> Enum.reject(&invalid_entity_filter_token?(&1, entity))
      |> Enum.join(" ")
    end
  end

  def sanitize_query(query), do: query

  def tokenize_query(query) when is_binary(query) do
    {tokens_rev, current, _in_quotes, _escaped} =
      query
      |> String.trim()
      |> String.graphemes()
      |> Enum.reduce({[], "", false, false}, fn ch, {tokens_rev, current, in_quotes, escaped} ->
        cond do
          escaped ->
            {tokens_rev, current <> ch, in_quotes, false}

          ch == "\\" ->
            {tokens_rev, current <> ch, in_quotes, true}

          ch == "\"" ->
            {tokens_rev, current <> ch, not in_quotes, false}

          String.match?(ch, ~r/\s/) and not in_quotes ->
            push_query_token(tokens_rev, current, in_quotes)

          true ->
            {tokens_rev, current <> ch, in_quotes, false}
        end
      end)

    tokens_rev
    |> finalize_query_tokens(current)
    |> Enum.reverse()
  end

  defp push_query_token(tokens_rev, "", in_quotes), do: {tokens_rev, "", in_quotes, false}
  defp push_query_token(tokens_rev, current, in_quotes), do: {[current | tokens_rev], "", in_quotes, false}
  defp finalize_query_tokens(tokens_rev, ""), do: tokens_rev
  defp finalize_query_tokens(tokens_rev, current), do: [current | tokens_rev]

  def entity_from_tokens(tokens) when is_list(tokens) do
    Enum.find_value(tokens, "devices", fn
      "in:" <> entity when entity != "" -> entity
      _ -> nil
    end)
  end

  def entity_from_query(query) when is_binary(query) do
    Enum.find_value(tokenize_query(query), fn token ->
      case String.split(token, ":", parts: 2) do
        [key, entity] when entity != "" ->
          if String.downcase(key) == "in", do: String.trim(entity, "\"'")

        _ ->
          nil
      end
    end)
  end

  defp invalid_entity_filter_token?(token, entity) when is_binary(token) do
    case token_field(token) do
      nil ->
        false

      field ->
        not dynamic_tag_or_metadata_field?(field) and
          field not in @srql_control_fields and
          field in known_catalog_filter_fields() and
          field not in allowed_entity_filter_fields(entity)
    end
  end

  defp invalid_entity_filter_token?(_token, _entity), do: false

  defp dynamic_tag_or_metadata_field?(field) when is_binary(field) do
    down = String.downcase(field)
    String.starts_with?(down, "tags.") or String.starts_with?(down, "metadata.")
  end

  defp token_field("!" <> token), do: token_field(token)

  defp token_field(token) when is_binary(token) do
    case String.split(token, ":", parts: 2) do
      [field, _value] when field != "" -> field
      _ -> nil
    end
  end

  defp allowed_entity_filter_fields(entity) do
    config = Catalog.entity(entity)

    config
    |> catalog_filter_fields()
    |> Enum.uniq()
  end

  defp known_catalog_filter_fields do
    Catalog.entities()
    |> Enum.flat_map(&catalog_filter_fields/1)
    |> Enum.uniq()
  end

  defp catalog_filter_fields(config) when is_map(config) do
    [
      Map.get(config, :filter_fields, []),
      Map.get(config, :filter_fields_downsample, []),
      Map.get(config, :boolean_fields, []),
      Map.get(config, :array_fields, []),
      Map.get(config, :numeric_fields, []),
      Map.get(config, :series_fields, []),
      Map.get(config, :stats_fields, []),
      Map.get(config, :value_fields, [])
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  def mode_strip_notice([], _mode), do: nil

  def mode_strip_notice(fields, mode) when is_list(fields) do
    names = fields |> Enum.uniq() |> Enum.join(", ")

    count = length(fields)

    noun = if count == 1, do: "filter", else: "filters"
    context = if mode == :downsample, do: "chart mode", else: "the current query mode"

    "Removed #{count} #{noun} not available in #{context}: #{names}"
  end
end
