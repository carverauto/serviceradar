defmodule ServiceRadarWebNGWeb.LogLive.EventSummary do
  @moduledoc """
  Severity counts for the Events tab cards.

  The cards count the window the SRQL query lists, relative (`time:last_7d`)
  or absolute (`time:[start,end]`), and fall back to the last seven days when
  the query names none. Counting goes through the loader behind the
  dashboard's Events Over Time chart, so both surfaces agree: it reads the
  warehouse when events are served from StarRocks, and on CNPG fills whatever
  the short-retention hourly rollup no longer covers from raw `ocsf_events`.
  """

  alias ServiceRadarWebNGWeb.DashboardLive.EventWindow

  @default_time "last_7d"
  # A plain events list query is capped at 90 days by SRQL
  # (rust/srql/src/query/cagg.rs `max_time_range_days_for_ast`, enforced by
  # rust/srql/src/time.rs `resolve_with_max_days`). Keep in step.
  @max_span_days 90
  @max_span_seconds @max_span_days * 86_400

  @spec default_time() :: String.t()
  def default_time, do: @default_time

  @spec empty() :: map()
  def empty, do: %{total: 0, critical: 0, high: 0, medium: 0, low: 0, time: @default_time}

  @doc """
  Loads the severity counts for `query`. `opts` are passed to
  `EventWindow.load/2`.
  """
  @spec load(String.t() | nil, keyword()) :: map()
  def load(query, opts \\ []) do
    {time, start_at, end_at} = window(query)
    window = %{value: time, start: start_at, end: end_at, seconds: max(DateTime.diff(end_at, start_at), 1)}

    case EventWindow.load(window, opts) do
      {:ok, %{event_summary: summary}} ->
        summary
        |> Map.update!(:critical, &(&1 + Map.get(summary, :fatal, 0)))
        |> Map.put(:time, time)

      _ ->
        Map.put(empty(), :time, time)
    end
  end

  @doc """
  The SRQL time token the cards count, with the window it resolves to at `now`.

  Every form SRQL accepts resolves the way SRQL resolves it. A query that names
  no time, or one SRQL would reject, counts the last seven days.
  """
  @spec window(String.t() | nil, DateTime.t()) :: {String.t(), DateTime.t(), DateTime.t()}
  def window(query, now \\ DateTime.utc_now()) do
    now = DateTime.truncate(now, :second)

    with true <- is_binary(query),
         {:ok, time} <- explicit_time_token(query),
         {:ok, start_at, end_at} <- resolve(time, now) do
      {time, start_at, end_at}
    else
      _ ->
        {:ok, start_at, end_at} = resolve(@default_time, now)
        {@default_time, start_at, end_at}
    end
  end

  defp resolve(token, now) do
    value = token |> String.trim() |> String.trim("\"") |> String.trim("'")
    value = if String.starts_with?(value, "["), do: value, else: String.downcase(value)

    with {:ok, start_at, end_at} <- resolve_value(value, now),
         true <- DateTime.compare(start_at, end_at) != :gt,
         true <- DateTime.diff(end_at, start_at) <= @max_span_seconds do
      {:ok, start_at, end_at}
    else
      _ -> :error
    end
  end

  defp resolve_value("today", now) do
    {:ok, midnight(DateTime.to_date(now)), now}
  end

  defp resolve_value("yesterday", now) do
    today = DateTime.to_date(now)
    {:ok, midnight(Date.add(today, -1)), midnight(today)}
  end

  defp resolve_value("[" <> _ = value, now) do
    if String.ends_with?(value, "]") do
      value |> String.slice(1..-2//1) |> String.split(",", parts: 2) |> resolve_range(now)
    else
      :error
    end
  end

  defp resolve_value(value, now) do
    with {:ok, seconds} <- relative_seconds(value) do
      {:ok, DateTime.shift(now, second: -seconds), now}
    end
  end

  defp resolve_range([start_raw, end_raw], now) do
    case {String.trim(start_raw), String.trim(end_raw)} do
      {"", ""} ->
        :error

      {"", end_raw} ->
        with {:ok, end_at} <- parse_datetime(end_raw) do
          {:ok, DateTime.shift(end_at, second: -@max_span_seconds), end_at}
        end

      {start_raw, ""} ->
        with {:ok, start_at} <- parse_datetime(start_raw) do
          {:ok, start_at, now}
        end

      {start_raw, end_raw} ->
        with {:ok, start_at} <- parse_datetime(start_raw),
             {:ok, end_at} <- parse_datetime(end_raw) do
          {:ok, start_at, end_at}
        end
    end
  end

  defp resolve_range(_parts, _now), do: :error

  defp relative_seconds(value) do
    normalized = String.replace(value, ["_", "-", " "], "")
    normalized = String.replace_prefix(normalized, "last", "")

    with [_, digits, unit] <- Regex.run(~r/\A(\d{1,9})([a-z]+)\z/, normalized),
         {:ok, unit_seconds} <- unit_seconds(unit) do
      {:ok, String.to_integer(digits) * unit_seconds}
    else
      _ -> :error
    end
  end

  defp unit_seconds(unit) when unit in ~w(m min mins minute minutes), do: {:ok, 60}
  defp unit_seconds(unit) when unit in ~w(h hour hours), do: {:ok, 3600}
  defp unit_seconds(unit) when unit in ~w(d day days), do: {:ok, 86_400}
  defp unit_seconds(unit) when unit in ~w(y year years), do: {:ok, 365 * 86_400}
  defp unit_seconds(_unit), do: :error

  defp parse_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, DateTime.truncate(datetime, :second)}

      _ ->
        with {:ok, naive} <- NaiveDateTime.from_iso8601(value),
             {:ok, datetime} <- DateTime.from_naive(naive, "Etc/UTC") do
          {:ok, DateTime.truncate(datetime, :second)}
        else
          _ -> :error
        end
    end
  end

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  @doc """
  The Events query a card links to: the card's severity over the window it
  counted, so the list total matches the number on the card.
  """
  @spec severity_query(String.t(), String.t()) :: String.t()
  def severity_query(severity, time) do
    "in:events severity:#{severity} time:#{format_time_token(time)} sort:time:desc"
  end

  @doc """
  Returns `{:ok, token}` when `query` carries an explicit SRQL `time:` (or
  `timeFrame:`) token, or `:none` when SRQL will fall back to its implicit
  `last_1h` events window.
  """
  @spec explicit_time_token(String.t() | nil) :: {:ok, String.t()} | :none
  def explicit_time_token(query) when is_binary(query) do
    query
    |> tokenize()
    |> with_previous()
    |> Enum.find_value(:none, fn {prev, token} ->
      case time_filter_value(prev, token) do
        value when is_binary(value) and value != "" -> {:ok, value}
        _ -> nil
      end
    end)
  end

  def explicit_time_token(_query), do: :none

  @doc """
  The effective time token for an `in:events` list query (`last_1h` when no
  explicit `time:` token is present).
  """
  @spec effective_list_time(String.t() | nil) :: String.t()
  def effective_list_time(query) do
    case explicit_time_token(query) do
      {:ok, token} -> token
      :none -> "last_1h"
    end
  end

  @doc """
  Replaces or inserts a `time:` token in an `in:events` query while preserving
  all other filters (such as `log_provider:`, `log_name:`, `device_uid:`, or
  `severity:`).
  """
  @spec replace_time_window(String.t() | nil, String.t()) :: String.t()
  def replace_time_window(query, time_token) when is_binary(time_token) do
    tokens =
      query
      |> tokenize()
      |> with_previous()
      |> Enum.reject(fn {prev, token} -> time_filter_value(prev, token) != nil end)
      |> Enum.map(&elem(&1, 1))

    tokens = if tokens == [], do: ["in:events", "sort:time:desc"], else: tokens
    time_clause = "time:#{format_time_token(time_token)}"

    {head, tail} = Enum.split_while(tokens, &(token_key(&1) not in ~w(sort limit stats)))

    Enum.join(head ++ [time_clause | tail], " ")
  end

  @doc """
  Builds a standard SRQL `in:events` query for camera event presets
  (`:all_camera`, `:axis_vapix`, `:axis_mqtt`). When passed an existing query,
  preserves its explicit `time:` token or defaults to `last_24h`.
  """
  @spec camera_events_query(:all_camera | :axis_vapix | :axis_mqtt, String.t() | nil) :: String.t()
  def camera_events_query(kind, query_or_time \\ nil) do
    time = preset_time_token(query_or_time, "last_24h")
    formatted_time = format_time_token(time)

    case kind do
      :all_camera ->
        "in:events event_type:ip_camera time:#{formatted_time} sort:time:desc"

      :axis_vapix ->
        "in:events log_provider:axis-camera log_name:vapix_events time:#{formatted_time} sort:time:desc"

      :axis_mqtt ->
        "in:events log_provider:axis-camera log_name:mqtt_events time:#{formatted_time} sort:time:desc"
    end
  end

  @doc """
  Builds a standard SRQL `in:events` query scoped to a single camera's
  `device_uid`, falling back to all camera events when `device_uid` is blank.
  """
  @spec device_events_query(String.t() | nil, String.t()) :: String.t()
  def device_events_query(device_uid, time \\ "last_24h")

  def device_events_query(device_uid, time) when is_binary(device_uid) do
    case String.trim(device_uid) do
      "" ->
        camera_events_query(:all_camera, time)

      uid ->
        formatted_uid = if String.contains?(uid, " "), do: ~s("#{uid}"), else: uid
        "in:events device_uid:#{formatted_uid} time:#{format_time_token(time)} sort:time:desc"
    end
  end

  def device_events_query(_device_uid, time), do: camera_events_query(:all_camera, time)

  @doc """
  Identifies which camera quick-filter preset (if any) is active in `query`.
  """
  @spec active_camera_preset(String.t() | nil) :: :axis_mqtt | :axis_vapix | :all_camera | nil
  def active_camera_preset(query) when is_binary(query) do
    values =
      query
      |> tokenize()
      |> Enum.map(fn token -> {token_key(token), token |> token_value() |> String.downcase()} end)

    ip_camera_type? = {"event_type", "ip_camera"} in values
    axis_provider? = {"log_provider", "axis-camera"} in values

    cond do
      axis_provider? and {"log_name", "mqtt_events"} in values -> :axis_mqtt
      axis_provider? and {"log_name", "vapix_events"} in values -> :axis_vapix
      ip_camera_type? or axis_provider? -> :all_camera
      true -> nil
    end
  end

  def active_camera_preset(_query), do: nil

  defp preset_time_token(nil, fallback), do: fallback

  defp preset_time_token(value, fallback) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        fallback

      String.starts_with?(String.downcase(trimmed), "in:") ->
        case explicit_time_token(trimmed) do
          {:ok, token} -> token
          :none -> fallback
        end

      true ->
        trimmed
    end
  end

  defp format_time_token(time) do
    if String.contains?(time, " "), do: ~s("#{time}"), else: time
  end

  defp with_previous(tokens), do: Enum.zip([nil | tokens], tokens)

  defp time_filter_value(prev, token) do
    if token_key(token) in ~w(time timeframe) and not (is_binary(prev) and String.downcase(prev) == "by") do
      token_value(token)
    end
  end

  defp token_key(token) do
    case String.split(token, ":", parts: 2) do
      [key, _value] -> String.downcase(key)
      _ -> nil
    end
  end

  defp token_value(token) do
    case String.split(token, ":", parts: 2) do
      [_key, value] -> unquote_value(String.trim(value))
      _ -> ""
    end
  end

  defp unquote_value(<<q::utf8, rest::binary>> = value) when q in [?", ?'] do
    if String.ends_with?(rest, <<q::utf8>>), do: String.slice(rest, 0..-2//1), else: value
  end

  defp unquote_value(value), do: value

  defp tokenize(nil), do: []

  defp tokenize(query) when is_binary(query) do
    {tokens, current, _quote, _depth, _escape} =
      query
      |> String.graphemes()
      |> Enum.reduce({[], "", nil, 0, false}, &tokenize_char/2)

    tokens |> push_token(current) |> Enum.reverse()
  end

  defp tokenize_char(ch, {tokens, current, quote, depth, true}), do: {tokens, current <> ch, quote, depth, false}

  defp tokenize_char(ch, {tokens, current, quote, depth, false}) when is_binary(quote) do
    cond do
      ch == "\\" -> {tokens, current <> ch, quote, depth, true}
      ch == quote -> {tokens, current <> ch, nil, depth, false}
      true -> {tokens, current <> ch, quote, depth, false}
    end
  end

  defp tokenize_char(ch, {tokens, current, nil, depth, false}) do
    cond do
      ch in ["\"", "'", "`"] -> {tokens, current <> ch, ch, depth, false}
      ch in ["(", "["] -> {tokens, current <> ch, nil, depth + 1, false}
      ch in [")", "]"] -> {tokens, current <> ch, nil, max(depth - 1, 0), false}
      depth == 0 and String.trim(ch) == "" -> {push_token(tokens, current), "", nil, depth, false}
      true -> {tokens, current <> ch, nil, depth, false}
    end
  end

  defp push_token(tokens, ""), do: tokens
  defp push_token(tokens, current), do: [current | tokens]
end
