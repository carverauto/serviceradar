defmodule ServiceRadar.Camera.RecordingEventRelay do
  @moduledoc """
  Coordinator-owned recording lifecycle delivery. The catalog transaction freezes
  each event in PostgreSQL. Drain in ID order and stop at the first missing PubAck.
  A crash between an acknowledgement and deletion reuses the same message ID.
  """

  use GenServer

  alias ServiceRadar.Infrastructure.HealthTracker
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.Repo

  require Logger

  @stream "CAMERA_RECORDING_EVENTS"
  @subject "camera.recording.blocks.v1"
  @subjects ["camera.recording.>"]
  @batch 100
  @table "platform.camera_recording_event_outbox"
  @max_age_env "SERVICERADAR_JS_CAMERA_RECORDING_EVENTS_MAX_AGE"
  @default_max_age_seconds 30 * 86_400
  # JetStream refuses a max_age shorter than the stream's duplicate window.
  @duplicate_window_seconds 120
  # JetStream holds max_age as signed 64-bit nanoseconds.
  @max_max_age_seconds div(9_223_372_036_854_775_807, 1_000_000_000)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How long the stream keeps an event when no retention is configured."
  @spec default_max_age_seconds() :: pos_integer()
  def default_max_age_seconds, do: @default_max_age_seconds

  @doc """
  Reads the stream retention from `#{@max_age_env}`.

  A missing or blank value yields `default_max_age_seconds/0`. Otherwise the
  value is a whole number of seconds, or of days with a `d` suffix (`45d`), of
  at least #{@duplicate_window_seconds} seconds, the stream's duplicate window,
  and at most #{@max_max_age_seconds} seconds, the longest age JetStream holds.
  Any other value raises an `ArgumentError` naming the variable, so boot fails.
  """
  @spec max_age_seconds_from_env!() :: pos_integer()
  def max_age_seconds_from_env! do
    value = System.get_env(@max_age_env, "")

    case parse_max_age(String.trim(value)) do
      {:ok, seconds} -> seconds
      :error -> invalid_max_age!(value)
    end
  end

  defp parse_max_age(""), do: {:ok, @default_max_age_seconds}

  defp parse_max_age(value) do
    case Integer.parse(value) do
      {days, "d"} -> within_stream_limits(days * 86_400)
      {seconds, ""} -> within_stream_limits(seconds)
      _ -> :error
    end
  end

  defp within_stream_limits(seconds)
       when seconds >= @duplicate_window_seconds and seconds <= @max_max_age_seconds,
       do: {:ok, seconds}

  defp within_stream_limits(_seconds), do: :error

  defp invalid_max_age!(value) do
    raise ArgumentError,
          "#{@max_age_env} must be a whole number of seconds, or of days with a d suffix, " <>
            "from #{@duplicate_window_seconds} to #{@max_max_age_seconds} seconds, got: #{inspect(value)}"
  end

  @impl true
  def init(_opts) do
    opts = Application.get_env(:serviceradar_core, __MODULE__, [])
    send(self(), :configure)
    {:ok, %{opts: opts, ready: false, degraded: false}}
  end

  @impl true
  def handle_info(:configure, state) do
    enabled = Keyword.get(state.opts, :enabled, false)

    case configure(enabled) do
      {:ok, %{num_rows: 1}} when enabled ->
        send(self(), :report)
        send(self(), :relay)
        {:noreply, state}

      {:ok, %{num_rows: 1}} ->
        {:noreply, state}

      _ ->
        Logger.warning("Recording event settings unavailable, retrying")
        Process.send_after(self(), :configure, 5000)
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
        Process.send_after(self(), :relay, if(count == @batch, do: 0, else: 1000))
        {:noreply, %{state | ready: true}}

      {:error, _} ->
        Logger.warning("Recording event relay stalled, retaining unacknowledged events")
        Process.send_after(self(), :relay, 5000)
        {:noreply, %{state | ready: false}}
    end
  end

  def handle_info(:report, state) do
    Process.send_after(self(), :report, 60_000)
    {:noreply, %{state | ready: false, degraded: report(state.degraded)}}
  end

  defp configure(enabled) do
    if Process.whereis(Repo) do
      Repo.query("UPDATE platform.camera_recording_event_settings SET enabled=$1 WHERE id", [
        enabled
      ])
    else
      {:error, :repo_unavailable}
    end
  end

  defp report(previous) do
    sql = """
    SELECT count(*), coalesce(extract(epoch from (timezone('UTC', now()) - min(inserted_at)))::bigint, 0)
    FROM #{@table}
    """

    case Repo.query(sql) do
      {:ok, %{rows: [[depth, age]]}} ->
        :telemetry.execute(
          [:serviceradar, :camera, :recording_event_outbox],
          %{depth: depth, oldest_age_seconds: age},
          %{}
        )

        degraded = age > 600

        if degraded == previous do
          previous
        else
          result =
            HealthTracker.record_state_change(:custom, "camera_recording_event_outbox",
              old_state: if(previous, do: :degraded, else: :healthy),
              new_state: if(degraded, do: :degraded, else: :healthy),
              reason: if(degraded, do: :outbox_relay_lagging, else: :outbox_relay_caught_up),
              metadata: %{"oldest_age_seconds" => age, "depth" => depth}
            )

          if match?({:ok, _}, result), do: degraded, else: previous
        end

      _ ->
        previous
    end
  end

  @doc "Publishes one ordered batch, retaining the first failed row and everything after it."
  def relay_once(opts \\ []) do
    with {:ok, %{rows: rows}} <-
           Repo.query("SELECT id,payload::text FROM #{@table} ORDER BY id LIMIT $1", [@batch],
             log: false
           ) do
      deliver(rows, opts)
    end
  end

  @doc false
  def deliver(rows, opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [id, body], {:ok, n} ->
      options =
        [
          msg_id: "camera_recording_event_outbox:#{id}",
          headers: [{"Nats-Expected-Stream", @stream}]
        ] ++
          Keyword.take(opts, [:request])

      with {:ok, %{stream: @stream}} <- JetStreamPublish.publish_acked(@subject, body, options),
           {:ok, _} <- Repo.query("DELETE FROM #{@table} WHERE id=$1", [id]) do
        {:cont, {:ok, n + 1}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
        _ -> {:halt, {:error, :unexpected_stream}}
      end
    end)
  end

  @doc "Creates the stream or reconciles its limits without taking over a foreign stream."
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
         {:ok, %{body: body}} <- Gnat.request(conn, subject, payload, receive_timeout: 5000) do
      Jason.decode(body)
    end
  end
end
