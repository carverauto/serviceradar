defmodule ServiceRadar.Camera.RecordingEventReplay do
  @moduledoc """
  Re-queues recording block events from the catalog, so a consumer can recover
  events that `CAMERA_RECORDING_EVENTS` no longer holds.

  The stream keeps events for a bounded age and size, and the outbox row is
  deleted once JetStream acknowledges it. The catalog keeps every entry, so it
  is the source a lost event is rebuilt from. A request on
  `camera.rpc.recording.replay.v1` names one event type and a time window. The
  responder inserts one outbox row per matching catalog entry, built by
  `platform.camera_recording_event_payload`, the function the catalog trigger
  uses, plus `"replay": true` and the request's consumer-chosen `request_id`
  as `replay_request_id`, so a consumer can tell when it has processed a page.
  The relay then publishes those rows like any other event, each under a new
  message ID.

  The subject is outside `camera.recording.>` on purpose: the stream captures
  that namespace, so a request published there would be stored as an event and
  acknowledged by JetStream instead of answered here.

  Entries are selected by the time the event describes: `sealed_at` for
  `block.cataloged`, `archived_at` for `block.archive_verified`. The same gates
  as the trigger apply: the entry is sealed, attached to a block and not
  quarantined, it is verified for `block.archive_verified`, and recording events
  are enabled; the settings row stays share-locked until the page is queued,
  so capture cannot be paused between admission and insertion. Replay also rebuilds `block.archive_verified` for a copy that was
  verified once, whatever its archive state now, while its archive receipt
  remains, timed by the receipt. Replaying never changes a catalog entry, so running the same
  request again queues the same events again; consumers deduplicate by
  `catalog_entry_id` and `event_type`.

  Requests are handled one at a time. Each queues at most 500 events, a window
  spans at most 90 days, and a request is refused with `busy` while the outbox
  already holds 500 or more rows, so a replay never delays live events by
  more than a few batches of the relay.

  The request and reply contract is in `docs/nvr-runtime.md`, "Replaying
  recording block events".
  """

  use GenServer

  alias ServiceRadar.Camera.RecordingEventRelay
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.Repo

  require Logger

  @subject "camera.rpc.recording.replay.v1"
  @queue_group "serviceradar-recording-event-replay"
  @max_window_us 90 * 86_400 * 1_000_000
  @max_limit 500
  @busy_depth 500
  @retry_ms 5_000
  @first_id "00000000-0000-0000-0000-000000000000"
  @sub_microsecond ~r/\.\d{7}/

  @page """
  WITH page AS (
    SELECT c.id, c.:position AS position
    FROM platform.camera_recording_catalog AS c
    WHERE c.recording_block_id IS NOT NULL
      AND c.quarantine_reason IS NULL
      AND c.local_state <> 'quarantined'
      :verified
      AND c.:position >= $1::timestamp AND c.:position < $2::timestamp
      AND c.:position >= $3::timestamp
      AND (c.:position, c.id) > ($3::timestamp, $4::uuid)
    ORDER BY c.:position, c.id
    LIMIT $5
  ),
  events AS (
    SELECT page.position, page.id, platform.camera_recording_event_payload(c, $6) AS payload
    FROM page
    JOIN platform.camera_recording_catalog AS c ON c.id = page.id
  ),
  queued AS (
    INSERT INTO platform.camera_recording_event_outbox(payload)
    SELECT payload || jsonb_build_object('replay', true, 'replay_request_id', $7::text)
    FROM events
    WHERE payload IS NOT NULL
    ORDER BY position, id
    RETURNING 1
  ),
  last AS (SELECT position, id FROM page ORDER BY position DESC, id DESC LIMIT 1)
  SELECT (SELECT count(*) FROM queued), (SELECT count(*) FROM page),
         (SELECT position FROM last), (SELECT id FROM last)
  """

  @queries %{
    "block.cataloged" =>
      @page |> String.replace(":position", "sealed_at") |> String.replace(":verified", ""),
    "block.archive_verified" =>
      @page
      |> String.replace(":position", "archived_at")
      |> String.replace(
        ":verified",
        "AND (c.archive_state = 'verified' OR c.nvr_archive_receipt_id IS NOT NULL)"
      )
  }

  @admission """
  SELECT s.enabled,
         (SELECT count(*) FROM (
            SELECT 1 FROM platform.camera_recording_event_outbox LIMIT $1
          ) AS queued)
  FROM platform.camera_recording_event_settings AS s
  FOR SHARE OF s
  """

  @doc "The request/reply subject this responder serves."
  @spec subject() :: String.t()
  def subject, do: @subject

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    relay = Application.get_env(:serviceradar_core, RecordingEventRelay, [])

    if Keyword.get(relay, :enabled, false) do
      send(self(), :subscribe)
      {:ok, %{conn: nil}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:subscribe, state) do
    with {:ok, conn} <- Connection.get(),
         {:ok, _sid} <- Gnat.sub(conn, self(), @subject, queue_group: @queue_group) do
      Process.monitor(conn)
      {:noreply, %{state | conn: conn}}
    else
      _ ->
        Process.send_after(self(), :subscribe, @retry_ms)
        {:noreply, state}
    end
  end

  def handle_info({:msg, %{topic: @subject, body: body, reply_to: reply_to}}, state)
      when is_binary(reply_to) and reply_to != "" do
    reply = replay(body)
    _ = Gnat.pub(state.conn, reply_to, Jason.encode!(reply))
    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, conn, _reason}, %{conn: conn} = state) do
    Process.send_after(self(), :subscribe, @retry_ms)
    {:noreply, %{state | conn: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc """
  Returns `request_id`, `queued` and `next_cursor` on success or an `error` code.
  """
  @spec replay(binary()) :: map()
  def replay(body) do
    with {:ok, request} <- decode(body),
         {:ok, reply} <- admit_and_queue(request) do
      reply
    else
      {:error, code} -> %{"error" => Atom.to_string(code)}
    end
  end

  defp admit_and_queue(request) do
    Repo.transaction(fn ->
      with :ok <- admit(),
           {:ok, reply} <- queue(request) do
        reply
      else
        {:error, code} -> Repo.rollback(code)
      end
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp decode(body) do
    with {:ok, %{} = fields} <- decode_json(body),
         {:ok, request_id} <- request_id(fields["request_id"]),
         {:ok, kind} <- event_type(fields["event_type"]),
         {:ok, from, to} <- window(fields["from"], fields["to"]),
         {:ok, limit} <- limit(Map.get(fields, "limit")),
         {:ok, cursor} <- cursor(Map.get(fields, "cursor"), from, to) do
      {:ok,
       %{request_id: request_id, kind: kind, from: from, to: to, limit: limit, cursor: cursor}}
    end
  end

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, %{} = fields} -> {:ok, fields}
      _ -> {:error, :invalid_request}
    end
  end

  defp request_id(id) when is_binary(id) and byte_size(id) == 36 do
    case Ecto.UUID.cast(id) do
      {:ok, _uuid} -> {:ok, id}
      :error -> {:error, :invalid_request_id}
    end
  end

  defp request_id(_), do: {:error, :invalid_request_id}

  defp event_type(kind) when is_map_key(@queries, kind), do: {:ok, kind}
  defp event_type(_), do: {:error, :invalid_event_type}

  defp window(from, to) do
    with {:ok, from} <- timestamp(from),
         {:ok, to} <- timestamp(to),
         span when span > 0 <- to - from,
         true <- span <= @max_window_us do
      {:ok, from, to}
    else
      false -> {:error, :window_too_large}
      {:error, :invalid_window_precision} = error -> error
      _ -> {:error, :invalid_window}
    end
  end

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        if Regex.match?(@sub_microsecond, value),
          do: {:error, :invalid_window_precision},
          else: {:ok, DateTime.to_unix(datetime, :microsecond)}

      _ ->
        :error
    end
  end

  defp timestamp(_), do: :error

  defp limit(nil), do: {:ok, @max_limit}
  defp limit(limit) when is_integer(limit) and limit in 1..@max_limit, do: {:ok, limit}
  defp limit(_), do: {:error, :invalid_limit}

  defp cursor(nil, from, _to), do: {:ok, {from, @first_id}}

  defp cursor(cursor, from, to) when is_binary(cursor) do
    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         [micros, id] <- String.split(decoded, ".", parts: 2),
         {position, ""} when position >= from and position < to <- Integer.parse(micros),
         {:ok, id} <- Ecto.UUID.cast(id) do
      {:ok, {position, id}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor(_, _from, _to), do: {:error, :invalid_cursor}

  defp encode_cursor(position, id), do: Base.url_encode64("#{position}.#{id}", padding: false)

  defp admit do
    case Repo.query(@admission, [@busy_depth], log: false) do
      {:ok, %{rows: [[true, depth]]}} when depth >= @busy_depth -> {:error, :busy}
      {:ok, %{rows: [[true, _depth]]}} -> :ok
      {:ok, %{rows: _disabled}} -> {:error, :recording_events_disabled}
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp queue(%{
         request_id: request_id,
         kind: kind,
         from: from,
         to: to,
         limit: limit,
         cursor: {position, id}
       }) do
    params = [
      naive(from),
      naive(to),
      naive(position),
      Ecto.UUID.dump!(id),
      limit,
      kind,
      request_id
    ]

    case Repo.query(Map.fetch!(@queries, kind), params, timeout: 30_000) do
      {:ok, %{rows: [[queued, scanned, last_position, last_id]]}} ->
        next =
          if scanned == limit,
            do: encode_cursor(micros(last_position), Ecto.UUID.load!(last_id))

        Logger.info("Recording event replay queued events",
          event_type: kind,
          queued: queued,
          scanned: scanned
        )

        {:ok, %{"request_id" => request_id, "queued" => queued, "next_cursor" => next}}

      {:error, reason} ->
        Logger.warning("Recording event replay failed", reason: inspect(reason))
        {:error, :unavailable}
    end
  end

  defp naive(micros) do
    micros |> DateTime.from_unix!(:microsecond) |> DateTime.to_naive()
  end

  defp micros(%NaiveDateTime{} = position) do
    position |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)
  end
end
