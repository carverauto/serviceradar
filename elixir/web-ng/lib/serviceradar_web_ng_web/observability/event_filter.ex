defmodule ServiceRadarWebNGWeb.Observability.EventFilter do
  @moduledoc """
  Reads and rewrites `log_name:` and `log_provider:` filters on an `in:events`
  SRQL query so the Observability Events filter modal stays 100% SRQL-driven.

  Reuses `ServiceRadarWebNGWeb.Observability.ServiceFilter.tokenize/1` so token
  boundaries, quoting, and escaping stay identical across Observability panes.
  """

  alias ServiceRadarWebNGWeb.Observability.ServiceFilter

  @supported_fields ~w(log_name log_provider)
  @max_selection 20

  @type parsed :: :none | {:exact, [String.t()]} | {:wildcard, String.t()} | :unsupported

  @doc "Supported event facet fields managed by the filter picker."
  @spec supported_fields() :: [String.t()]
  def supported_fields, do: @supported_fields

  @doc "Maximum number of values selectable per facet."
  @spec max_selection() :: pos_integer()
  def max_selection, do: @max_selection

  @doc "Parse the positive `field:` filter out of an SRQL query."
  @spec parse(String.t() | nil, String.t()) :: parsed()
  def parse(query, field) when is_binary(query) and field in @supported_fields do
    case query |> ServiceFilter.tokenize() |> Enum.filter(&field_token?(&1, field)) do
      [] -> :none
      [token] -> token |> token_value() |> classify()
      _several -> :unsupported
    end
  end

  def parse(_query, _field), do: :none

  @doc "Exact selected values for `field`, or `[]` when unset or non-exact."
  @spec selected_values(String.t() | nil, String.t()) :: [String.t()]
  def selected_values(query, field) do
    case parse(query, field) do
      {:exact, values} -> values
      _other -> []
    end
  end

  @doc "Remove every positive `field:` token from `query`, preserving all other tokens."
  @spec strip(String.t() | nil, String.t()) :: String.t()
  def strip(query, field) when is_binary(query) and field in @supported_fields do
    query
    |> ServiceFilter.tokenize()
    |> Enum.reject(&field_token?(&1, field))
    |> Enum.join(" ")
  end

  def strip(query, _field) when is_binary(query), do: query
  def strip(_query, _field), do: ""

  @doc "Remove all picker-managed positive event filter tokens (`log_name:` and `log_provider:`)."
  @spec strip_all(String.t() | nil) :: String.t()
  def strip_all(query) do
    Enum.reduce(@supported_fields, query || "", fn field, acc -> strip(acc, field) end)
  end

  @doc """
  Replace the positive `field:` filter in `query` with `values`.
  An empty list removes the filter while preserving every other SRQL token.
  """
  @spec put(String.t() | nil, String.t(), [String.t()]) :: String.t()
  def put(query, field, values) when field in @supported_fields and is_list(values) do
    stripped = strip(query, field)

    case token(field, values) do
      nil -> stripped
      tok when stripped == "" -> tok
      tok -> stripped <> " " <> tok
    end
  end

  @doc "Build an exact SRQL filter token for `field` and `values`, or nil if empty."
  @spec token(String.t(), [String.t()]) :: String.t() | nil
  def token(field, values) when field in @supported_fields and is_list(values) do
    case ServiceFilter.normalize_names(values) do
      [] ->
        nil

      [single] ->
        if scalar_safe?(single) do
          ~s|#{field}:"#{escape_value(single)}"|
        else
          list_token(field, [single])
        end

      several ->
        list_token(field, several)
    end
  end

  @doc "Short trigger label reflecting active `log_name` / `log_provider` filters."
  @spec trigger_label(String.t() | nil) :: String.t()
  def trigger_label(query) do
    names = parse(query, "log_name")
    providers = parse(query, "log_provider")

    case {names, providers} do
      {:none, :none} ->
        "All events"

      {{:exact, [one]}, :none} ->
        one

      {:none, {:exact, [one]}} ->
        one

      {{:wildcard, pattern}, :none} ->
        pattern

      {:none, {:wildcard, pattern}} ->
        pattern

      _ ->
        count = selected_count(names) + selected_count(providers)
        if count > 0, do: "#{count} event filters", else: "Custom event filter"
    end
  end

  defp selected_count({:exact, list}), do: length(list)
  defp selected_count({:wildcard, _}), do: 1
  defp selected_count(_), do: 0

  defp field_token?(token, field) do
    case String.split(token, ":", parts: 2) do
      [key, _val] -> String.downcase(key) == field
      _ -> false
    end
  end

  defp token_value(token) do
    [_key, value] = String.split(token, ":", parts: 2)
    parse_value(value)
  end

  defp classify({:list, values}) do
    case ServiceFilter.normalize_names(values) do
      [] -> :none
      list -> {:exact, list}
    end
  end

  defp classify({:scalar, ""}), do: :none

  defp classify({:scalar, value}) do
    cond do
      String.starts_with?(value, [">", "<"]) -> :unsupported
      String.contains?(value, "%") -> {:wildcard, value}
      true -> {:exact, [value]}
    end
  end

  defp parse_value(raw) do
    trimmed = String.trim(raw)

    if list_value?(trimmed) do
      items =
        trimmed
        |> String.slice(1..-2//1)
        |> split_list_items()
        |> Enum.map(&unquote_value/1)
        |> Enum.reject(&(&1 == ""))

      {:list, items}
    else
      {:scalar, unquote_value(trimmed)}
    end
  end

  defp list_value?(value) do
    (String.starts_with?(value, "(") and String.ends_with?(value, ")")) or
      (String.starts_with?(value, "[") and String.ends_with?(value, "]"))
  end

  defp split_list_items(raw) do
    {segments, current, _state} =
      raw
      |> String.graphemes()
      |> Enum.reduce({[], [], %{quote: nil, escape: false}}, fn ch, {segs, cur, state} ->
        cond do
          state.escape ->
            {segs, [ch | cur], %{state | escape: false}}

          is_binary(state.quote) and ch == "\\" ->
            {segs, [ch | cur], %{state | escape: true}}

          is_binary(state.quote) and ch == state.quote ->
            {segs, [ch | cur], %{state | quote: nil}}

          is_binary(state.quote) ->
            {segs, [ch | cur], state}

          ch in ["\"", "'", "`"] ->
            {segs, [ch | cur], %{state | quote: ch}}

          ch == "," ->
            {push_seg(segs, cur), [], state}

          true ->
            {segs, [ch | cur], state}
        end
      end)

    segments |> push_seg(current) |> Enum.reverse()
  end

  defp push_seg(segments, current) do
    case current |> Enum.reverse() |> Enum.join() |> String.trim() do
      "" -> segments
      segment -> [segment | segments]
    end
  end

  defp unquote_value(raw) do
    trimmed = String.trim(raw)

    {chars, _quote, escape, closed_by_last} =
      trimmed
      |> String.graphemes()
      |> Enum.reduce({[], nil, false, nil}, fn ch, {acc, q, esc, _closed} ->
        cond do
          esc -> {[ch | acc], q, false, nil}
          is_binary(q) and ch == "\\" -> {acc, q, true, nil}
          is_binary(q) and ch == q -> {[ch | acc], nil, false, q}
          is_binary(q) -> {[ch | acc], q, false, nil}
          ch in ["\"", "'", "`"] -> {[ch | acc], ch, false, nil}
          true -> {[ch | acc], nil, false, nil}
        end
      end)

    chars = if escape, do: ["\\" | chars], else: chars
    decoded = chars |> Enum.reverse() |> Enum.join()
    opened_with = String.first(trimmed)

    if opened_with in ["\"", "'"] and closed_by_last == opened_with do
      String.slice(decoded, 1..-2//1)
    else
      decoded
    end
  end

  defp scalar_safe?(value) do
    not String.contains?(value, "%") and not String.starts_with?(value, [">", "<"])
  end

  defp list_token(field, values) do
    items = Enum.map_join(values, ",", &~s|"#{escape_value(&1)}"|)
    "#{field}:(#{items})"
  end

  defp escape_value(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end
end
