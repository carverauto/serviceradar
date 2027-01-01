defmodule ServiceRadar.EventWriter.Processors.RoutingTelemetry do
  @moduledoc """
  Processes JetStream messages on `ROUTING_TELEMETRY` (`routing.telemetry.>`).

  Responsibilities:
  - Evaluates BFD session flapping windows (`flaps_1h`, `flaps_24h`, `is_flapping`)
    from persisted 24-hour transition history and updates `platform.routing_bfd_sessions`.
  - Emits OCSF routing state-change events on IGP adjacency loss and BFD down/flap
    transitions via `TelemetryPublisher.build_ocsf_routing_event/1`.
  - Persists routing time-series samples (`timeseries_metrics`) and OCSF events
    (`events` / `platform.ocsf_events`) strictly to the single active telemetry
    backend (`Destination.store/4`: StarRocks when enabled, CNPG when disabled;
    never both).
  """

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.TelemetryPublisher

  @default_flap_threshold_1h 3
  @one_hour_seconds 3_600
  @twenty_four_hours_seconds 86_400

  @type flap_summary :: %{
          flaps_1h: non_neg_integer(),
          flaps_24h: non_neg_integer(),
          is_flapping: boolean()
        }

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
  Returns `:starrocks` when StarRocks telemetry storage is enabled, otherwise
  `:cnpg`. Never writes to both backends simultaneously.
  """
  @spec active_telemetry_backend() :: :starrocks | :cnpg
  def active_telemetry_backend do
    if Destination.enabled?(), do: :starrocks, else: :cnpg
  end

  @doc """
  Processes a batch of JetStream messages (`%{data: json_binary}`) from
  `ROUTING_TELEMETRY`, evaluating flaps, emitting OCSF events, and persisting
  all telemetry rows to the active backend.
  """
  @spec process_batch([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def process_batch(messages, opts \\ []) when is_list(messages) do
    payloads =
      messages
      |> Enum.map(&decode_message/1)
      |> Enum.reject(&is_nil/1)

    process_payloads(payloads, opts)
  end

  @doc """
  Processes a single decoded `routing.telemetry.>` payload, updating BFD flap
  state when applicable and persisting metric and OCSF event rows strictly to
  the active telemetry backend.
  """
  @spec process_message(map(), keyword()) ::
          {:ok,
           %{
             backend: :starrocks | :cnpg,
             metrics_written: non_neg_integer(),
             events_written: non_neg_integer(),
             events: [map()],
             metrics: [map()],
             flap_summary: flap_summary() | nil
           }}
          | {:error, term()}
  def process_message(payload, opts \\ []) when is_map(payload) do
    process_payloads([payload], opts)
  end

  defp process_payloads(payloads, opts) do
    backend = Keyword.get_lazy(opts, :backend, &active_telemetry_backend/0)
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, {metrics, events, last_flap}} <- classify_all(payloads, repo, now, opts),
         {:ok, metrics_written} <- persist_metrics(metrics, backend, repo, opts),
         {:ok, events_written} <- persist_events(events, backend, repo, opts) do
      {:ok,
       %{
         backend: backend,
         metrics_written: metrics_written,
         events_written: events_written,
         metrics: metrics,
         events: events,
         flap_summary: last_flap
       }}
    end
  end

  defp classify_all(payloads, repo, now, opts) do
    Enum.reduce_while(payloads, {:ok, {[], [], nil}}, fn payload,
                                                         {:ok, {m_acc, e_acc, flap_acc}} ->
      case classify_payload(payload, repo, now, opts) do
        {:ok, {m_rows, e_rows, flap_summary}} ->
          {:cont, {:ok, {m_acc ++ m_rows, e_acc ++ e_rows, flap_summary || flap_acc}}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp classify_payload(payload, repo, now, opts) do
    event_type = to_string(fetch(payload, :event_type) || "")
    observed_at = parse_timestamp(fetch(payload, :observed_at)) || now

    case event_type do
      "bgp_peer_sample" ->
        {:ok, {build_bgp_metric_rows(payload, observed_at), [], nil}}

      "igp_adjacency_transition" ->
        new_state = normalize_state(fetch(payload, :new_state))
        old_state = normalize_state(fetch(payload, :old_state))
        metrics = build_igp_metric_rows(payload, new_state, observed_at)

        events =
          if old_state != new_state and new_state in ["down", "init", "failed", "missing"] do
            [TelemetryPublisher.build_ocsf_routing_event(payload)]
          else
            []
          end

        {:ok, {metrics, events, nil}}

      "bfd_session_transition" ->
        with {:ok, {flap_summary, effective_payload, transitioned?}} <-
               update_bfd_flap_state(payload, repo, observed_at, opts) do
          new_state = normalize_state(fetch(effective_payload, :new_state))

          metrics =
            build_bfd_metric_rows(
              effective_payload,
              new_state,
              flap_summary,
              transitioned?,
              observed_at
            )

          events =
            if transitioned? and (flap_summary.is_flapping or new_state in ["down", "failing"]) do
              [
                TelemetryPublisher.build_ocsf_routing_event(
                  Map.merge(effective_payload, %{
                    "protocol" => "bfd",
                    "flaps_1h" => flap_summary.flaps_1h,
                    "is_flapping" => flap_summary.is_flapping
                  })
                )
              ]
            else
              []
            end

          {:ok, {metrics, events, flap_summary}}
        end

      _ ->
        {:ok, {[], [], nil}}
    end
  end

  defp update_bfd_flap_state(payload, repo, observed_at, opts) do
    device_uid = to_string(fetch(payload, :device_uid) || "")
    vrf = to_string(fetch(payload, :vrf) || "default")
    local_ip = to_string(fetch(payload, :local_ip) || "")
    remote_ip = to_string(fetch(payload, :remote_ip) || "")
    if_name = to_string(fetch(payload, :interface_name) || "")
    old_state = normalize_state(fetch(payload, :old_state))
    new_state = normalize_state(fetch(payload, :new_state))

    transitioned? =
      case fetch(payload, :transitioned) do
        bool when is_boolean(bool) -> bool
        _ -> old_state != new_state
      end

    with {:ok, prior_timestamps} <-
           resolve_bfd_transition_history(
             payload,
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
             persist_bfd_flap_summary(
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
        effective_payload =
          payload
          |> Map.put("flaps_1h", flap_summary.flaps_1h)
          |> Map.put("flaps_24h", flap_summary.flaps_24h)
          |> Map.put("is_flapping", flap_summary.is_flapping)

        {:ok, {flap_summary, effective_payload, transitioned?}}
      end
    end
  end

  defp resolve_bfd_transition_history(
         payload,
         repo,
         device_uid,
         vrf,
         local_ip,
         remote_ip,
         if_name,
         opts
       ) do
    case fetch(payload, :transition_timestamps) do
      list when is_list(list) ->
        {:ok,
         Enum.flat_map(list, fn ts ->
           case parse_timestamp(ts) do
             %DateTime{} = dt -> [dt]
             _ -> []
           end
         end)}

      _ ->
        load_bfd_transition_history(repo, device_uid, vrf, local_ip, remote_ip, if_name, opts)
    end
  end

  defp load_bfd_transition_history(repo, device_uid, vrf, local_ip, remote_ip, if_name, opts) do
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

  defp persist_bfd_flap_summary(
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

  defp build_bgp_metric_rows(payload, observed_at) do
    device_uid = to_string(fetch(payload, :device_uid) || "")
    vrf = to_string(fetch(payload, :vrf) || "default")
    peer_ip = to_string(fetch(payload, :peer_ip) || "")
    source = to_string(fetch(payload, :source) || "snmp")
    state = normalize_state(fetch(payload, :state))

    tags = %{
      "vrf" => vrf,
      "peer_ip" => peer_ip,
      "source" => source,
      "state" => state
    }

    optional_metrics =
      Enum.flat_map(
        [
          {"routing.bgp.prefixes_received", fetch(payload, :prefixes_received), "1", false},
          {"routing.bgp.prefixes_accepted", fetch(payload, :prefixes_accepted), "1", false},
          {"routing.bgp.prefixes_advertised", fetch(payload, :prefixes_advertised), "1", false},
          {"routing.bgp.updates_in", fetch(payload, :updates_in), "1", true},
          {"routing.bgp.updates_out", fetch(payload, :updates_out), "1", true}
        ],
        fn
          {name, val, unit, is_delta} when is_integer(val) or is_float(val) ->
            [{name, val * 1.0, unit, is_delta}]

          _ ->
            []
        end
      )

    metrics =
      optional_metrics ++
        [{"routing.bgp.session_up", if(state == "established", do: 1.0, else: 0.0), "1", false}]

    Enum.map(metrics, fn {name, val, unit, is_delta} ->
      metric_row(device_uid, name, "routing_bgp", val, unit, is_delta, tags, observed_at)
    end)
  end

  defp build_igp_metric_rows(payload, new_state, observed_at) do
    device_uid = to_string(fetch(payload, :device_uid) || "")
    protocol = to_string(fetch(payload, :protocol) || "igp")
    level_or_area = to_string(fetch(payload, :level_or_area) || "")
    neighbor_id = to_string(fetch(payload, :neighbor_id) || "")
    if_name = to_string(fetch(payload, :interface_name) || "")

    up_val = if new_state in ["up", "full"], do: 1.0, else: 0.0

    [
      metric_row(
        device_uid,
        "routing.igp.adjacency_up",
        "routing_igp",
        up_val,
        "1",
        false,
        %{
          "protocol" => protocol,
          "level_or_area" => level_or_area,
          "neighbor_id" => neighbor_id,
          "interface_name" => if_name,
          "state" => new_state
        },
        observed_at
      )
    ]
  end

  defp build_bfd_metric_rows(payload, new_state, flap_summary, transitioned?, observed_at) do
    device_uid = to_string(fetch(payload, :device_uid) || "")
    vrf = to_string(fetch(payload, :vrf) || "default")
    remote_ip = to_string(fetch(payload, :remote_ip) || "")
    if_name = to_string(fetch(payload, :interface_name) || "")

    tags = %{
      "vrf" => vrf,
      "remote_ip" => remote_ip,
      "interface_name" => if_name,
      "state" => new_state,
      "is_flapping" => to_string(flap_summary.is_flapping),
      "transitioned" => to_string(transitioned?)
    }

    [
      metric_row(
        device_uid,
        "routing.bfd.session_up",
        "routing_bfd",
        if(new_state == "up", do: 1.0, else: 0.0),
        "1",
        false,
        tags,
        observed_at
      ),
      metric_row(
        device_uid,
        "routing.bfd.flaps_1h",
        "routing_bfd",
        flap_summary.flaps_1h * 1.0,
        "1",
        false,
        tags,
        observed_at
      )
    ]
  end

  defp metric_row(device_uid, name, metric_type, value, unit, is_delta, tags, timestamp) do
    series_key =
      "#{metric_type}|#{device_uid}|#{name}|" <>
        (tags |> Enum.sort() |> Enum.map_join(",", fn {k, v} -> "#{k}=#{v}" end))

    %{
      timestamp: timestamp,
      gateway_id: "routing-telemetry",
      agent_id: "core",
      series_key: series_key,
      metric_name: name,
      metric_type: metric_type,
      device_id: device_uid,
      value: value,
      unit: unit,
      if_index: nil,
      partition: "default",
      scale: 1.0,
      is_delta: is_delta,
      counter_width: if(is_delta, do: 64),
      target_device_ip: tags["peer_ip"] || tags["remote_ip"],
      tags: tags
    }
  end

  defp persist_metrics([], _backend, _repo, _opts), do: {:ok, 0}

  defp persist_metrics(rows, :starrocks, _repo, opts) do
    load = Keyword.get(opts, :load_warehouse, &Destination.persist_warehouse/2)

    # StarRocks limits the encoded primary key, including timestamp and gateway.
    # Keep the full dimensions in tags and use a fixed-width series identity.
    rows =
      Enum.map(rows, fn row ->
        key = :sha256 |> :crypto.hash(row.series_key) |> Base.encode16(case: :lower)
        %{row | series_key: key}
      end)

    case load.(:metrics, rows) do
      {:ok, %{loaded: count}} -> {:ok, count}
      {:ok, _} -> {:ok, length(rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist_metrics(rows, :cnpg, repo, opts) do
    case Keyword.get(opts, :insert_cnpg_metrics) do
      fun when is_function(fun, 1) ->
        fun.(rows)

      nil ->
        insert_cnpg_metrics(repo, rows)
    end
  end

  defp persist_events([], _backend, _repo, _opts), do: {:ok, 0}

  defp persist_events(events, :starrocks, _repo, opts) do
    rows = Enum.map(events, &ocsf_event_row/1)
    load = Keyword.get(opts, :load_warehouse, &Destination.persist_warehouse/2)

    case load.(:events, rows) do
      {:ok, %{loaded: count}} -> {:ok, count}
      {:ok, _} -> {:ok, length(rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp persist_events(events, :cnpg, repo, opts) do
    rows = Enum.map(events, &ocsf_event_row/1)

    case Keyword.get(opts, :insert_cnpg_events) do
      fun when is_function(fun, 1) ->
        fun.(rows)

      nil ->
        insert_cnpg_events(repo, rows)
    end
  end

  defp insert_cnpg_metrics(repo, rows) do
    sql = """
    INSERT INTO platform.timeseries_metrics (
      "timestamp", gateway_id, agent_id, metric_name, metric_type, device_id,
      value, unit, tags, partition, scale, is_delta, target_device_ip,
      if_index, metadata, series_key, counter_width
    )
    VALUES (
      $1, $2, $3, $4, $5, $6,
      $7, $8, $9::jsonb, $10, $11, $12, $13,
      $14, '{}'::jsonb, $15, $16
    )
    """

    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, count} ->
      params = [
        row.timestamp,
        row.gateway_id,
        row.agent_id,
        row.metric_name,
        row.metric_type,
        row.device_id,
        row.value,
        row.unit,
        row.tags,
        row.partition,
        row.scale,
        row.is_delta,
        row.target_device_ip,
        row.if_index,
        row.series_key,
        row.counter_width
      ]

      case repo.query(sql, params) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp insert_cnpg_events(repo, rows) do
    sql = """
    INSERT INTO platform.ocsf_events (
      id, "time", class_uid, category_uid, type_uid, activity_id, activity_name,
      severity_id, severity, message, status_id, status, metadata, observables,
      actor, device, src_endpoint, dst_endpoint, log_name, log_provider, unmapped
    )
    VALUES (
      $1, $2, $3, $4, $5, $6, $7,
      $8, $9, $10, $11, $12, $13::jsonb, $14::jsonb,
      $15::jsonb, $16::jsonb, $17::jsonb, $18::jsonb, $19, $20, $21::jsonb
    )
    ON CONFLICT DO NOTHING
    """

    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, count} ->
      params = [
        Ecto.UUID.dump!(row.id),
        row.time,
        row.class_uid,
        row.category_uid,
        row.type_uid,
        row.activity_id,
        row.activity_name,
        row.severity_id,
        row.severity,
        row.message,
        row.status_id,
        row.status,
        row.metadata,
        row.observables,
        row.actor,
        row.device,
        row.src_endpoint,
        row.dst_endpoint,
        row.log_name,
        row.log_provider,
        row.unmapped
      ]

      case repo.query(sql, params) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp ocsf_event_row(event) do
    time = parse_timestamp(event["time"]) || DateTime.utc_now()
    sev_id = event["severity_id"] || 2

    %{
      id: Ecto.UUID.generate(),
      time: time,
      class_uid: event["class_uid"] || 4001,
      category_uid: event["category_uid"] || 4,
      type_uid: event["type_uid"] || 400_199,
      activity_id: 99,
      activity_name: "Routing State Change",
      severity_id: sev_id,
      severity: severity_label(sev_id),
      message: event["message"] || "Routing state changed",
      status_id: if(sev_id >= 3, do: 2, else: 1),
      status: event["status"] || "unknown",
      metadata: event["metadata"] || %{},
      observables: [],
      actor: %{},
      device: event["device"] || %{},
      src_endpoint: %{},
      dst_endpoint: %{},
      log_name: "routing.telemetry",
      log_provider: "serviceradar.routing",
      unmapped: event["unmapped"] || %{},
      created_at: DateTime.utc_now()
    }
  end

  defp severity_label(4), do: "High"
  defp severity_label(3), do: "Medium"
  defp severity_label(2), do: "Low"
  defp severity_label(1), do: "Informational"
  defp severity_label(_), do: "Unknown"

  defp decode_message(%{data: data}) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, %{} = map} -> map
      _ -> nil
    end
  end

  defp decode_message(%{} = map), do: map
  defp decode_message(_), do: nil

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
