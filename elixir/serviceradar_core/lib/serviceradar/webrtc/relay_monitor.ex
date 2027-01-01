defmodule ServiceRadar.WebRTC.RelayMonitor do
  @moduledoc """
  Collects the status document of every TURN relay and publishes it as metrics.

  The relays are open to the internet and hold no NATS credentials, so core asks them.
  Every 30 seconds this process resolves the configured name, reads each relay's status
  and publishes one batch per relay to JetStream on `metrics.timeseries.webrtc.relay.status`.
  The Rust telemetry writer stores the batch and emits candidates for matching
  `RelayMonitor.AlertRules`. Core handles durable incident transitions separately.
  `RelayMonitor.Samples` describes the metrics.

  It runs under `ServiceRadar.Cluster.CoordinatorChildren`, so on one core node at a time.
  After a change of coordinator the first document of each relay is a new starting point,
  and the increase since the last collection of the former coordinator is not counted.

  ## Relays that come and go

  A relay is in service while the name resolves to its address. When the name does not
  resolve, the relays that were in service stay so and are asked at their last address. If
  there are none, the name itself is reported as a relay of unknown health.

  A relay that left service sends nothing more, and an open alert closes only on a sample.
  Therefore it gets `Samples.retired/2` batches for longer than the window of the rules. A
  new coordinator does the same for each relay with an open incident.

  ## Delivery

  Counters advance only when JetStream has stored a batch. A batch that was not stored is
  sent again unchanged, with the same message id, before the relay is asked again. The next
  document then covers the whole gap.

  Options (tests): `:target`, `:initial_delay_ms`, `:interval_ms`, and the functions `:resolve`, `:fetch`,
  `:publish`, `:open_incidents` and `:now`.
  """

  use GenServer

  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.WebRTC.RelayMonitor.AlertRules
  alias ServiceRadar.WebRTC.RelayMonitor.Client
  alias ServiceRadar.WebRTC.RelayMonitor.Config
  alias ServiceRadar.WebRTC.RelayMonitor.Samples

  require Logger

  @subject "metrics.timeseries.webrtc.relay.status"

  # Not a setting: "three intervals" in the rules, and the time a draining relay
  # has, depend on it.
  @interval_ms 30_000
  # A delay before the first collection, so that a process that cannot start its work does
  # not use up the restarts of the coordinator's supervisor.
  @initial_delay_ms 10_000
  # 330 seconds, against rule windows of 300.
  @retired_batches 11
  @max_concurrency 16
  @publish_timeout_ms 5_000

  @doc "The subject of every batch."
  def subject, do: @subject

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    state = %{
      target: Keyword.get_lazy(opts, :target, &Config.target/0),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      resolve: Keyword.get(opts, :resolve, &Client.resolve/1),
      fetch: Keyword.get(opts, :fetch, &Client.fetch/2),
      publish: Keyword.get(opts, :publish, &JetStreamPublish.publish/3),
      open_incidents:
        Keyword.get(opts, :open_incidents, &AlertRules.relays_with_open_incidents/0),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      incidents_loaded?: false,
      relays: %{}
    }

    Process.send_after(self(), :collect, Keyword.get(opts, :initial_delay_ms, @initial_delay_ms))
    {:ok, state}
  end

  @impl true
  def handle_info(:collect, state), do: {:noreply, collect(state)}

  # The timer starts first, so the interval does not grow by the time a slow relay takes.
  defp collect(state) do
    Process.send_after(self(), :collect, state.interval_ms)

    state = state |> load_open_incidents() |> discover()

    relays =
      state.relays
      |> Map.values()
      |> Task.async_stream(&step(&1, state),
        max_concurrency: @max_concurrency,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, relay} -> relay end)
      |> Map.new(&{&1.address, &1})

    %{state | relays: relays}
  end

  defp load_open_incidents(%{incidents_loaded?: true} = state), do: state

  defp load_open_incidents(state) do
    case state.open_incidents.() do
      {:ok, addresses} ->
        retired = Map.new(addresses, &{&1, retire(new_relay(&1))})
        %{state | relays: Map.merge(retired, state.relays), incidents_loaded?: true}

      {:error, reason} ->
        Logger.warning("Open TURN relay incidents could not be read: #{inspect(reason)}")
        state
    end
  end

  defp discover(%{target: %{host: host}} = state) do
    in_service =
      for {address, %{retired_batches: nil} = relay} <- state.relays, do: {address, relay}

    present =
      case {state.resolve.(host), in_service} do
        {{:ok, [_ | _] = addresses}, _in_service} ->
          Map.new(addresses, &{&1, serve(state.relays[&1] || new_relay(&1), true)})

        {_unresolved, []} ->
          %{host => serve(state.relays[host] || new_relay(host), false)}

        {_unresolved, in_service} ->
          Map.new(in_service)
      end

    gone =
      state.relays
      |> Map.drop(Map.keys(present))
      |> Map.new(fn {address, relay} -> {address, retire(relay)} end)

    %{state | relays: Map.merge(gone, present)}
  end

  defp new_relay(address) do
    %{
      address: address,
      # Its host name, once it told us.
      pod: address,
      # False for the configured name itself, when it resolves to nothing.
      resolved?: true,
      baseline: nil,
      unsent: nil,
      failed_sends: 0,
      retired_batches: nil,
      unknown_reason: nil
    }
  end

  defp serve(relay, resolved?), do: %{relay | retired_batches: nil, resolved?: resolved?}

  defp retire(%{retired_batches: nil} = relay), do: %{relay | retired_batches: @retired_batches}
  defp retire(relay), do: relay

  # One interval of one relay. An empty list forgets the relay.
  defp step(relay, state) do
    case send_unsent(relay, state) do
      %{unsent: nil} = relay -> relay |> observe(state) |> send_unsent(state) |> keep()
      relay -> [relay]
    end
  end

  defp keep(%{retired_batches: 0, unsent: nil}), do: []
  defp keep(relay), do: [relay]

  defp observe(%{retired_batches: 0} = relay, _state), do: relay

  defp observe(%{retired_batches: left} = relay, state) when is_integer(left) do
    prepare(%{relay | retired_batches: left - 1}, Samples.retired(relay, state.now.()), nil)
  end

  defp observe(relay, state) do
    result = ask(relay, state)
    now = state.now.()

    case result do
      {:ok, document} ->
        relay = answering(%{relay | pod: document.instance})
        body = Samples.answered(relay, document, relay.baseline, now)
        prepare(relay, body, Samples.baseline(document, now, relay.baseline))

      {:error, reason} ->
        relay = not_answering(relay, reason)
        prepare(relay, Samples.unknown(relay, reason, now), relay.baseline)
    end
  end

  defp ask(%{resolved?: false}, _state), do: {:error, "its name does not resolve"}
  defp ask(relay, state), do: state.fetch.(relay.address, state.target.port)

  defp answering(%{unknown_reason: nil} = relay), do: relay

  defp answering(relay) do
    Logger.info("TURN relay #{relay.pod} (#{relay.address}) reports its status again")
    %{relay | unknown_reason: nil}
  end

  defp not_answering(relay, reason) do
    if relay.unknown_reason == nil do
      Logger.warning(
        "TURN relay #{relay.pod} (#{relay.address}) does not report its status: #{reason}"
      )
    end

    %{relay | unknown_reason: reason}
  end

  defp prepare(relay, body, baseline),
    do: %{relay | unsent: %{id: Ash.UUIDv7.generate(), body: body, baseline: baseline}}

  defp send_unsent(%{unsent: nil} = relay, _state), do: relay

  defp send_unsent(%{unsent: unsent} = relay, state) do
    case publish(unsent, state) do
      :ok ->
        if relay.failed_sends > 1 do
          Logger.info("TURN relay metrics of #{relay.address} are stored again")
        end

        %{relay | unsent: nil, baseline: unsent.baseline, failed_sends: 0}

      {:error, reason} ->
        failures = relay.failed_sends + 1

        # One failure is what a stream's leader election causes.
        if failures == 2 do
          Logger.warning(
            "TURN relay metrics of #{relay.address} are not stored: #{inspect(reason)}"
          )
        end

        %{relay | failed_sends: failures}
    end
  end

  # The shared connection can end during the call.
  defp publish(unsent, state) do
    state.publish.(@subject, unsent.body, msg_id: unsent.id, timeout: @publish_timeout_ms)
  catch
    :exit, reason -> {:error, reason}
  end
end
