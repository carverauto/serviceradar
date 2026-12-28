defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.Defaults do
  @moduledoc """
  Default CNPG, ETS rate-guard, and JetStream lifecycle adapters for
  `ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner`. Inventory adapters
  live in `AnalyticsOwner.InventoryDefaults`.
  """

  alias ServiceRadar.EventWriter.AnomalyEpisodeGuardTables
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner.InventoryDefaults

  @episode_upsert_sql """
  WITH existing AS MATERIALIZED (
    SELECT episode_uid, status, last_seen_at, occurrence_count, reopen_count,
           last_payload ->> 'last_event_identity' AS previous_event_identity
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
      (SELECT previous_event_identity FROM existing) AS previous_event_identity,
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
    occurrence_count = platform.anomaly_episodes.occurrence_count + CASE
      WHEN $11::text IS NOT NULL
        AND platform.anomaly_episodes.last_payload ->> 'last_event_identity' = $11::text
      THEN 0
      ELSE 1
    END,
    reopen_count = platform.anomaly_episodes.reopen_count + CASE
      WHEN $11::text IS NOT NULL
        AND platform.anomaly_episodes.last_payload ->> 'last_event_identity' = $11::text
      THEN 0
      WHEN platform.anomaly_episodes.status <> 'open' AND EXCLUDED.status = 'open'
      THEN 1
      ELSE 0
    END,
    last_transition = EXCLUDED.last_transition,
    last_payload = EXCLUDED.last_payload,
    updated_at = EXCLUDED.updated_at
  RETURNING
    episode_uid,
    (SELECT previous_status FROM target),
    (SELECT match_priority FROM target),
    ($11::text IS NOT NULL
      AND COALESCE((SELECT previous_event_identity FROM target), '') = $11::text) AS replayed
  """

  @transition_insert_sql """
  INSERT INTO platform.anomaly_transitions (
    episode_uid, device_uid, detector, metric_name, if_index,
    observed_at, transition, reason, evidence, producer_uid
  )
  VALUES ($1::text, $2::text, $3::text, $4::text, $5::bigint, $6::timestamp(6),
          $7::text, $8::text, $9::jsonb, $10::text)
  ON CONFLICT (episode_uid, observed_at, producer_uid, transition) DO NOTHING
  RETURNING id
  """

  @doc "Persists an anomaly episode transition in `platform.anomaly_episodes` with replay-safe accounting."
  @spec upsert_episode(map(), map(), module()) :: {:ok, map()} | {:error, term()}
  def upsert_episode(payload, ctx, repo \\ Repo) do
    meta = decode_json(get_field(payload, :payload_json))
    episode_uid = episode_uid(meta, payload, ctx)
    finding_uid = string_or(meta["finding_uid"], episode_uid)

    detector = detector(meta)

    device_uid =
      string_or(
        device_uid(meta),
        "unknown"
      )

    severity_id = parse_severity_id(get_field(payload, :severity), meta["severity_id"])
    observed_at = ns_to_datetime(get_field(payload, :observed_at_ns))
    event_identity = event_identity(meta, ctx)

    stored_payload =
      if event_identity, do: Map.put(meta, "last_event_identity", event_identity), else: meta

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
      stored_payload,
      event_identity
    ]

    with {:ok, %{rows: [[uid, prev_status, priority, replayed?]]}} <-
           repo.query(@episode_upsert_sql, params) do
      replayed? = replayed? == true

      decision = %{
        episode_uid: uid,
        device_uid: device_uid,
        detector: detector,
        match_priority: priority,
        event_identity: event_identity,
        replayed?: replayed?
      }

      if replayed? do
        record = build_transition_record(payload, ctx, decision)

        sql = """
        SELECT EXISTS(SELECT 1 FROM platform.anomaly_transitions
          WHERE episode_uid = $1 AND observed_at = $2 AND producer_uid = $3 AND transition = $4)
        """

        with {:ok, %{rows: [[exists]]}} <-
               repo.query(sql, [uid, record.observed_at, record.producer_uid, ctx.transition]) do
          {:ok, Map.put(decision, :emit_transition?, exists)}
        end
      else
        {:ok,
         Map.put(decision, :emit_transition?, ctx.transition == "clear" or prev_status != "open")}
      end
    end
  end

  @doc "Builds a `platform.anomaly_transitions` row map for an emitted prediction."
  @spec build_transition_record(map(), map(), map()) :: map()
  def build_transition_record(payload, ctx, decision) do
    meta = decode_json(get_field(payload, :payload_json))
    episode_uid = Map.get(decision, :episode_uid) || episode_uid(meta, payload, ctx)
    observed_at = ns_to_datetime(get_field(payload, :observed_at_ns))

    %{
      episode_uid: episode_uid,
      device_uid:
        Map.get(decision, :device_uid) ||
          string_or(
            device_uid(meta),
            "unknown"
          ),
      detector: Map.get(decision, :detector) || detector(meta),
      metric_name: non_empty(meta["metric_name"]),
      if_index: non_neg_int(meta["if_index"]),
      observed_at: observed_at,
      transition: ctx.transition,
      reason:
        non_empty(meta["reason"]) ||
          non_empty(nested_get(meta, ["explainability", "reason"])) ||
          non_empty(nested_get(meta, ["anomaly", "reason"])) ||
          non_empty(meta["message"]),
      evidence: meta["anomaly"] || meta["explainability"] || meta,
      producer_uid:
        string_or(
          non_empty(meta["producer_uid"]) ||
            non_empty(nested_get(meta, ["source_identity", "agent_id"])) ||
            non_empty(meta["producer_id"]) ||
            non_empty(meta["collector"]) ||
            non_empty(nested_get(meta, ["source", "collector"])),
          "edge:#{episode_uid}"
        )
    }
  end

  @doc "Builds the lifecycle event published to `events.>` after a prediction commits."
  @spec build_prediction_event(map(), map(), map(), map()) :: map()
  def build_prediction_event(record, payload, ctx, decision) do
    meta = decode_json(get_field(payload, :payload_json))
    ts_ms = dt_to_ms(record.observed_at)

    event_id_seed =
      event_identity(meta, ctx) ||
        "#{record.episode_uid}:#{record.producer_uid}:#{record.transition}:#{ts_ms}"

    event_id = deterministic_uuid_v7(ts_ms, "analytics-pred:#{event_id_seed}")
    severity_id = parse_severity_id(get_field(payload, :severity), meta["severity_id"])

    {activity_id, activity_name, type_uid} =
      case record.transition do
        "clear" -> {3, "Close", 200_403}
        "open" -> {1, "Create", 200_401}
        _ -> {2, "Update", 200_402}
      end

    event_type = prediction_event_type(meta)

    source_type =
      if event_type == "capacity_forecast", do: "capacity_forecasting", else: "anomaly_detection"

    log_provider = non_empty(meta["provider"]) || non_empty(meta["source"]) || "anomaly_detection"
    message = prediction_message(meta, record, ctx)

    status =
      non_empty(meta["status"] || meta["finding_status"]) ||
        if(record.transition == "clear", do: "resolved", else: "open")

    metadata = prediction_metadata(meta, record, ctx, event_type, source_type, message)

    %{
      id: event_id,
      log_name: non_empty(meta["log_name"]) || Map.get(ctx, :source_subject),
      device: %{uid: record.device_uid},
      unmapped: InventoryDefaults.unmapped(meta),
      time: record.observed_at,
      class_uid: 2004,
      category_uid: 2,
      type_uid: type_uid,
      activity_id: activity_id,
      activity_name: activity_name,
      severity_id: severity_id,
      severity: severity_name(severity_id),
      source: log_provider,
      source_type: source_type,
      event_type: event_type,
      message: message,
      status: status,
      status_detail: non_empty(meta["status_detail"]),
      log_provider: log_provider,
      log_level: non_empty(meta["level"]),
      log_version: non_empty(meta["version"]) || "1.7.0",
      metadata: metadata,
      series_key: ctx.series_key,
      episode_uid: record.episode_uid,
      device_uid: record.device_uid,
      detector: record.detector,
      producer_uid: record.producer_uid,
      transition: record.transition,
      reason: record.reason,
      evidence: record.evidence,
      event_identity: Map.get(decision, :event_identity) || event_identity(meta, ctx)
    }
  end

  @doc "Inserts a transition row into `platform.anomaly_transitions` (idempotent on conflict)."
  @spec insert_transition(map(), map(), module()) ::
          {:ok, :inserted | :duplicate} | {:error, term()}
  def insert_transition(record, _decision, repo \\ Repo) when is_map(record) do
    params = [
      record.episode_uid,
      record.device_uid,
      record.detector,
      record.metric_name,
      record.if_index,
      record.observed_at,
      record.transition,
      record.reason,
      record.evidence || %{},
      record.producer_uid
    ]

    case repo.query(@transition_insert_sql, params) do
      {:ok, %{rows: [[_id]]}} -> {:ok, :inserted}
      {:ok, %{rows: []}} -> {:ok, :duplicate}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Publishes a prediction lifecycle event to JetStream and waits for PubAck."
  @spec publish_transition(String.t(), map()) :: :ok | {:error, term()}
  def publish_transition(subject, event) when is_binary(subject) and is_map(event) do
    msg_id = "analytics-pred:#{event.id}"

    with {:ok, body} <- Jason.encode(event) do
      JetStreamPublish.publish(subject, body, msg_id: msg_id)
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
  end

  @spec commit_rate_guard(map()) :: :ok | :duplicate
  def commit_rate_guard(reservations) do
    [{series_key, event_id}] = Map.to_list(reservations)
    table = AnomalyEpisodeGuardTables.rate_guard_table()
    bucket = hour_bucket()
    key = {series_key, bucket}

    if :ets.insert_new(table, {{{series_key, event_id}, bucket}, 1}) do
      :ets.update_counter(table, key, {2, 1}, {key, 0})
      :ok
    else
      :duplicate
    end
  end

  defdelegate current_fence(finding_id), to: InventoryDefaults
  defdelegate upsert_finding(payload), to: InventoryDefaults
  defdelegate publish_event(subject, event), to: InventoryDefaults
  defdelegate deterministic_uuid_v7(ts_ms, seed), to: InventoryDefaults
  defdelegate severity_name(severity_id), to: InventoryDefaults

  defp prediction_event_type(meta) do
    event_type = non_empty(meta["event_type"] || meta["eventType"])
    provider = non_empty(meta["provider"] || meta["source"] || meta["log_provider"])
    forecast_type = non_empty(nested_get(meta, ["capacity_forecast", "event_type"]))

    cond do
      capacity_forecast_token?(event_type) or capacity_forecast_token?(provider) or
          capacity_forecast_token?(forecast_type) ->
        "capacity_forecast"

      event_type in ["anomaly", "anomaly_detection"] ->
        event_type

      true ->
        "anomaly"
    end
  end

  defp capacity_forecast_token?(value) when is_binary(value),
    do: String.downcase(String.trim(value)) in ["capacity_forecast", "capacity_forecasting"]

  defp capacity_forecast_token?(_), do: false

  defp prediction_message(meta, record, ctx) do
    non_empty(meta["message"]) ||
      non_empty(meta["description"]) ||
      non_empty(record.reason) ||
      if record.transition == "clear" do
        clear_reason = non_empty(nested_get(meta, ["anomaly", "clear_reason"])) || ctx.series_key
        "anomaly cleared: #{clear_reason}"
      else
        state = non_empty(nested_get(meta, ["anomaly", "state"]))

        ["anomaly detection finding", ctx.series_key, state]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(": ")
      end
  end

  defp prediction_metadata(meta, record, ctx, event_type, source_type, message) do
    existing_finding_info =
      case meta["finding_info"] do
        %{} = info when not is_struct(info) -> info
        _ -> %{}
      end

    finding_info =
      existing_finding_info
      |> Map.put_new("uid", record.episode_uid)
      |> Map.put_new("title", message)
      |> Map.put_new("types", [event_type])

    %{
      "primary_domain" => "health",
      "signal_type" => "prediction",
      "event_type" => event_type,
      "finding_info" => finding_info,
      "service_radar" => %{
        "source_type" => source_type,
        "device_uid" => record.device_uid,
        "series_key" => ctx.series_key,
        "detector" => record.detector
      }
    }
  end

  defp episode_uid(meta, payload, ctx) do
    string_or(
      meta["episode_uid"] || get_field(payload, :episode_uid) || meta["event_identity"],
      ctx.series_key
    )
  end

  defp event_identity(meta, ctx) do
    non_empty(meta["event_identity"] || meta["event_id"] || ctx[:idempotency_key])
  end

  defp hour_bucket, do: div(System.system_time(:second), 3600)
  defp dt_to_ms(%DateTime{} = dt), do: dt |> DateTime.to_unix(:millisecond) |> max(0)

  defp parse_severity_id(_label, id) when is_integer(id) and id >= 0, do: id
  defp parse_severity_id(label, _) when label in ["critical", "Critical"], do: 5
  defp parse_severity_id(label, _) when label in ["high", "High"], do: 4
  defp parse_severity_id(label, _) when label in ["medium", "Medium"], do: 3
  defp parse_severity_id(label, _) when label in ["low", "Low"], do: 2
  defp parse_severity_id(_, _), do: 1

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(_), do: nil

  defp detector(meta) do
    string_or(
      non_empty(meta["detector"]) || non_empty(meta["collector"]) ||
        non_empty(nested_get(meta, ["source", "collector"])),
      "edge_anomaly"
    )
  end

  defp device_uid(meta) do
    non_empty(nested_get(meta, ["device", "uid"])) || non_empty(meta["device_uid"]) ||
      non_empty(meta["device_id"]) ||
      non_empty(nested_get(meta, ["source_identity", "entity_uid"]))
  end

  defp nested_get(map, keys), do: InventoryDefaults.nested_get(map, keys)

  defp decode_json(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_json(_), do: %{}

  defp ns_to_datetime(ns) when is_integer(ns) and ns > 0, do: DateTime.from_unix!(ns, :nanosecond)
  defp ns_to_datetime(_), do: DateTime.utc_now()

  defp non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp string_or(value, default), do: non_empty(value) || default

  defp get_field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
