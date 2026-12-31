defmodule ServiceRadar.EventWriter.Processors.RoutingTelemetry do
  @moduledoc """
  Processes JetStream messages on `routing.telemetry.>` (`bgp`, `igp`, `bfd`,
  `l2vpn`).

  Responsibilities:
  - Computes BFD session flapping windows (`flaps_1h`, `flaps_24h`, `is_flapping`)
    from state transitions.
  - Emits OCSF routing state-change events on IGP adjacency loss and BFD flap
    transitions via `TelemetryPublisher.build_ocsf_routing_event/1`.
  - Routes time-series routing telemetry strictly through the active backend
    (StarRocks when `Destination.enabled?/0` is true, CNPG otherwise; never both).
  """

  alias ServiceRadar.Analytics.StarRocks.Destination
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
  timestamps (or maps with `:observed_at`).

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
  Classifies a decoded `routing.telemetry.>` payload into normalized telemetry
  samples and optional OCSF state-change events.
  """
  @spec process_message(map(), keyword()) ::
          {:ok, %{backend: :starrocks | :cnpg, events: [map()]}}
  def process_message(payload, opts \\ []) when is_map(payload) do
    backend = Keyword.get_lazy(opts, :backend, &active_telemetry_backend/0)
    event_type = payload["event_type"] || payload[:event_type]

    events =
      case event_type do
        "igp_adjacency_transition" ->
          new_state =
            String.downcase(to_string(payload["new_state"] || payload[:new_state] || ""))

          old_state =
            String.downcase(to_string(payload["old_state"] || payload[:old_state] || ""))

          if old_state != new_state and new_state in ["down", "init", "missing"] do
            [TelemetryPublisher.build_ocsf_routing_event(payload)]
          else
            []
          end

        "bfd_session_transition" ->
          if (payload["is_flapping"] || payload[:is_flapping]) == true or
               String.downcase(to_string(payload["new_state"] || payload[:new_state] || "")) ==
                 "down" do
            [TelemetryPublisher.build_ocsf_routing_event(Map.put(payload, "protocol", "bfd"))]
          else
            []
          end

        _ ->
          []
      end

    {:ok, %{backend: backend, events: events}}
  end
end
