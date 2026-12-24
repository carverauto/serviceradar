defmodule ServiceRadar.WebRTC.RelayMonitor.Samples do
  @moduledoc """
  Turns what is known about one relay into a metric batch.

  Every metric is named `webrtc.relay.<figure>` and has two tags: `relay_address`, which
  identifies the relay and groups its alerts, and `pod`, its host name for people. Figures
  of one kind of socket also have `socket_class`: `client_udp`, `relay_udp` or `client_tcp`.

  Counters are published as the increase since the last document that was stored. A relay
  that restarted counts from zero again, so its whole count is the increase. The first
  document of a relay is only a starting point.

  Three figures are derived, because alert rules compare one value with a threshold:

    * `receive_drop_percent` - of the datagrams that reached a UDP socket class since the
      last document, the share the kernel dropped before the relay read them;
    * `ports_used_percent` - the share of the relay port range in use;
    * `health_unknown` - 1 when the relay did not give a readable document, else 0.
  """

  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry
  alias ServiceRadar.WebRTC.RelayMonitor.Document

  @prefix "webrtc.relay."
  @metric_type "webrtc.relay"
  @udp_classes ~w(client_udp relay_udp)

  @type relay :: %{address: String.t(), pod: String.t()}

  @typedoc "The document that was stored last, with its counters."
  @type baseline :: %{
          started_at: DateTime.t(),
          observed_at: DateTime.t(),
          counters: %{Document.key() => non_neg_integer()}
        }

  @spec metric_type() :: String.t()
  def metric_type, do: @metric_type

  @spec metric_name(String.t()) :: String.t()
  def metric_name(figure), do: @prefix <> figure

  @doc "The starting point for the document that follows `document`."
  @spec baseline(Document.t(), DateTime.t(), baseline() | nil) :: baseline()
  def baseline(document, observed_at, previous) do
    counters =
      if restarted?(document, previous),
        do: document.counters,
        # A figure the relay could not read for a moment must not count twice.
        else:
          Map.merge(previous.counters, document.counters, fn _key, old, new -> max(old, new) end)

    %{started_at: document.started_at, observed_at: observed_at, counters: counters}
  end

  @doc "The batch of a relay that answered."
  @spec answered(relay(), Document.t(), baseline() | nil, DateTime.t()) :: binary()
  def answered(relay, document, previous, now) do
    increases = increases(document, previous)
    since = since(document, previous)

    gauges = for {{name, tags}, value} <- document.gauges, do: gauge(name, tags, value)
    sums = for {{name, tags}, value} <- increases, do: sum(name, tags, value, since)

    encode(
      [health(0), ports_used(document)] ++ drop_shares(increases) ++ gauges ++ sums,
      relay,
      now
    )
  end

  @doc "The batch of a relay that gave no readable document, with the reason for the operator."
  @spec unknown(relay(), String.t(), DateTime.t()) :: binary()
  def unknown(relay, reason, now),
    do: encode([health(1, %{"unknown_reason" => reason})], relay, now)

  @doc """
  The batch of a relay that is no longer in service: it has no ports, drops nothing, and
  its health is not in question. These samples close the alerts it left open.
  """
  @spec retired(relay(), DateTime.t()) :: binary()
  def retired(relay, now) do
    drops =
      for class <- @udp_classes,
          do: gauge("receive_drop_percent", %{"socket_class" => class}, 0)

    encode([health(0), gauge("ports_used_percent", %{}, 0) | drops], relay, now)
  end

  defp restarted?(_document, nil), do: true

  defp restarted?(document, previous),
    do: DateTime.compare(document.started_at, previous.started_at) != :eq

  defp increases(_document, nil), do: %{}

  defp increases(document, previous) do
    if restarted?(document, previous) do
      document.counters
    else
      for {key, value} <- document.counters,
          before = previous.counters[key],
          into: %{},
          do: {key, max(value - before, 0)}
    end
  end

  defp since(_document, nil), do: nil

  defp since(document, previous) do
    if restarted?(document, previous), do: document.started_at, else: previous.observed_at
  end

  defp health(value, metadata \\ %{}), do: gauge("health_unknown", %{}, value, metadata)

  defp ports_used(%Document{gauges: gauges}) do
    in_use = gauges[{"ports_in_use", %{}}]
    capacity = gauges[{"port_capacity", %{}}]

    gauge("ports_used_percent", %{}, 100 * in_use / capacity, %{
      "relay_ports" => "#{in_use} of #{capacity}"
    })
  end

  defp drop_shares(increases) when map_size(increases) == 0, do: []

  defp drop_shares(increases) do
    for class <- @udp_classes do
      tags = %{"socket_class" => class}
      dropped = Map.fetch!(increases, {"receive_drops", tags})

      # The relay reads denied datagrams too, and counts them apart.
      read =
        Map.fetch!(increases, {"packets_in", tags}) + Map.fetch!(increases, {"denied_in", tags})

      percent = if dropped == 0, do: 0.0, else: 100 * dropped / (dropped + read)

      gauge("receive_drop_percent", tags, percent, %{
        "drop_share" => :erlang.float_to_binary(percent, decimals: 2) <> "%"
      })
    end
  end

  defp gauge(name, tags, value, metadata \\ %{}) do
    %{name: name, tags: tags, value: value, metadata: metadata, since: nil, kind: :gauge}
  end

  defp sum(name, tags, value, since) do
    %{name: name, tags: tags, value: value, metadata: %{}, since: since, kind: :sum}
  end

  defp encode(samples, relay, now) do
    observed_at = DateTime.to_unix(now, :nanosecond)
    relay_tags = %{"relay_address" => relay.address, "pod" => relay.pod}

    MetricBatch.encode(%MetricBatch{
      schema_version: "serviceradar.metric.v1",
      emitted_at_unix_nano: observed_at,
      resource: %MetricResource{
        gateway_id: "core:#{node()}",
        service_name: "core",
        service_type: "webrtc_relay_monitor"
      },
      ingest_identity: %IngestIdentity{
        source: "webrtc-relay-monitor",
        payload_kind: "metrics",
        producer_kind: "core"
      },
      metrics: Enum.map(samples, &metric(&1, relay_tags, observed_at))
    })
  end

  defp metric(sample, relay_tags, observed_at) do
    sum? = sample.kind == :sum

    %Metric{
      name: metric_name(sample.name),
      metric_type: @metric_type,
      kind: if(sum?, do: :METRIC_KIND_SUM, else: :METRIC_KIND_GAUGE),
      temporality: if(sum?, do: :METRIC_TEMPORALITY_DELTA, else: :METRIC_TEMPORALITY_UNSPECIFIED),
      is_monotonic: sum?,
      unit: unit(sample.name),
      tags: entries(Map.merge(sample.tags, relay_tags)),
      points: [
        %MetricPoint{
          value: sample.value / 1,
          observed_at_unix_nano: observed_at,
          start_time_unix_nano:
            if(sum?, do: DateTime.to_unix(sample.since, :nanosecond), else: 0),
          metadata: entries(sample.metadata)
        }
      ]
    }
  end

  defp entries(map), do: for({key, value} <- map, do: %StringMapEntry{key: key, value: value})

  defp unit(name) when name in ~w(receive_drop_percent ports_used_percent), do: "percent"
  defp unit(name) when name in ~w(health_unknown ready draining media_addresses_stale), do: "bool"
  defp unit(name) when name in ~w(cpu_usage cpu_throttled), do: "us"
  defp unit("bytes_" <> _direction), do: "bytes"
  defp unit("receive_buffer_" <> _kind), do: "bytes"
  defp unit("send_buffer_" <> _kind), do: "bytes"

  defp unit(name) when name in ~w(receive_drops packets_in packets_out denied_in denied_out),
    do: "packets"

  defp unit(name)
       when name in ~w(send_errors allocations_refused tcp_connections_refused auth_rejected
                       permissions_refused media_lookup_failures),
       do: "events"

  defp unit(name) when name in ~w(cpu_periods cpu_throttled_periods), do: "periods"
  defp unit(_count), do: "entries"
end
