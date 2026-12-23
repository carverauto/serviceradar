defmodule ServiceRadar.Camera.TimelineEventLoader do
  @moduledoc """
  Bounded dual-backend loader for camera-attributed OCSF events used to project
  MQTT, VAPIX/plugin, and custom Vantage SDK detections onto recording timelines.

  Follows the single-telemetry-store invariant:
  - When StarRocks is enabled (`ServiceRadar.Analytics.StarRocks.Readers.enabled?/0`),
    reads exclusively from StarRocks `events`.
  - When StarRocks is disabled, reads exclusively from CNPG `platform.ocsf_events`.
  """

  alias ServiceRadar.Analytics.StarRocks.MySQL
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Repo

  require Logger

  @default_max_events 2_000
  @max_events_cap 5_000

  @type event_row :: %{
          id: String.t(),
          time_us: integer(),
          log_provider: String.t() | nil,
          log_name: String.t() | nil,
          severity_id: integer(),
          severity: String.t() | nil,
          message: String.t() | nil,
          metadata: map(),
          unmapped: map(),
          device: map()
        }

  @doc """
  Loads bounded camera-attributed OCSF events for `camera_source_id` /
  `device_uid` within `[from_us, to_us]`.

  ## Options

  - `:device_uid` - canonical device UID owning the camera source
  - `:max_events` - row cap (default `#{@default_max_events}`, capped at `#{@max_events_cap}`)
  - `:starrocks_enabled?` - override backend selection in unit tests
  - `:starrocks_query_fn` - `fn sql -> {:ok, %{rows: ...}} | {:error, term()}` override for unit tests
  - `:cnpg_query_fn` - `fn sql, params -> {:ok, %{rows: ...}} | {:error, term()}` override for unit tests
  """
  @spec load_window(String.t(), integer(), integer(), keyword()) :: {:ok, [event_row()]}
  def load_window(camera_source_id, from_us, to_us, opts \\ [])
      when is_binary(camera_source_id) and is_integer(from_us) and is_integer(to_us) and
             to_us > from_us and is_list(opts) do
    device_uid = normalize_string(Keyword.get(opts, :device_uid))
    camera_id = normalize_string(camera_source_id)
    limit = clamp_limit(Keyword.get(opts, :max_events, @default_max_events))

    if is_nil(camera_id) and is_nil(device_uid) do
      {:ok, []}
    else
      starrocks? =
        case Keyword.fetch(opts, :starrocks_enabled?) do
          {:ok, val} -> val == true
          :error -> Readers.enabled?()
        end

      if starrocks? do
        load_from_starrocks(camera_id, device_uid, from_us, to_us, limit, opts)
      else
        load_from_cnpg(camera_id, device_uid, from_us, to_us, limit, opts)
      end
    end
  end

  defp load_from_starrocks(camera_id, device_uid, from_us, to_us, limit, opts) do
    from_dt = format_starrocks_datetime(from_us)
    to_dt = format_starrocks_datetime(to_us)
    match_clause = starrocks_match_clause(camera_id, device_uid)

    sql = """
    SELECT id, time, log_provider, log_name, severity_id, severity, message, metadata, unmapped, device
    FROM events
    WHERE time >= '#{from_dt}'
      AND time <= '#{to_dt}'
      AND COALESCE(log_name, '') NOT LIKE 'camera.relay.%'
      AND (#{match_clause})
    ORDER BY time DESC
    LIMIT #{limit}
    """

    query_fn = Keyword.get(opts, :starrocks_query_fn, &MySQL.query/1)

    case query_fn.(sql) do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok, normalize_rows(rows)}

      {:error, reason} ->
        Logger.warning("TimelineEventLoader StarRocks query failed: #{inspect(reason)}")
        {:ok, []}
    end
  end

  defp load_from_cnpg(camera_id, device_uid, from_us, to_us, limit, opts) do
    from_dt = DateTime.from_unix!(from_us, :microsecond)
    to_dt = DateTime.from_unix!(to_us, :microsecond)

    {match_clause, extra_params} =
      case {device_uid, camera_id} do
        {uid, cid} when is_binary(uid) and is_binary(cid) ->
          {"device->>'uid' = $3 OR metadata->>'camera_source_id' = $4", [uid, cid]}

        {uid, nil} when is_binary(uid) ->
          {"device->>'uid' = $3", [uid]}

        {nil, cid} when is_binary(cid) ->
          {"metadata->>'camera_source_id' = $3", [cid]}
      end

    limit_idx = 3 + length(extra_params)

    sql = """
    SELECT id::text, time, log_provider, log_name, severity_id, severity, message, metadata, unmapped, device
    FROM platform.ocsf_events
    WHERE time >= $1
      AND time <= $2
      AND COALESCE(log_name, '') NOT LIKE 'camera.relay.%'
      AND (#{match_clause})
    ORDER BY time DESC
    LIMIT $#{limit_idx}
    """

    params = [from_dt, to_dt] ++ extra_params ++ [limit]
    query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)

    case query_fn.(sql, params) do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok, normalize_rows(rows)}

      {:error, reason} ->
        Logger.warning("TimelineEventLoader CNPG query failed: #{inspect(reason)}")
        {:ok, []}
    end
  end

  defp starrocks_match_clause(camera_id, device_uid) do
    [
      if(is_binary(device_uid),
        do: "GET_JSON_STRING(device, '$.uid') = '#{escape_sql_literal(device_uid)}'"
      ),
      if(is_binary(camera_id),
        do: "GET_JSON_STRING(metadata, '$.camera_source_id') = '#{escape_sql_literal(camera_id)}'"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" OR ")
  end

  defp normalize_rows(rows) do
    rows
    |> Enum.map(&normalize_row/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_row([
         id,
         time,
         log_provider,
         log_name,
         severity_id,
         severity,
         message,
         metadata,
         unmapped,
         device
       ]) do
    case parse_time_us(time) do
      ts_us when is_integer(ts_us) ->
        %{
          id: to_string(id || ""),
          time_us: ts_us,
          log_provider: normalize_string(log_provider),
          log_name: normalize_string(log_name),
          severity_id: normalize_severity_id(severity_id),
          severity: normalize_string(severity),
          message: normalize_string(message),
          metadata: decode_json_map(metadata),
          unmapped: decode_json_map(unmapped),
          device: decode_json_map(device)
        }

      nil ->
        nil
    end
  end

  defp normalize_row(_other), do: nil

  defp parse_time_us(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)

  defp parse_time_us(%NaiveDateTime{} = ndt) do
    ndt
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_unix(:microsecond)
  end

  defp parse_time_us(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} ->
        DateTime.to_unix(dt, :microsecond)

      _ ->
        case NaiveDateTime.from_iso8601(raw) do
          {:ok, ndt} -> parse_time_us(ndt)
          _ -> nil
        end
    end
  end

  defp parse_time_us(ts) when is_integer(ts) and ts > 0, do: ts
  defp parse_time_us(_), do: nil

  defp format_starrocks_datetime(ts_us) do
    ts_us
    |> DateTime.from_unix!(:microsecond)
    |> Calendar.strftime("%Y-%m-%d %H:%M:%S.%f")
  end

  defp escape_sql_literal(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("'", "''")
  end

  defp decode_json_map(val) when is_map(val), do: val

  defp decode_json_map(val) when is_binary(val) do
    case Jason.decode(val) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decode_json_map(_), do: %{}

  defp normalize_severity_id(val) when is_integer(val) and val >= 0 and val <= 6, do: val

  defp normalize_severity_id(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 and n <= 6 -> n
      _ -> 1
    end
  end

  defp normalize_severity_id(_), do: 1

  defp normalize_string(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_), do: nil

  defp clamp_limit(val) when is_integer(val) and val > 0, do: min(val, @max_events_cap)
  defp clamp_limit(_), do: @default_max_events
end
