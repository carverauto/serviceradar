defmodule ServiceRadar.Audit.AuditEventRelay do
  @moduledoc """
  Coordinator-owned audit change event delivery (`AUDIT_CHANGE_EVENTS`).

  Reconciles configured `auditEvents.sources` into `platform.audit_event_sources`,
  publishes full-snapshot `audit.scope.v1` messages, drains `platform.audit_event_outbox`
  in ID order with PubAck-gated deletion, and publishes periodic `audit.capture.v1.status`
  trigger and outbox backlog snapshots.
  """

  use GenServer

  alias ServiceRadar.Infrastructure.HealthTracker
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo

  require Logger

  @stream "AUDIT_CHANGE_EVENTS"
  @subjects ["audit.changes.v1.>", "audit.scope.v1", "audit.capture.v1.status"]
  @scope_subject "audit.scope.v1"
  @status_subject "audit.capture.v1.status"
  @retention_purge_subject "audit.changes.v1.audit.retention_purged"
  @batch 100
  @table "platform.audit_event_outbox"
  @default_max_age_seconds 30 * 86_400
  @duplicate_window_seconds 120
  @max_age_ceiling 9_223_372_036

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Parses `SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE` (whole seconds or `<n>d`).
  """
  def max_age_seconds_from_env! do
    case System.get_env("SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE") do
      nil ->
        @default_max_age_seconds

      raw ->
        trimmed = String.trim(raw)

        cond do
          trimmed == "" ->
            @default_max_age_seconds

          Regex.match?(~r/^[1-9][0-9]{0,9}d$/, trimmed) ->
            days = trimmed |> String.trim_trailing("d") |> String.to_integer()
            validate_max_age_seconds!(days * 86_400, raw)

          Regex.match?(~r/^[1-9][0-9]{0,9}$/, trimmed) ->
            validate_max_age_seconds!(String.to_integer(trimmed), raw)

          true ->
            raise ArgumentError,
                  "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE must be whole seconds or <n>d, got #{inspect(raw)}"
        end
    end
  end

  @doc """
  Parses comma-separated enabled audit source IDs from `SERVICERADAR_AUDIT_EVENTS_SOURCES`.
  """
  def sources_from_env do
    "SERVICERADAR_AUDIT_EVENTS_SOURCES"
    |> System.get_env("")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Enqueues an `audit.retention_purged` summary row into `platform.audit_event_outbox`
  when audit change events are enabled.
  """
  def record_retention_purge(
        source_table,
        purged_count,
        cutoff_timestamp,
        actor_id \\ "retention"
      )

  def record_retention_purge(source_table, purged_count, cutoff_timestamp, actor_id)
      when is_binary(source_table) and is_integer(purged_count) and purged_count > 0 do
    if Process.whereis(Repo) do
      payload =
        build_retention_purge_payload(source_table, purged_count, cutoff_timestamp, actor_id)

      sql = """
      INSERT INTO #{@table}(subject, payload)
      SELECT $1, $2::jsonb
      WHERE EXISTS (SELECT 1 FROM platform.audit_event_settings WHERE enabled)
      """

      case Repo.query(sql, [@retention_purge_subject, Jason.encode!(payload)]) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  def record_retention_purge(_source_table, _purged_count, _cutoff_timestamp, _actor_id), do: :ok

  @doc false
  def build_retention_purge_payload(source_table, purged_count, cutoff_timestamp, actor_id) do
    cutoff_iso =
      case cutoff_timestamp do
        %DateTime{} = dt -> DateTime.to_iso8601(dt)
        other when is_binary(other) -> other
      end

    %{
      "schema_version" => 1,
      "purge_id" => Ash.UUIDv7.generate(),
      "source_table" => source_table,
      "purged_count" => purged_count,
      "cutoff_timestamp" => cutoff_iso,
      "occurred_at" => DateTime.to_iso8601(DateTime.utc_now()),
      "actor_id" => actor_id
    }
  end

  @doc false
  def build_scope_payload(enabled_sources, recording_events_enabled?) do
    raw_sources =
      if recording_events_enabled? do
        ["camera.recording.blocks.v1" | enabled_sources]
      else
        enabled_sources
      end

    sources =
      raw_sources
      |> Enum.uniq()
      |> Enum.sort()

    %{
      "schema_version" => 1,
      "sources" => sources,
      "generated_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  @doc false
  def build_capture_status_payload(trigger_rows, unknown_sources, depth, oldest_age_secs) do
    known =
      Map.new(trigger_rows, fn {source_id, enabled, trigger_state} ->
        state_str =
          cond do
            not enabled -> "disabled"
            trigger_state in ["O", "A", "enabled"] -> "enabled"
            true -> "disabled"
          end

        {source_id,
         %{
           "trigger_state" => state_str,
           "outbox_depth" => depth,
           "oldest_row_age_secs" => oldest_age_secs,
           "last_error" => nil
         }}
      end)

    unknown =
      Map.new(unknown_sources, fn source_id ->
        {source_id,
         %{
           "trigger_state" => "missing",
           "outbox_depth" => depth,
           "oldest_row_age_secs" => oldest_age_secs,
           "last_error" => "unknown configured audit source"
         }}
      end)

    %{
      "schema_version" => 1,
      "sources" => Map.merge(known, unknown),
      "oss_outbox_depth" => depth,
      "oss_oldest_row_age_secs" => oldest_age_secs,
      "reported_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  @impl true
  def init(_opts) do
    opts = Application.get_env(:serviceradar_core, __MODULE__, [])
    send(self(), :configure)
    {:ok, %{opts: opts, ready: false, degraded: false, unknown_sources: []}}
  end

  @impl true
  def handle_info(:configure, state) do
    enabled = Keyword.get(state.opts, :enabled, false)
    configured_sources = Keyword.get(state.opts, :sources, [])

    case configure(enabled, configured_sources) do
      {:ok, unknown_sources} when enabled ->
        send(self(), :report)
        send(self(), :relay)
        {:noreply, %{state | unknown_sources: unknown_sources}}

      {:ok, unknown_sources} ->
        {:noreply, %{state | unknown_sources: unknown_sources}}

      _ ->
        Logger.warning("Audit event settings unavailable, retrying")
        Process.send_after(self(), :configure, 5_000)
        {:noreply, state}
    end
  end

  def handle_info(:relay, state) do
    result =
      with :ok <- if(state.ready, do: :ok, else: ensure_stream(state.opts)) do
        relay_once()
      end

    case result do
      {:ok, count} ->
        Process.send_after(self(), :relay, if(count == @batch, do: 0, else: 1_000))
        {:noreply, %{state | ready: true}}

      {:error, _} ->
        Logger.warning("Audit event relay stalled, retaining unacknowledged events")
        Process.send_after(self(), :relay, 5_000)
        {:noreply, %{state | ready: false}}
    end
  end

  def handle_info(:report, state) do
    Process.send_after(self(), :report, 60_000)
    degraded = report_and_publish_status(state)
    {:noreply, %{state | ready: false, degraded: degraded}}
  end

  defp configure(enabled, configured_sources) do
    if Process.whereis(Repo) do
      with {:ok, _} <-
             Repo.query("UPDATE platform.audit_event_settings SET enabled=$1 WHERE id", [enabled]),
           {:ok, %{rows: known_rows}} <-
             Repo.query("SELECT source_id FROM platform.audit_event_sources"),
           known_set = MapSet.new(known_rows, fn [id] -> id end),
           unknown = Enum.reject(configured_sources, &MapSet.member?(known_set, &1)),
           valid = Enum.filter(configured_sources, &MapSet.member?(known_set, &1)),
           {:ok, _} <-
             Repo.query(
               """
               UPDATE platform.audit_event_sources
               SET enabled = (source_id = ANY($1::text[])),
                   updated_at = timezone('UTC', now())
               """,
               [if(enabled, do: valid, else: [])]
             ) do
        if enabled do
          enqueue_scope_snapshot(valid)
        end

        {:ok, unknown}
      end
    else
      {:error, :repo_unavailable}
    end
  end

  defp enqueue_scope_snapshot(enabled_sources) do
    rec_enabled =
      case Repo.query("SELECT enabled FROM platform.camera_recording_event_settings WHERE id") do
        {:ok, %{rows: [[true]]}} -> true
        _ -> false
      end

    payload = build_scope_payload(enabled_sources, rec_enabled)

    Repo.query("INSERT INTO #{@table}(subject, payload) VALUES ($1, $2::jsonb)", [
      @scope_subject,
      Jason.encode!(payload)
    ])
  end

  defp report_and_publish_status(state) do
    sql = """
    SELECT count(*), coalesce(extract(epoch from (timezone('UTC', now()) - min(inserted_at)))::bigint, 0)
    FROM #{@table}
    """

    trigger_sql = """
    SELECT s.source_id, s.enabled, coalesce(t.tgenabled::text, 'missing')
    FROM platform.audit_event_sources s
    LEFT JOIN pg_catalog.pg_class c
      ON c.relname = s.source_table
    LEFT JOIN pg_catalog.pg_namespace n
      ON n.oid = c.relnamespace AND n.nspname = 'platform'
    LEFT JOIN pg_catalog.pg_trigger t
      ON t.tgrelid = c.oid AND t.tgname = s.trigger_name AND NOT t.tgisinternal
    ORDER BY s.source_id
    """

    case {Repo.query(sql), Repo.query(trigger_sql)} do
      {{:ok, %{rows: [[depth, age]]}}, {:ok, %{rows: trigger_rows}}} ->
        :telemetry.execute(
          [:serviceradar, :audit, :audit_event_outbox],
          %{depth: depth, oldest_age_seconds: age},
          %{}
        )

        parsed_rows = Enum.map(trigger_rows, fn [id, en, tg] -> {id, en, tg} end)
        status_doc = build_capture_status_payload(parsed_rows, state.unknown_sources, depth, age)
        publish_status(status_doc, state.opts)

        degraded = age > 600

        if degraded == state.degraded do
          state.degraded
        else
          result =
            HealthTracker.record_state_change(:custom, "audit_event_outbox",
              old_state: if(state.degraded, do: :degraded, else: :healthy),
              new_state: if(degraded, do: :degraded, else: :healthy),
              reason: if(degraded, do: :outbox_relay_lagging, else: :outbox_relay_caught_up),
              metadata: %{"oldest_age_seconds" => age, "depth" => depth}
            )

          if match?({:ok, _}, result), do: degraded, else: state.degraded
        end

      _ ->
        state.degraded
    end
  end

  defp publish_status(status_doc, opts) do
    with :ok <- ensure_stream(opts) do
      options = [headers: [{"Nats-Expected-Stream", @stream}]]
      JetStreamPublish.publish_acked(@status_subject, Jason.encode!(status_doc), options)
    end
  rescue
    _ -> :error
  end

  @doc "Publishes one ordered batch, retaining the first failed row and everything after it."
  def relay_once(opts \\ []) do
    with {:ok, %{rows: rows}} <-
           Repo.query(
             "SELECT id, subject, payload::text FROM #{@table} ORDER BY id LIMIT $1",
             [@batch],
             log: false
           ) do
      deliver(rows, opts)
    end
  end

  @doc false
  def deliver(rows, opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [id, subject, body], {:ok, n} ->
      options =
        [
          msg_id: "audit_event_outbox:#{id}",
          headers: [{"Nats-Expected-Stream", @stream}]
        ] ++ Keyword.take(opts, [:request])

      with {:ok, %{stream: @stream}} <- JetStreamPublish.publish_acked(subject, body, options),
           {:ok, _} <- Repo.query("DELETE FROM #{@table} WHERE id=$1", [id]) do
        {:cont, {:ok, n + 1}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
        _ -> {:halt, {:error, :unexpected_stream}}
      end
    end)
  end

  @doc "Creates AUDIT_CHANGE_EVENTS or reconciles its limits without taking over a foreign stream."
  def ensure_stream(opts) do
    request = Keyword.get(opts, :api_request, &api_request/2)

    shape = %{
      "name" => @stream,
      "subjects" => @subjects,
      "retention" => "limits",
      "storage" => "file",
      "max_age" => Keyword.get(opts, :max_age_seconds, @default_max_age_seconds) * 1_000_000_000,
      "duplicate_window" => @duplicate_window_seconds * 1_000_000_000,
      "discard" => "old",
      "max_bytes" => Keyword.fetch!(opts, :max_bytes),
      "num_replicas" => Keyword.fetch!(opts, :replicas),
      "metadata" => %{"serviceradar.owner" => "core-elx"}
    }

    case JetstreamConsumer.stream_info(request, @stream) do
      :absent ->
        case request.("$JS.API.STREAM.CREATE." <> @stream, Jason.encode!(shape)) do
          {:ok, %{"config" => %{"name" => @stream}}} -> :ok
          _ -> {:error, :create_failed}
        end

      {:ok,
       %{
         "subjects" => @subjects,
         "storage" => "file",
         "retention" => "limits",
         "metadata" => %{"serviceradar.owner" => "core-elx"} = metadata
       } = config, stored} ->
        updated = config |> Map.merge(shape) |> Map.put("metadata", metadata)
        JetstreamConsumer.update_stream_if_changed(request, @stream, config, updated, stored)

      {:ok, _, _} ->
        {:error, :stream_config_conflict}

      {:error, _} = error ->
        error
    end
  end

  defp api_request(subject, payload) do
    with {:ok, conn} <- Connection.get(),
         {:ok, %{body: body}} <- Gnat.request(conn, subject, payload, receive_timeout: 5_000) do
      Jason.decode(body)
    end
  end

  defp validate_max_age_seconds!(seconds, _raw)
       when seconds >= @duplicate_window_seconds and seconds <= @max_age_ceiling,
       do: seconds

  defp validate_max_age_seconds!(_seconds, raw) do
    raise ArgumentError,
          "SERVICERADAR_JS_AUDIT_CHANGE_EVENTS_MAX_AGE must be between " <>
            "#{@duplicate_window_seconds}s and #{@max_age_ceiling}s, got #{inspect(raw)}"
  end
end
