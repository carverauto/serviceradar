defmodule ServiceRadar.EventWriter.StreamHealth do
  @moduledoc """
  Reports EventWriter consumers whose JetStream stream could not be set up.

  The coordinator's `ServiceRadar.EventWriter.ConsumerReconciler` retries a
  failed stream on its own while every other stream stays up, so a stream NATS
  refuses to place does not surface as a connection failure. This module makes
  that visible: telemetry on every failed attempt, and one health event per
  deployment on the transition to degraded and back to healthy. Worker bind
  failures are telemetry only (`ServiceRadar.EventWriter.Producer`).

  The health event is written in a separate task so the reconciler never waits
  on the database.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.LeafSources
  alias ServiceRadar.Infrastructure.HealthEvent

  require Logger

  @callback consumer_setup_failed(
              stream :: String.t(),
              reason :: term(),
              attempt :: pos_integer()
            ) ::
              :ok
  @callback consumer_setup_recovered(stream :: String.t(), attempts :: pos_integer()) :: :ok
  @callback leaf_source_lag(
              stream :: String.t(),
              source :: map(),
              status :: leaf_status(),
              previous_status :: leaf_status() | nil
            ) :: :ok
  @optional_callbacks leaf_source_lag: 4

  @type leaf_status :: :healthy | :lagging | :stalled | :error

  @leaf_degraded [:stalled, :error]

  @entity_prefix "event-writer:"

  @doc "Reports a failed setup attempt for `stream`; the first attempt records a degraded health event."
  @spec consumer_setup_failed(String.t(), term(), pos_integer()) :: :ok
  def consumer_setup_failed(stream, reason, attempt) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :consumer_setup, :failed],
      %{count: 1, attempt: attempt},
      %{stream: stream, nats_error_code: nats_error_code(reason), reason: inspect(reason)}
    )

    if attempt == 1 do
      record(stream, :healthy, :degraded, :consumer_setup_failed, %{
        "nats_error_code" => nats_error_code(reason),
        "reason" => inspect(reason)
      })
    end

    :ok
  end

  @doc "Reports that `stream` set up after `attempts` failed attempts; records a healthy health event."
  @spec consumer_setup_recovered(String.t(), pos_integer()) :: :ok
  def consumer_setup_recovered(stream, attempts) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :consumer_setup, :recovered],
      %{count: 1, attempts: attempts},
      %{stream: stream}
    )

    record(stream, :degraded, :healthy, :recovery, %{"failed_attempts" => attempts})
    :ok
  end

  @doc """
  Reports JetStream leaf-source replication status for a hub stream sourcing
  from an edge leaf domain.

  Telemetry is emitted for every observation. A health event is recorded only
  on a transition: entering `:stalled`/`:error` from any other (or no)
  previous status records `:degraded`, and leaving them records `:healthy`.
  The health entity is keyed by stream, edge JetStream domain and source name,
  so the same stream sourced from different edge sites is tracked separately.
  """
  @spec leaf_source_lag(String.t(), map(), leaf_status(), leaf_status() | nil) :: :ok
  def leaf_source_lag(stream, source, status, previous_status \\ nil)
      when is_binary(stream) and is_map(source) and
             status in [:healthy, :lagging, :stalled, :error] do
    lag = Map.get(source, :lag, 0) || 0
    active = Map.get(source, :active)
    name = Map.get(source, :name)
    error = Map.get(source, :error)
    api = get_in(source, [:external, "api"])
    domain = LeafSources.source_domain(source)

    measurements = %{count: 1, lag: lag}

    measurements =
      if is_integer(active), do: Map.put(measurements, :active, active), else: measurements

    :telemetry.execute(
      [:serviceradar, :event_writer, :leaf_source, status],
      measurements,
      %{
        stream: stream,
        source_name: name,
        source_domain: domain,
        external_api: api,
        status: status,
        error: if(error, do: inspect(error))
      }
    )

    metadata = %{
      "source_name" => name,
      "source_domain" => domain,
      "external_api" => api,
      "lag" => lag,
      "active" => active,
      "status" => Atom.to_string(status),
      "error" => if(error, do: inspect(error))
    }

    case leaf_transition(previous_status, status) do
      :degraded ->
        stream
        |> leaf_entity(domain, name)
        |> record(:healthy, :degraded, :leaf_source_stalled, metadata)

      :recovered ->
        stream
        |> leaf_entity(domain, name)
        |> record(:degraded, :healthy, :recovery, metadata)

      :none ->
        :ok
    end

    :ok
  end

  @doc "Health entity suffix for one leaf source of `stream`."
  @spec leaf_entity(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def leaf_entity(stream, domain, name), do: "#{stream}:source:#{domain || "local"}:#{name}"

  @doc "Which health event, if any, a leaf-source status change records."
  @spec leaf_transition(leaf_status() | nil, leaf_status()) :: :degraded | :recovered | :none
  def leaf_transition(previous, current) do
    cond do
      current in @leaf_degraded and previous not in @leaf_degraded -> :degraded
      current not in @leaf_degraded and previous in @leaf_degraded -> :recovered
      true -> :none
    end
  end

  @doc """
  The NATS JetStream `err_code` in a setup failure reason, or nil.

  Reasons arrive as `{consumer_name, %{"err_code" => code}}` from consumer
  setup, or as the bare error map.
  """
  @spec nats_error_code(term()) :: integer() | nil
  def nats_error_code({_name, reason}), do: nats_error_code(reason)
  def nats_error_code(%{"err_code" => code}) when is_integer(code), do: code
  def nats_error_code(_reason), do: nil

  defp record(stream, old_state, new_state, reason, metadata) do
    attrs = %{
      entity_type: :core,
      entity_id: @entity_prefix <> stream,
      old_state: old_state,
      new_state: new_state,
      reason: reason,
      node: to_string(node()),
      metadata: metadata
    }

    Task.start(fn ->
      case HealthEvent.record(attrs, actor: SystemActor.system(:event_writer_stream_health)) do
        {:ok, _event} ->
          :ok

        {:error, error} ->
          Logger.warning("EventWriter could not record stream health event",
            stream: stream,
            new_state: new_state,
            reason: inspect(error)
          )
      end
    end)

    :ok
  end
end
