defmodule ServiceRadar.Webhooks.RecordConsumer do
  @moduledoc """
  Supervised JetStream pull consumer for agent-relayed webhook records on
  `addons.records.webhook.v1` (stream `ADDON_RECORDS`, owned by
  `ServiceRadar.Edge.AddonRecordsStream`).

  Validates attested relay headers (`sr-agent-id`, `sr-addon-instance`),
  assignment enablement, and package `record-relay:v1` approval before
  applying `applied.v1` revisions or delivering `github.v1` payloads through
  `ServiceRadar.Webhooks.Ingress`.

  Uses a persistent wildcard inbox subscription per connection and `no_wait: true`
  pulls (without `expires`) so idle polling does not churn `Gnat.sub`/`Gnat.unsub`.
  """

  use GenServer

  alias Ash.Error.Unknown
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Webhooks.Edge
  alias ServiceRadar.Webhooks.Endpoint
  alias ServiceRadar.Webhooks.GitHub
  alias ServiceRadar.Webhooks.Ingress

  require Logger

  @actor SystemActor.system(:webhook_edge)
  @durable_name "serviceradar-webhook-records"
  @subject "addons.records.webhook.v1"
  @ack_wait_ns 30_000_000_000
  @max_ack_pending 256
  @default_batch_size 10
  @default_pull_interval_ms 500
  @default_first_receive_timeout_ms 250
  @default_next_receive_timeout_ms 100

  defstruct [
    :connect_fun,
    :ensure_durable_fun,
    :consume_fun,
    :batch_size,
    :pull_interval_ms,
    :inbox_prefix,
    :polling_ref,
    :polling_inbox,
    inflight: %{},
    subscriptions: %{},
    ensured_conns: MapSet.new(),
    conn_monitors: %{},
    failures: 0,
    acked: 0,
    nacked: 0,
    rejected: 0
  ]

  @doc "The JetStream stream carrying relayed webhook records."
  @spec stream_name() :: String.t()
  def stream_name, do: AddonRecordsStream.stream_name()

  @doc "The durable pull consumer name."
  @spec durable_name() :: String.t()
  def durable_name, do: @durable_name

  @doc "The JetStream filter subject for webhook relay records."
  @spec subject() :: String.t()
  def subject, do: @subject

  @doc "Options passed to `ServiceRadar.NATS.JetstreamConsumer.ensure_durable/2`."
  @spec durable_options() :: keyword()
  def durable_options do
    [
      stream_name: stream_name(),
      consumer_name: @durable_name,
      filter_subject: @subject,
      description: "Webhook relay record consumer for #{@subject}",
      ensure_stream: false,
      allow_stream_fallback: false,
      ack_policy: :explicit,
      ack_wait: @ack_wait_ns,
      max_deliver: -1,
      max_ack_pending: @max_ack_pending
    ]
  end

  @doc """
  Encodes a JetStream pull request payload using `no_wait: true` without
  `expires` so the broker returns queued messages (or a 404 status) immediately.
  """
  @spec pull_request_payload(pos_integer()) :: String.t()
  def pull_request_payload(batch) when is_integer(batch) and batch >= 1 do
    Jason.encode!(%{batch: batch, no_wait: true})
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Returns consumer delivery counters."
  @spec stats(GenServer.server()) :: map()
  def stats(server \\ __MODULE__), do: GenServer.call(server, :stats)

  @doc """
  Processes a batch of plain message maps (`%{metadata: %{headers: _, subject: _}, data: _}`).

  Halts with `{:error, :webhook_publish_failed}` on `:unavailable`, logs and skips
  `:rejected` records, and counts every other outcome.
  """
  @spec process_batch([map()]) :: {:ok, non_neg_integer()} | {:error, :webhook_publish_failed}
  def process_batch(messages) do
    Enum.reduce_while(messages, {:ok, 0}, fn message, {:ok, count} ->
      case process_message(message) do
        :unavailable ->
          {:halt, {:error, :webhook_publish_failed}}

        :rejected ->
          Logger.warning("Rejected invalid or unassigned webhook relay record")
          {:cont, {:ok, count}}

        _ ->
          {:cont, {:ok, count + 1}}
      end
    end)
  end

  @doc """
  Validates and applies a single attested webhook relay record message.
  """
  @spec process_message(map()) :: term()
  def process_message(%{metadata: %{headers: headers, subject: @subject}, data: bytes}) do
    with agent when is_binary(agent) <- header(headers, "sr-agent-id"),
         instance when is_binary(instance) <- header(headers, "sr-addon-instance"),
         {:ok, %{"assignment" => ^instance} = record} <- Jason.decode(bytes),
         {:ok, assignment} <- Ecto.UUID.cast(instance),
         {:ok, %{enabled: true, agent_uid: ^agent, addon_id: "webhook", addon_package: package}} <-
           Ash.get(AddonAssignment, assignment, actor: @actor, load: [:addon_package]),
         true <- Edge.relay_approved?(package) do
      apply_record(record, assignment)
    else
      {:error, %Unknown{}} -> :unavailable
      _ -> :rejected
    end
  end

  def process_message(_), do: :rejected

  @doc """
  Handles a single pulled JetStream message, invoking `consume_fun` and sending
  `+ACK` for accepted or rejected records and `-NAK` for unavailable/raised failures.
  """
  @spec handle_delivery(map(), (String.t() -> any()), keyword()) ::
          {:ok, term()} | {:rejected, :invalid} | {:error, :webhook_publish_failed}
  def handle_delivery(%{body: body} = msg, ack_fun, opts \\ [])
      when is_binary(body) and is_function(ack_fun, 1) do
    consume_fun = Keyword.get(opts, :consume_fun, &process_message/1)
    record_msg = to_record_message(msg)

    outcome =
      try do
        consume_fun.(record_msg)
      rescue
        error ->
          Logger.warning("Webhook record processing failed",
            subject: Map.get(msg, :topic),
            error: inspect(error)
          )

          :unavailable
      catch
        :exit, reason ->
          Logger.warning("Webhook record processing exited",
            subject: Map.get(msg, :topic),
            reason: inspect(reason)
          )

          :unavailable
      end

    case outcome do
      :unavailable ->
        ack_fun.("-NAK")
        {:error, :webhook_publish_failed}

      :rejected ->
        Logger.warning("Rejected invalid or unassigned webhook relay record")
        ack_fun.("+ACK")
        {:rejected, :invalid}

      result ->
        ack_fun.("+ACK")
        {:ok, result}
    end
  end

  @impl true
  def init(opts) do
    state = %__MODULE__{
      connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
      ensure_durable_fun:
        Keyword.get(opts, :ensure_durable_fun, &JetstreamConsumer.ensure_durable/2),
      consume_fun: Keyword.get(opts, :consume_fun, &process_message/1),
      batch_size: Keyword.get(opts, :batch_size, @default_batch_size),
      pull_interval_ms: Keyword.get(opts, :pull_interval_ms, @default_pull_interval_ms),
      inbox_prefix: Keyword.get_lazy(opts, :inbox_prefix, &generate_inbox_prefix/0)
    }

    if Keyword.get(opts, :poll_on_boot, true) do
      send(self(), :poll)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    {:reply, %{acked: state.acked, nacked: state.nacked, rejected: state.rejected}, state}
  end

  def handle_call({:register_pull, conn, inbox, task_pid}, _from, state) do
    case ensure_wildcard_subscription(conn, state) do
      {:ok, next_state} ->
        {:reply, :ok, %{next_state | inflight: Map.put(next_state.inflight, inbox, task_pid)}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:unregister_pull, inbox, task_pid}, state) do
    inflight =
      if Map.get(state.inflight, inbox) == task_pid do
        Map.delete(state.inflight, inbox)
      else
        state.inflight
      end

    {:noreply, %{state | inflight: inflight}}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.subscriptions, fn {conn, sid} ->
      safe_unsub(conn, sid)
    end)

    :ok
  end

  @impl true
  def handle_info(:poll, %{polling_ref: ref} = state) when is_reference(ref) do
    {:noreply, state}
  end

  def handle_info(:poll, state) do
    {:noreply, start_pull(state)}
  end

  def handle_info(
        {ref, {:ok, conn, newly_ensured, acked, nacked, rejected}},
        %{polling_ref: ref} = state
      ) do
    Process.demonitor(ref, [:flush])
    state = clear_polling(state)

    ensured_conns =
      if newly_ensured, do: MapSet.put(state.ensured_conns, conn), else: state.ensured_conns

    next_state = %{
      state
      | ensured_conns: ensured_conns,
        failures: 0,
        acked: state.acked + acked,
        nacked: state.nacked + nacked,
        rejected: state.rejected + rejected
    }

    if acked + rejected > 0 do
      send(self(), :poll)
    else
      Process.send_after(self(), :poll, next_state.pull_interval_ms)
    end

    {:noreply, next_state}
  end

  def handle_info({ref, {:retry, reason}}, %{polling_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    state = clear_polling(state)
    failures = state.failures + 1
    delay = ConsumerSetup.retry_delay(failures)

    Logger.debug("Webhook RecordConsumer retrying in #{delay}ms", reason: inspect(reason))
    Process.send_after(self(), :poll, delay)

    {:noreply, %{state | failures: failures}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{polling_ref: ref} = state) do
    state = clear_polling(state)
    failures = state.failures + 1
    delay = ConsumerSetup.retry_delay(failures)
    Process.send_after(self(), :poll, delay)
    {:noreply, %{state | failures: failures}}
  end

  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state)
      when is_map_key(state.conn_monitors, mon_ref) do
    {conn, conn_monitors} = Map.pop!(state.conn_monitors, mon_ref)

    {:noreply,
     %{
       state
       | conn_monitors: conn_monitors,
         subscriptions: Map.delete(state.subscriptions, conn),
         ensured_conns: MapSet.delete(state.ensured_conns, conn)
     }}
  end

  def handle_info({:msg, %{topic: topic} = msg}, state) do
    case Map.get(state.inflight, topic) do
      pid when is_pid(pid) ->
        if Process.alive?(pid) do
          send(pid, {:msg, msg})
        else
          nak_stray_message(msg, state)
        end

      nil ->
        nak_stray_message(msg, state)
    end

    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp start_pull(state) do
    inbox_prefix = state.inbox_prefix || generate_inbox_prefix()
    inbox = "#{inbox_prefix}.#{System.unique_integer([:positive])}"
    consumer = self()
    connect_fun = state.connect_fun
    ensure_durable_fun = state.ensure_durable_fun
    consume_fun = state.consume_fun
    batch_size = state.batch_size
    ensured_conns = state.ensured_conns

    task =
      Task.async(fn ->
        run_pull(
          consumer,
          inbox,
          connect_fun,
          ensure_durable_fun,
          consume_fun,
          batch_size,
          ensured_conns
        )
      end)

    %{
      state
      | inbox_prefix: inbox_prefix,
        polling_ref: task.ref,
        polling_inbox: inbox
    }
  end

  defp run_pull(
         consumer,
         inbox,
         connect_fun,
         ensure_durable_fun,
         consume_fun,
         batch_size,
         ensured_conns
       ) do
    with {:ok, conn} <- connect_fun.(),
         {:ok, newly_ensured} <- ensure_durable_once(conn, ensured_conns, ensure_durable_fun) do
      {acked, nacked, rejected} = fetch_batch(consumer, conn, inbox, consume_fun, batch_size)
      {:ok, conn, newly_ensured, acked, nacked, rejected}
    else
      {:error, reason} -> {:retry, reason}
      other -> {:retry, other}
    end
  rescue
    error -> {:retry, error}
  catch
    :exit, reason -> {:retry, reason}
  end

  defp ensure_durable_once(conn, ensured_conns, ensure_durable_fun) do
    if MapSet.member?(ensured_conns, conn) do
      {:ok, false}
    else
      case ensure_durable_fun.(conn, durable_options()) do
        {:ok, _} -> {:ok, true}
        :ok -> {:ok, true}
        {:error, _} = error -> error
      end
    end
  end

  defp fetch_batch(consumer, conn, inbox, consume_fun, batch_size) do
    request_subject = "$JS.API.CONSUMER.MSG.NEXT.#{stream_name()}.#{@durable_name}"
    payload = pull_request_payload(batch_size)

    case GenServer.call(consumer, {:register_pull, conn, inbox, self()}, 5_000) do
      :ok ->
        try do
          case Gnat.pub(conn, request_subject, payload, reply_to: inbox) do
            :ok ->
              drain_messages(
                conn,
                consume_fun,
                batch_size,
                0,
                0,
                0,
                @default_first_receive_timeout_ms
              )

            _ ->
              {0, 0, 0}
          end
        after
          GenServer.cast(consumer, {:unregister_pull, inbox, self()})
        end

      _ ->
        {0, 0, 0}
    end
  end

  defp drain_messages(_conn, _consume_fun, batch_size, acked, nacked, rejected, _timeout_ms)
       when acked + nacked + rejected >= batch_size, do: {acked, nacked, rejected}

  defp drain_messages(conn, consume_fun, batch_size, acked, nacked, rejected, timeout_ms) do
    receive do
      {:msg, %{reply_to: reply_to} = msg} when is_binary(reply_to) and reply_to != "" ->
        ack_fun = fn signal -> Gnat.pub(conn, reply_to, signal) end

        case handle_delivery(msg, ack_fun, consume_fun: consume_fun) do
          {:ok, _} ->
            drain_messages(
              conn,
              consume_fun,
              batch_size,
              acked + 1,
              nacked,
              rejected,
              @default_next_receive_timeout_ms
            )

          {:rejected, :invalid} ->
            drain_messages(
              conn,
              consume_fun,
              batch_size,
              acked,
              nacked,
              rejected + 1,
              @default_next_receive_timeout_ms
            )

          {:error, _} ->
            drain_messages(
              conn,
              consume_fun,
              batch_size,
              acked,
              nacked + 1,
              rejected,
              @default_next_receive_timeout_ms
            )
        end

      {:msg, _status_msg} ->
        {acked, nacked, rejected}
    after
      timeout_ms ->
        {acked, nacked, rejected}
    end
  end

  defp ensure_wildcard_subscription(conn, state) when is_map_key(state.subscriptions, conn) do
    {:ok, state}
  end

  defp ensure_wildcard_subscription(conn, state) do
    prefix = state.inbox_prefix || generate_inbox_prefix()
    wildcard = "#{prefix}.*"

    case safe_sub(conn, wildcard) do
      {:ok, sid} ->
        mon_ref = if is_pid(conn), do: Process.monitor(conn)

        conn_monitors =
          if mon_ref, do: Map.put(state.conn_monitors, mon_ref, conn), else: state.conn_monitors

        {:ok,
         %{
           state
           | inbox_prefix: prefix,
             subscriptions: Map.put(state.subscriptions, conn, sid),
             conn_monitors: conn_monitors
         }}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, other}
    end
  end

  defp clear_polling(state) do
    inflight =
      if state.polling_inbox,
        do: Map.delete(state.inflight, state.polling_inbox),
        else: state.inflight

    %{state | polling_ref: nil, polling_inbox: nil, inflight: inflight}
  end

  defp nak_stray_message(%{reply_to: reply_to} = msg, state)
       when is_binary(reply_to) and reply_to != "" do
    conn = Map.get(msg, :gnat) || Enum.at(Map.keys(state.subscriptions), 0)

    if conn do
      Task.start(fn ->
        try do
          Gnat.pub(conn, reply_to, "-NAK")
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end
      end)
    end
  end

  defp nak_stray_message(_msg, _state), do: :ok

  defp safe_sub(conn, subject) do
    Gnat.sub(conn, self(), subject)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp safe_unsub(conn, sid) do
    Gnat.unsub(conn, sid)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp generate_inbox_prefix do
    "_INBOX.webhook_records." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end

  defp to_record_message(msg) do
    %{
      metadata: %{
        headers: Map.get(msg, :headers) || [],
        subject: Map.get(msg, :topic)
      },
      data: Map.get(msg, :body)
    }
  end

  defp apply_record(
         %{"schema" => "applied.v1", "revision" => revision, "received_at" => time},
         assignment
       )
       when is_binary(revision) and is_binary(time) do
    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, revision),
         {:ok, at, _} <- DateTime.from_iso8601(time) do
      ServiceRadar.Repo.query!(
        """
        UPDATE platform.webhook_endpoints SET applied_revision=$2, applied_at=$3
        WHERE assignment_id=$1 AND (applied_at IS NULL OR applied_at < $3)
        """,
        [Ecto.UUID.dump!(assignment), revision, DateTime.to_naive(at)]
      )

      :applied
    else
      _ -> :rejected
    end
  end

  defp apply_record(
         %{
           "schema" => "github.v1",
           "endpoint" => id,
           "delivery" => delivery,
           "kind" => kind,
           "received_at" => received,
           "payload" => payload
         },
         assignment
       ) do
    with true <- is_binary(received),
         {:ok, received_at, _} <- DateTime.from_iso8601(received),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, uuid} <- Ecto.UUID.cast(delivery),
         true <- kind == "ping" or kind in GitHub.events(),
         {:ok, %{enabled: true, assignment_id: ^assignment} = ep} <-
           Ash.get(Endpoint, id, actor: @actor) do
      Ingress.deliver(ep, uuid, kind, payload, received_at)
    else
      {:error, %Unknown{}} -> :unavailable
      _ -> :rejected
    end
  end

  defp apply_record(_, _), do: :rejected

  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if is_binary(k) and String.downcase(k) == name, do: List.first(List.wrap(v))
    end)
  end

  defp header(_, _), do: nil
end
