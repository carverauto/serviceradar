defmodule ServiceRadar.Routing.BfdFlapTracker do
  @moduledoc """
  Tracks BFD session transition history inside the control-plane ingest path and
  updates `flaps_1h`, `flaps_24h`, and `is_flapping` in
  `platform.routing_bfd_sessions`.
  """

  alias ServiceRadar.Repo

  @default_flap_threshold_1h 3
  @one_hour_seconds 3_600
  @twenty_four_hours_seconds 86_400

  @type flap_summary :: %{
          flaps_1h: non_neg_integer(),
          flaps_24h: non_neg_integer(),
          is_flapping: boolean()
        }

  @doc """
  Returns a PostgreSQL subquery alias `s` over `platform.routing_bfd_sessions`
  whose `flaps_1h`, `flaps_24h`, and `is_flapping` columns are evaluated
  dynamically against `now_param` using `metadata->'transition_timestamps'`.
  """
  @spec live_sessions_from_sql(String.t()) :: String.t()
  def live_sessions_from_sql(now_param \\ "$1") do
    """
    (
      SELECT
        raw.id, raw.device_uid, raw.vrf, raw.local_ip, raw.remote_ip, raw.interface_name,
        raw.local_disc, raw.remote_disc, raw.state, raw.diagnostic,
        raw.min_tx_ms, raw.min_rx_ms, raw.detect_multiplier,
        eff.flaps_1h, eff.flaps_24h, (eff.flaps_1h >= #{@default_flap_threshold_1h}) AS is_flapping,
        raw.source, raw.last_transition_at, raw.observed_at, raw.metadata
      FROM platform.routing_bfd_sessions raw
      CROSS JOIN LATERAL (
        SELECT
          CASE
            WHEN jsonb_typeof(raw.metadata->'transition_timestamps') = 'array' THEN
              (SELECT COUNT(*)::integer
               FROM jsonb_array_elements_text(raw.metadata->'transition_timestamps') AS t(ts)
               WHERE t.ts::timestamptz >= (#{now_param}::timestamptz - interval '1 hour')
                 AND t.ts::timestamptz <= #{now_param}::timestamptz)
            WHEN raw.last_transition_at IS NOT NULL
              AND raw.last_transition_at < (#{now_param}::timestamptz - interval '1 hour') THEN 0
            ELSE COALESCE(raw.flaps_1h, 0)
          END AS flaps_1h,
          CASE
            WHEN jsonb_typeof(raw.metadata->'transition_timestamps') = 'array' THEN
              (SELECT COUNT(*)::integer
               FROM jsonb_array_elements_text(raw.metadata->'transition_timestamps') AS t(ts)
               WHERE t.ts::timestamptz >= (#{now_param}::timestamptz - interval '24 hours')
                 AND t.ts::timestamptz <= #{now_param}::timestamptz)
            WHEN raw.last_transition_at IS NOT NULL
              AND raw.last_transition_at < (#{now_param}::timestamptz - interval '24 hours') THEN 0
            ELSE COALESCE(raw.flaps_24h, 0)
          END AS flaps_24h
      ) eff
    ) s
    """
  end

  @doc """
  Computes BFD flap counts over 1h and 24h windows from a list of state-change
  timestamps.

  A session is marked `is_flapping: true` when `flaps_1h >= threshold`
  (default #{@default_flap_threshold_1h}).
  """
  @spec evaluate_bfd_flaps([DateTime.t()], DateTime.t(), keyword()) :: flap_summary()
  def evaluate_bfd_flaps(transition_timestamps, now, opts \\ [])
      when is_list(transition_timestamps) do
    threshold = Keyword.get(opts, :flap_threshold_1h, @default_flap_threshold_1h)
    cutoff_1h = DateTime.shift(now, second: -@one_hour_seconds)
    cutoff_24h = DateTime.shift(now, second: -@twenty_four_hours_seconds)

    flaps_1h =
      Enum.count(transition_timestamps, fn ts ->
        DateTime.compare(ts, cutoff_1h) != :lt and DateTime.compare(ts, now) != :gt
      end)

    flaps_24h =
      Enum.count(transition_timestamps, fn ts ->
        DateTime.compare(ts, cutoff_24h) != :lt and DateTime.compare(ts, now) != :gt
      end)

    %{
      flaps_1h: flaps_1h,
      flaps_24h: flaps_24h,
      is_flapping: flaps_1h >= threshold
    }
  end

  @doc """
  Evaluates and persists BFD flap window counters for a single session.

  Accepts optional `:transition_timestamps` in `attrs` to bypass the DB read
  (useful in pure unit tests or backfills) and `:persist_bfd_state` (default
  `true`) to control whether `platform.routing_bfd_sessions` is updated.
  """
  @spec record_transition(map(), keyword()) :: {:ok, flap_summary()} | {:error, term()}
  def record_transition(attrs, opts \\ []) when is_map(attrs) do
    repo = Keyword.get(opts, :repo, Repo)

    observed_at =
      parse_timestamp(fetch(attrs, :observed_at)) || Keyword.get(opts, :now, DateTime.utc_now())

    device_uid = to_string(fetch(attrs, :device_uid) || "")
    vrf = to_string(fetch(attrs, :vrf) || "default")
    local_ip = to_string(fetch(attrs, :local_ip) || "")
    remote_ip = to_string(fetch(attrs, :remote_ip) || "")
    if_name = to_string(fetch(attrs, :interface_name) || "")
    old_state = normalize_state(fetch(attrs, :old_state))
    new_state = normalize_state(fetch(attrs, :new_state))

    transitioned? =
      case fetch(attrs, :transitioned) do
        bool when is_boolean(bool) -> bool
        _ -> old_state != new_state
      end

    with {:ok, prior_timestamps} <-
           resolve_transition_history(
             attrs,
             repo,
             device_uid,
             vrf,
             local_ip,
             remote_ip,
             if_name,
             opts
           ) do
      cutoff_24h = DateTime.shift(observed_at, second: -@twenty_four_hours_seconds)

      updated_timestamps =
        prior_timestamps
        |> then(fn list -> if transitioned?, do: [observed_at | list], else: list end)
        |> Enum.filter(&(DateTime.compare(&1, cutoff_24h) != :lt))
        |> Enum.uniq_by(&DateTime.to_unix(&1, :microsecond))
        |> Enum.sort({:desc, DateTime})

      flap_summary = evaluate_bfd_flaps(updated_timestamps, observed_at, opts)

      with :ok <-
             persist_summary(
               repo,
               device_uid,
               vrf,
               local_ip,
               remote_ip,
               if_name,
               flap_summary,
               updated_timestamps,
               observed_at,
               opts
             ) do
        {:ok, flap_summary}
      end
    end
  end

  defp resolve_transition_history(
         attrs,
         repo,
         device_uid,
         vrf,
         local_ip,
         remote_ip,
         if_name,
         opts
       ) do
    case fetch(attrs, :transition_timestamps) do
      list when is_list(list) ->
        {:ok,
         Enum.flat_map(list, fn ts ->
           case parse_timestamp(ts) do
             %DateTime{} = dt -> [dt]
             _ -> []
           end
         end)}

      _ ->
        load_transition_history(repo, device_uid, vrf, local_ip, remote_ip, if_name, opts)
    end
  end

  defp load_transition_history(repo, device_uid, vrf, local_ip, remote_ip, if_name, opts) do
    cond do
      not Keyword.get(opts, :persist_bfd_state, true) ->
        {:ok, []}

      device_uid == "" or remote_ip == "" ->
        {:error, :missing_bfd_session_key}

      true ->
        sql = """
        SELECT metadata->'transition_timestamps'
        FROM platform.routing_bfd_sessions
        WHERE device_uid = $1 AND vrf = $2 AND local_ip = $3 AND remote_ip = $4 AND interface_name = $5
        LIMIT 1
        """

        case safe_repo_query(repo, sql, [device_uid, vrf, local_ip, remote_ip, if_name]) do
          {:ok, %{rows: [[list]]}} when is_list(list) ->
            {:ok,
             Enum.flat_map(list, fn raw ->
               case parse_timestamp(raw) do
                 %DateTime{} = dt -> [dt]
                 _ -> []
               end
             end)}

          {:ok, %{rows: [[nil]]}} ->
            {:ok, []}

          {:ok, %{rows: []}} ->
            {:error, :bfd_session_not_found}

          {:ok, _other} ->
            {:ok, []}

          {:error, reason} ->
            {:error, {:bfd_history_read_failed, reason}}
        end
    end
  end

  defp persist_summary(
         repo,
         device_uid,
         vrf,
         local_ip,
         remote_ip,
         if_name,
         flap_summary,
         timestamps,
         observed_at,
         opts
       ) do
    cond do
      not Keyword.get(opts, :persist_bfd_state, true) ->
        :ok

      device_uid == "" or remote_ip == "" ->
        {:error, :missing_bfd_session_key}

      true ->
        iso_list = Enum.map(timestamps, &DateTime.to_iso8601/1)

        sql = """
        UPDATE platform.routing_bfd_sessions
        SET flaps_1h = $6,
            flaps_24h = $7,
            is_flapping = $8,
            metadata = jsonb_set(COALESCE(metadata, '{}'::jsonb), '{transition_timestamps}', $9::jsonb, true),
            updated_at = $10
        WHERE device_uid = $1 AND vrf = $2 AND local_ip = $3 AND remote_ip = $4 AND interface_name = $5
        """

        case safe_repo_query(repo, sql, [
               device_uid,
               vrf,
               local_ip,
               remote_ip,
               if_name,
               flap_summary.flaps_1h,
               flap_summary.flaps_24h,
               flap_summary.is_flapping,
               iso_list,
               observed_at
             ]) do
          {:ok, %{num_rows: n}} when is_integer(n) and n > 0 ->
            :ok

          {:ok, %{num_rows: 0}} ->
            {:error, :bfd_session_not_found}

          {:error, reason} ->
            {:error, {:bfd_state_write_failed, reason}}
        end
    end
  end

  defp safe_repo_query(repo, sql, params) do
    repo.query(sql, params)
  rescue
    _ -> {:error, :repo_unavailable}
  end

  defp normalize_state(val) when is_binary(val), do: val |> String.trim() |> String.downcase()
  defp normalize_state(_), do: "unknown"

  defp parse_timestamp(%DateTime{} = dt), do: dt

  defp parse_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_timestamp(_), do: nil

  defp fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
