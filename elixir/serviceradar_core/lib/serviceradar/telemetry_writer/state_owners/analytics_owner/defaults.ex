defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.Defaults do
  @moduledoc """
  Default CNPG, ETS rate-guard, and JetStream lifecycle adapters for
  `ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner`.
  """

  alias ServiceRadar.EventWriter.AnomalyEpisodeGuardTables
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo

  @episode_upsert_sql """
  WITH existing AS MATERIALIZED (
    SELECT episode_uid, status, last_seen_at, occurrence_count, reopen_count
    FROM platform.anomaly_episodes
    WHERE detector = $4::text
      AND (
        episode_uid = $1::text
        OR (series_key = $3::text AND status = 'open')
        OR (
          series_key = $3::text
          AND status <> 'open'
          AND last_seen_at >= $7::timestamp(6) - make_interval(secs => $8::integer)
        )
      )
    ORDER BY
      CASE
        WHEN status = 'open' THEN 0
        WHEN episode_uid = $1::text THEN 1
        ELSE 2
      END,
      last_seen_at DESC
    LIMIT 1
  ),
  target AS (
    SELECT
      COALESCE((SELECT episode_uid FROM existing), $1::text) AS episode_uid,
      COALESCE((SELECT status FROM existing), '') AS previous_status,
      CASE
        WHEN (SELECT status FROM existing) = 'open' THEN 0
        WHEN (SELECT episode_uid FROM existing) = $1::text THEN 1
        WHEN (SELECT episode_uid FROM existing) IS NOT NULL THEN 2
        ELSE NULL
      END AS match_priority
  )
  INSERT INTO platform.anomaly_episodes (
    episode_uid, finding_uid, device_uid, series_key, detector,
    status, severity_id, peak_severity_id, opened_at, last_seen_at,
    cleared_at, occurrence_count, reopen_count, last_transition, last_payload,
    inserted_at, updated_at
  )
  SELECT
    t.episode_uid, $2::text, $5::text, $3::text, $4::text,
    CASE WHEN $6::text = 'clear' THEN 'cleared' ELSE 'open' END,
    $9::bigint, $9::bigint, $7::timestamp(6), $7::timestamp(6),
    CASE WHEN $6::text = 'clear' THEN $7::timestamp(6) ELSE NULL END,
    1, 0, $6::text, $10::jsonb, $7::timestamp(6), $7::timestamp(6)
  FROM target t
  ON CONFLICT (episode_uid) DO UPDATE SET
    status = CASE WHEN $6::text = 'clear' THEN 'cleared' ELSE 'open' END,
    severity_id = EXCLUDED.severity_id,
    peak_severity_id = GREATEST(platform.anomaly_episodes.peak_severity_id, EXCLUDED.peak_severity_id),
    last_seen_at = GREATEST(platform.anomaly_episodes.last_seen_at, EXCLUDED.last_seen_at),
    cleared_at = CASE WHEN $6::text = 'clear' THEN EXCLUDED.cleared_at ELSE NULL END,
    occurrence_count = platform.anomaly_episodes.occurrence_count + 1,
    reopen_count = platform.anomaly_episodes.reopen_count + CASE
      WHEN platform.anomaly_episodes.status <> 'open' AND EXCLUDED.status = 'open' THEN 1
      ELSE 0
    END,
    last_transition = EXCLUDED.last_transition,
    last_payload = EXCLUDED.last_payload,
    updated_at = EXCLUDED.updated_at
  RETURNING
    episode_uid,
    (SELECT previous_status FROM target),
    (SELECT match_priority FROM target)
  """

  @finding_fence_sql """
  SELECT unmapped ->> 'finding_version'
  FROM platform.ocsf_events
  WHERE id = $1::uuid
  ORDER BY time ASC
  LIMIT 1
  """

  @doc "Persists an anomaly episode transition in `platform.anomaly_episodes`."
  @spec upsert_episode(map(), map()) :: {:ok, map()} | {:error, term()}
  def upsert_episode(payload, ctx) do
    meta = decode_json(get_field(payload, :payload_json))

    episode_uid =
      string_or(meta["episode_uid"] || get_field(payload, :episode_uid), ctx.series_key)

    finding_uid = string_or(meta["finding_uid"], episode_uid)
    detector = string_or(meta["detector"], "edge_anomaly")
    device_uid = string_or(meta["device_uid"], "unknown")
    severity_id = parse_severity_id(get_field(payload, :severity), meta["severity_id"])
    observed_at = ns_to_datetime(get_field(payload, :observed_at_ns))

    params = [
      episode_uid,
      finding_uid,
      ctx.series_key,
      detector,
      device_uid,
      ctx.transition,
      observed_at,
      ctx.flap_window_seconds,
      severity_id,
      meta
    ]

    with {:ok, %{rows: [[uid, prev_status, priority]]}} <- Repo.query(@episode_upsert_sql, params) do
      emit? = ctx.transition == "clear" or prev_status != "open"

      {:ok, %{episode_uid: uid, match_priority: priority, emit_transition?: emit?}}
    end
  end

  @doc "Reads the current hourly transition count from `AnomalyEpisodeGuardTables`."
  @spec rate_count(String.t()) :: non_neg_integer()
  def rate_count(series_key) when is_binary(series_key) do
    key = {series_key, hour_bucket()}

    case :ets.lookup(AnomalyEpisodeGuardTables.rate_guard_table(), key) do
      [{^key, count}] when is_integer(count) and count >= 0 -> count
      _ -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Commits buffered rate-guard reservations to `AnomalyEpisodeGuardTables`."
  @spec commit_rate_guard(map()) :: :ok
  def commit_rate_guard(reservations) when is_map(reservations) do
    table = AnomalyEpisodeGuardTables.rate_guard_table()
    bucket = hour_bucket()

    Enum.each(reservations, fn {series_key, count} ->
      key = {series_key, bucket}
      :ets.update_counter(table, key, {2, count}, {key, 0})
    end)

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Reads the persisted `finding_version` fence from `platform.ocsf_events`."
  @spec current_fence(String.t()) :: non_neg_integer() | nil
  def current_fence(finding_id) when is_binary(finding_id) do
    with {:ok, uuid} <- Ecto.UUID.dump(finding_id),
         {:ok, %{rows: [[version]]}} <- Repo.query(@finding_fence_sql, [uuid]) do
      parse_version(version)
    else
      _ -> nil
    end
  end

  @doc "Persists an inventory vulnerability lifecycle finding fence row."
  @spec upsert_finding(map()) :: {:ok, map()} | {:error, term()}
  def upsert_finding(payload) when is_map(payload) do
    finding_id = get_field(payload, :finding_id)
    entity_key = get_field(payload, :entity_key)
    version_fence = get_field(payload, :version_fence) || 0
    observed_at = ns_to_datetime(get_field(payload, :observed_at_ns))
    meta = decode_json(get_field(payload, :payload_json))

    case Ecto.UUID.dump(finding_id || "") do
      {:ok, uuid} ->
        unmapped = Map.put(meta, "finding_version", version_fence)
        status = string_or(meta["status"], "open")
        message = string_or(meta["message"], "Inventory vulnerability #{entity_key}")

        sql = """
        INSERT INTO platform.ocsf_events (
          id, time, class_uid, category_uid, type_uid, activity_id, severity_id,
          status, message, unmapped
        )
        VALUES ($1::uuid, $2::timestamptz, 2002, 2, 200202, 2, $3::int, $4::text, $5::text, $6::jsonb)
        ON CONFLICT (id, time) DO UPDATE SET
          status = EXCLUDED.status,
          message = EXCLUDED.message,
          unmapped = EXCLUDED.unmapped
        """

        severity_id = parse_severity_id(meta["severity"], meta["severity_id"])

        case Repo.query(sql, [uuid, observed_at, severity_id, status, message, unmapped]) do
          {:ok, _} -> {:ok, %{finding_id: finding_id, version_fence: version_fence}}
          {:error, reason} -> {:error, reason}
        end

      :error ->
        {:error, {:invalid_finding_id, finding_id}}
    end
  end

  @doc "Publishes an inventory lifecycle event to JetStream and waits for PubAck."
  @spec publish_event(String.t(), map()) :: :ok | {:error, term()}
  def publish_event(subject, event) when is_binary(subject) and is_map(event) do
    msg_id = "analytics-inv:#{event.finding_id}:#{event.version_fence}"

    with {:ok, body} <- Jason.encode(event) do
      JetStreamPublish.publish(subject, body, msg_id: msg_id)
    end
  end

  defp hour_bucket, do: div(System.system_time(:second), 3600)

  defp parse_version(value) when is_integer(value) and value >= 0, do: value

  defp parse_version(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_version(_), do: nil

  defp parse_severity_id(_label, id) when is_integer(id) and id >= 0, do: id
  defp parse_severity_id("critical", _), do: 5
  defp parse_severity_id("Critical", _), do: 5
  defp parse_severity_id("high", _), do: 4
  defp parse_severity_id("High", _), do: 4
  defp parse_severity_id("medium", _), do: 3
  defp parse_severity_id("Medium", _), do: 3
  defp parse_severity_id("low", _), do: 2
  defp parse_severity_id("Low", _), do: 2
  defp parse_severity_id(_, _), do: 1

  defp decode_json(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_json(_), do: %{}

  defp ns_to_datetime(ns) when is_integer(ns) and ns > 0, do: DateTime.from_unix!(ns, :nanosecond)

  defp ns_to_datetime(_), do: DateTime.utc_now()

  defp string_or(value, _default) when is_binary(value) and value != "", do: value
  defp string_or(_value, default), do: default

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
