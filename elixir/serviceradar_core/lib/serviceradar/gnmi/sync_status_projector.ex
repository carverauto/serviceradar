defmodule ServiceRadar.Gnmi.SyncStatusProjector do
  @moduledoc """
  Coordinator-owned NATS JetStream pull consumer that projects collector OCSF
  `1008` lifecycle events (`events.ocsf.gnmi.v1`) onto
  `ServiceRadar.Gnmi.GnmiTargetAssignment`.

  Attaches a filtered durable pull consumer (`serviceradar-gnmi-sync-status`) to
  the existing `events` JetStream stream so both hub-published and
  edge-leaf-sourced gNMI lifecycle events transition assignments from
  `:pending` to `:synced` (recording `last_puback_at`), record `:failed` setup /
  credential errors, and accumulate `gap_count` on stream gaps.
  """

  use GenServer

  alias Gnat.Jetstream.API.Consumer, as: JetstreamConsumerApi
  alias Gnat.Jetstream.API.Util
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.ConsumerSetup
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.SnapshotIngestor

  require Ash.Query
  require Logger

  @stream_name "events"
  @durable_name "serviceradar-gnmi-sync-status"
  @filter_subject "events.ocsf.gnmi.v1"
  @pull_batch_size 16
  @pull_expires_ms 2_000
  @pull_expires_ns @pull_expires_ms * 1_000_000
  @pull_deadline_ms @pull_expires_ms + 1_000
  @idle_poll_ms 2_500
  @max_deliver 5

  @failure_reasons [
    "subscribe_setup_failed",
    "dialout_subscribe_failed",
    "missing_credential_grant",
    "credential_redeem_failed",
    "credential_expired_or_revoked"
  ]

  @gap_reasons [
    "lease_expired_unconfirmed",
    "unconfirmed_batches_on_close",
    "stream_error",
    "atomic notification exceeds batch limit",
    "sample exceeds batch limit"
  ]

  defstruct [
    :nats,
    :conn,
    :monitor,
    :pull_subject,
    :sub_sid,
    :timer_ref,
    :pull_id,
    connected: false,
    connect_failures: 0,
    pull_inflight: 0
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @spec filter_subject() :: String.t()
  def filter_subject, do: @filter_subject

  @spec durable_name() :: String.t()
  def durable_name, do: @durable_name

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = Config.load()

    state = %__MODULE__{
      nats: Keyword.get(opts, :nats, config.nats)
    }

    send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_info(:connect, state) do
    state = cancel_timer(state)

    case ConsumerSetup.open(state.nats) do
      {:ok, conn, monitor} ->
        pull_subject = "_INBOX.gnmi_sync_status.#{:erlang.unique_integer([:positive])}"

        with :ok <- ensure_pull_consumer(conn),
             {:ok, sid} <- Gnat.sub(conn, self(), pull_subject) do
          Logger.info(
            "Gnmi.SyncStatusProjector connected to JetStream stream #{@stream_name} (#{@filter_subject})"
          )

          state = %{
            state
            | conn: conn,
              monitor: monitor,
              pull_subject: pull_subject,
              sub_sid: sid,
              connected: true,
              connect_failures: 0,
              pull_inflight: 0,
              pull_id: nil
          }

          {:noreply, request_batch(state)}
        else
          {:error, reason} ->
            ConsumerSetup.close(conn)
            Process.demonitor(monitor, [:flush])
            schedule_reconnect(state, reason)
        end

      {:error, reason} ->
        schedule_reconnect(state, reason)
    end
  end

  def handle_info(:poll, %{connected: true, pull_inflight: 0} = state) do
    {:noreply, request_batch(%{state | timer_ref: nil})}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:pull_timeout, pull_id}, %{connected: true, pull_id: pull_id} = state) do
    {:noreply, schedule_idle_poll(%{state | timer_ref: nil})}
  end

  def handle_info({:pull_timeout, _stale_pull_id}, state), do: {:noreply, state}

  def handle_info(
        {:msg, %{body: "", topic: topic}},
        %{connected: true, pull_subject: topic} = state
      ) do
    {:noreply, schedule_idle_poll(state)}
  end

  def handle_info({:msg, %{reply_to: reply_to}}, %{connected: true} = state)
      when not is_binary(reply_to) or reply_to == "" do
    {:noreply, schedule_idle_poll(state)}
  end

  def handle_info({:msg, %{body: body, reply_to: reply_to} = msg}, %{connected: true} = state)
      when is_binary(body) and is_binary(reply_to) and reply_to != "" do
    _ = handle_delivery(msg, &ack(state.conn, reply_to, &1))

    remaining = max(state.pull_inflight - 1, 0)

    next_state =
      if remaining == 0 do
        request_batch(%{state | pull_inflight: 0, pull_id: nil})
      else
        %{state | pull_inflight: remaining}
      end

    {:noreply, next_state}
  end

  def handle_info({:DOWN, monitor, :process, pid, reason}, %{monitor: monitor} = state) do
    state = cancel_timer(state)

    {outcome, failures, delay} =
      ConsumerSetup.reconnect_after_down(pid, reason, state.connect_failures)

    case outcome do
      :planned ->
        Logger.debug(
          "Gnmi.SyncStatusProjector NATS session grant expired; reconnecting to re-authenticate"
        )

      :failed ->
        Logger.warning(
          "Gnmi.SyncStatusProjector connection failed: #{inspect(reason)}, retrying in #{delay}ms"
        )
    end

    timer_ref = Process.send_after(self(), :connect, delay)

    {:noreply,
     %{
       state
       | conn: nil,
         monitor: nil,
         pull_subject: nil,
         sub_sid: nil,
         connected: false,
         pull_inflight: 0,
         pull_id: nil,
         timer_ref: timer_ref,
         connect_failures: failures
     }}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = cancel_timer(state)
    ConsumerSetup.close(state.conn)
  end

  @doc """
  Projects a pulled JetStream message and settles it with `+ACK` for applied,
  stale, or ignored events and `-NAK` for transient failures or missing rows.
  """
  @spec handle_delivery(map(), (String.t() -> any()), keyword()) ::
          {:ok, :updated | :stale | :not_found} | :ignored | {:error, :transient}
  def handle_delivery(%{body: body}, ack_fun, opts \\ [])
      when is_binary(body) and is_function(ack_fun, 1) do
    result = project_payload(body, opts)

    signal =
      case result do
        {:ok, :updated} -> "+ACK"
        {:ok, :stale} -> "+ACK"
        :ignored -> "+ACK"
        {:ok, :not_found} -> "-NAK"
        {:error, :transient} -> "-NAK"
      end

    _ = ack_fun.(signal)
    result
  end

  @doc """
  Decodes an OTLP `KeyValueList` (or JSON) gNMI OCSF event payload and projects
  `class_uid: 1008` lifecycle transitions onto the matching `GnmiTargetAssignment`.
  """
  @spec project_payload(binary(), keyword()) ::
          {:ok, :updated | :stale | :not_found} | :ignored | {:error, :transient}
  def project_payload(body, opts \\ []) when is_binary(body) do
    case decode_event(body) do
      {:ok, event} ->
        case parse_lifecycle_event(event) do
          {:ok, parsed} ->
            apply_transition(parsed, opts)

          :ignored ->
            case parse_routing_event(event) do
              {:ok, routing_event} -> apply_routing_event(routing_event, opts)
              :ignored -> :ignored
            end
        end

      {:error, _reason} ->
        :ignored
    end
  end

  @doc """
  Parses an already-decoded OCSF `4001` gNMI routing state-transition event
  into a normalized payload for `ServiceRadar.Routing.SnapshotIngestor.ingest_gnmi_event/2`.
  """
  @spec parse_routing_event(map()) :: {:ok, map()} | :ignored
  def parse_routing_event(%{"class_uid" => 4001} = event) do
    with {:ok, event_kind, inferred_protocol} <- classify_routing_event_kind(event),
         device_uid when is_binary(device_uid) and device_uid != "" <-
           nested_string(event, ["device", "uid"]),
         state_val when is_binary(state_val) and state_val != "" <-
           nested_string(event, ["unmapped", "state"]),
         {:ok, event_time} <- parse_event_time(event["time"]) do
      attrs =
        case get_in(event, ["unmapped", "attributes"]) do
          %{} = map -> map
          _ -> %{}
        end

      base = %{
        event_kind: event_kind,
        device_uid: device_uid,
        observed_at: event_time,
        state: state_val,
        vrf: attrs["network_instance"] || attrs["vrf"] || "default",
        peer_ip: attrs["neighbor"] || attrs["neighbor-address"] || attrs["peer_ip"],
        local_ip: attrs["local_address"] || attrs["local_ip"],
        remote_asn: attrs["peer_as"] || attrs["remote_asn"],
        interface_name: attrs["interface"] || attrs["interface_id"] || attrs["id"] || "",
        level_or_area:
          attrs["level"] || attrs["level_number"] || attrs["area"] || attrs["identifier"],
        neighbor_id:
          attrs["neighbor_id"] || attrs["system_id"] || attrs["router_id"] || attrs["neighbor"] ||
            "",
        neighbor_ip: attrs["neighbor"] || attrs["neighbor_ip"],
        local_disc: parse_opt_int(attrs["local_discriminator"] || attrs["local-discriminator"]),
        remote_disc:
          parse_opt_int(attrs["remote_discriminator"] || attrs["remote-discriminator"]),
        remote_ip:
          attrs["remote_address"] || attrs["remote_ip"] || attrs["peer"] || attrs["neighbor"]
      }

      protocol = attrs["protocol"] || inferred_protocol
      {:ok, if(protocol, do: Map.put(base, :protocol, protocol), else: base)}
    else
      _ -> :ignored
    end
  end

  def parse_routing_event(_), do: :ignored

  defp classify_routing_event_kind(%{"message" => msg}) when is_binary(msg) do
    cond do
      String.starts_with?(msg, "gNMI BGP session-state transition on ") ->
        {:ok, "bgp_session_state", nil}

      String.starts_with?(msg, "gNMI IS-IS adjacency-state transition on ") ->
        {:ok, "isis_adjacency_state", "isis"}

      String.starts_with?(msg, "gNMI OSPFv3 neighbor-state transition on ") ->
        {:ok, "ospf_neighbor_state", "ospfv3"}

      String.starts_with?(msg, "gNMI OSPF neighbor-state transition on ") ->
        {:ok, "ospf_neighbor_state", "ospf"}

      String.starts_with?(msg, "gNMI BFD session-state transition on ") ->
        {:ok, "bfd_session_state", nil}

      true ->
        :ignored
    end
  end

  defp classify_routing_event_kind(_), do: :ignored

  defp parse_opt_int(val) when is_integer(val) and val > 0, do: val

  defp parse_opt_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_opt_int(_), do: nil

  defp apply_routing_event(routing_event, opts) do
    ingest_fun = Keyword.get(opts, :ingest_routing, &default_ingest_routing/2)

    case ingest_fun.(routing_event, opts) do
      :ok -> {:ok, :updated}
      {:ok, _} -> {:ok, :updated}
      {:error, _reason} -> {:error, :transient}
    end
  end

  defp default_ingest_routing(routing_event, opts) do
    if Keyword.has_key?(opts, :repo) or Process.whereis(Repo) do
      SnapshotIngestor.ingest_gnmi_event(routing_event, opts)
    else
      {:error, :repo_unavailable}
    end
  end

  @doc """
  Parses an already-decoded OCSF event map into a normalized gNMI lifecycle
  transition, or returns `:ignored` for non-1008 or incomplete events.
  """
  @spec parse_lifecycle_event(map()) :: {:ok, map()} | :ignored
  def parse_lifecycle_event(%{} = event) do
    with 1008 <- event["class_uid"],
         activity_id when is_integer(activity_id) <- event["activity_id"],
         status_id when is_integer(status_id) <- event["status_id"],
         device_uid when is_binary(device_uid) <- nested_string(event, ["device", "uid"]),
         pool_id when is_binary(pool_id) <- nested_string(event, ["unmapped", "pool_id"]),
         reason when is_binary(reason) <- nested_string(event, ["unmapped", "reason"]),
         {:ok, event_time} <- parse_event_time(event["time"]),
         {:ok, transition} <- classify_transition(activity_id, status_id, reason) do
      {:ok,
       Map.merge(transition, %{
         pool_id: pool_id,
         device_uid: device_uid,
         event_time: event_time
       })}
    else
      _ -> :ignored
    end
  end

  def parse_lifecycle_event(_), do: :ignored

  defp classify_transition(1, 1, "synchronized") do
    {:ok, %{kind: :synced, redacted_error: nil}}
  end

  defp classify_transition(2, 2, reason) when reason in @failure_reasons do
    {:ok, %{kind: :failed, redacted_error: reason}}
  end

  defp classify_transition(2, 2, reason) when reason in @gap_reasons do
    {:ok, %{kind: :gap, redacted_error: nil}}
  end

  defp classify_transition(_activity_id, _status_id, _reason), do: :ignored

  defp apply_transition(parsed, opts) do
    apply_fun = Keyword.get(opts, :apply_transition, &default_apply_transition/2)
    actor = Keyword.get(opts, :actor, SystemActor.system(:gnmi_sync_status_projector))
    apply_fun.(parsed, actor)
  end

  defp default_apply_transition(parsed, actor) do
    if Process.whereis(Repo) do
      {action, args, query} = build_guarded_update(parsed)

      case Ash.bulk_update(
             query,
             action,
             args,
             actor: actor,
             strategy: :atomic,
             return_records?: true,
             return_errors?: true
           ) do
        %Ash.BulkResult{status: :success, records: [_ | _]} ->
          {:ok, :updated}

        %Ash.BulkResult{status: :success, records: []} ->
          classify_unmatched_assignment(parsed, actor)

        %Ash.BulkResult{errors: _errors} ->
          {:error, :transient}
      end
    else
      {:error, :transient}
    end
  end

  defp build_guarded_update(%{
         kind: :synced,
         pool_id: pool_id,
         device_uid: device_uid,
         event_time: event_time
       }) do
    {:project_synced, %{event_time: event_time},
     guarded_status_query(pool_id, device_uid, event_time)}
  end

  defp build_guarded_update(%{
         kind: :failed,
         pool_id: pool_id,
         device_uid: device_uid,
         event_time: event_time,
         redacted_error: redacted_error
       }) do
    {:project_failed, %{event_time: event_time, redacted_error: redacted_error},
     guarded_status_query(pool_id, device_uid, event_time)}
  end

  defp build_guarded_update(%{
         kind: :gap,
         pool_id: pool_id,
         device_uid: device_uid,
         event_time: event_time
       }) do
    {:project_gap, %{event_time: event_time}, guarded_gap_query(pool_id, device_uid, event_time)}
  end

  defp guarded_status_query(pool_id, device_uid, event_time) do
    GnmiTargetAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      pool_id == ^pool_id and
        device_uid == ^device_uid and
        enabled == true and
        sync_status in [:pending, :synced, :failed] and
        (is_nil(last_update_at) or
           fragment("date_trunc('millisecond', ?)", last_update_at) < ^event_time or
           (sync_status == :pending and
              fragment("date_trunc('millisecond', ?)", last_update_at) == ^event_time))
    )
  end

  defp guarded_gap_query(pool_id, device_uid, event_time) do
    GnmiTargetAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      pool_id == ^pool_id and
        device_uid == ^device_uid and
        enabled == true and
        sync_status in [:pending, :synced, :failed] and
        (is_nil(last_update_at) or
           fragment("date_trunc('millisecond', ?)", last_update_at) < ^event_time)
    )
  end

  defp classify_unmatched_assignment(parsed, actor) do
    case GnmiTargetAssignment.get_by_pool_device(parsed.pool_id, parsed.device_uid,
           actor: actor,
           not_found_error?: false
         ) do
      {:ok, nil} ->
        {:ok, :not_found}

      {:ok, assignment} ->
        if transition_eligible?(assignment, parsed) do
          {:error, :transient}
        else
          {:ok, :stale}
        end

      {:error, _reason} ->
        {:error, :transient}
    end
  end

  defp transition_eligible?(%{enabled: true, sync_status: status, last_update_at: last_at}, %{
         kind: kind,
         event_time: event_time
       })
       when status in [:pending, :synced, :failed] do
    case last_at do
      nil ->
        true

      %DateTime{} ->
        truncated = DateTime.truncate(last_at, :millisecond)

        case DateTime.compare(truncated, event_time) do
          :lt -> true
          :eq -> kind in [:synced, :failed] and status == :pending
          :gt -> false
        end
    end
  end

  defp transition_eligible?(_assignment, _parsed), do: false

  defp decode_event(body) when is_binary(body) do
    case TelemetryFields.decode(body) do
      {:ok, map} when is_map(map) ->
        {:ok, map}

      _ ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, :invalid_payload}
        end
    end
  end

  defp ensure_pull_consumer(conn) do
    ensure_pull_consumer_with_request(fn topic, body -> Util.request(conn, topic, body) end)
  end

  @doc false
  def ensure_pull_consumer_with_request(request) when is_function(request, 2) do
    case JetstreamConsumer.consumer_info(request, @stream_name, @durable_name) do
      {:ok, _info} ->
        :ok

      :absent ->
        create_pull_consumer(request)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_pull_consumer(request) do
    payload = %{
      stream_name: @stream_name,
      config: %{
        durable_name: @durable_name,
        filter_subject: @filter_subject,
        ack_policy: "explicit",
        ack_wait: 60_000_000_000,
        max_deliver: @max_deliver,
        max_ack_pending: 256,
        deliver_policy: "all"
      }
    }

    topic = "$JS.API.CONSUMER.DURABLE.CREATE.#{@stream_name}.#{@durable_name}"

    case request.(topic, Jason.encode!(payload)) do
      {:ok, %{"error" => err}} -> {:error, err}
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp request_batch(%{conn: conn, pull_subject: pull_subject} = state) when is_pid(conn) do
    state = cancel_timer(state)

    case JetstreamConsumerApi.request_next_message(
           conn,
           @stream_name,
           @durable_name,
           pull_subject,
           nil,
           batch: @pull_batch_size,
           expires: @pull_expires_ns
         ) do
      :ok ->
        schedule_pull_deadline(state)

      other ->
        Logger.debug("Gnmi.SyncStatusProjector pull request failed: #{inspect(other)}")
        schedule_idle_poll(state)
    end
  catch
    :exit, reason ->
      Logger.debug("Gnmi.SyncStatusProjector pull request exited: #{inspect(reason)}")
      schedule_idle_poll(state)
  end

  defp request_batch(state), do: state

  defp ack(conn, reply_to, signal) when is_pid(conn) and is_binary(reply_to) and reply_to != "" do
    Gnat.pub(conn, reply_to, signal)
  catch
    :exit, _ -> :ok
  end

  defp ack(_conn, _reply_to, _signal), do: :ok

  defp schedule_reconnect(state, reason) do
    state = cancel_timer(state)
    failures = state.connect_failures + 1
    delay = ConsumerSetup.retry_delay(failures)

    Logger.warning(
      "Gnmi.SyncStatusProjector connect failed: #{inspect(reason)}, retrying in #{delay}ms"
    )

    timer_ref = Process.send_after(self(), :connect, delay)

    {:noreply,
     %{
       state
       | connected: false,
         connect_failures: failures,
         pull_inflight: 0,
         pull_id: nil,
         timer_ref: timer_ref
     }}
  end

  defp schedule_idle_poll(state) do
    state = cancel_timer(state)
    timer_ref = Process.send_after(self(), :poll, @idle_poll_ms)
    %{state | timer_ref: timer_ref, pull_inflight: 0, pull_id: nil}
  end

  defp schedule_pull_deadline(state) do
    state = cancel_timer(state)
    pull_id = make_ref()
    timer_ref = Process.send_after(self(), {:pull_timeout, pull_id}, @pull_deadline_ms)
    %{state | timer_ref: timer_ref, pull_inflight: @pull_batch_size, pull_id: pull_id}
  end

  defp cancel_timer(%{timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref, async: false, info: false)
    %{state | timer_ref: nil}
  end

  defp cancel_timer(state), do: %{state | timer_ref: nil}

  defp parse_event_time(ms) when is_integer(ms) and ms > 0 do
    case DateTime.from_unix(ms * 1_000, :microsecond) do
      {:ok, dt} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_event_time(_), do: :error

  defp nested_string(map, path) when is_map(map) do
    val = get_in(map, path)
    non_empty_string(val)
  rescue
    FunctionClauseError -> nil
  end

  defp non_empty_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_string(_), do: nil
end
