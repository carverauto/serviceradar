defmodule ServiceRadar.Routing.TelemetryPublisher do
  @moduledoc """
  Publishes routing control-plane telemetry directly onto the canonical
  `rust/telemetry-writer` JetStream subjects:

  - Time-series metrics: `serviceradar.metric.v1.MetricBatch` protobufs on
    `metrics.routing.{bgp,igp,bfd}` (consumed by `METRICS` / `DatasetId::Metrics`).
  - OCSF state-change events: JSON payloads on `events.ocsf.routing.v1`
    (consumed by `EVENTS` / `DatasetId::Events`).

  All routing prefix counts, BGP update counters, BFD flap metrics, and
  routing state-change events flow through JetStream first — never directly to
  CNPG or StarRocks telemetry tables.
  """

  import Bitwise

  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry
  alias ServiceRadar.NATS.DurablePublish

  require Logger

  @schema_version "serviceradar.metric.v1"
  @metric_subject_prefix "metrics.routing."
  @event_subject "events.ocsf.routing.v1"

  @doc "JetStream metric subject for a routing telemetry family (`bgp`, `igp`, `bfd`)."
  @spec subject(String.t()) :: String.t()
  def subject(kind) when kind in ["bgp", "igp", "bfd"] do
    @metric_subject_prefix <> kind
  end

  @doc "JetStream event subject for routing OCSF state-change events."
  @spec event_subject() :: String.t()
  def event_subject, do: @event_subject

  @doc """
  Publishes BGP peer telemetry as a `MetricBatch` protobuf to
  `metrics.routing.bgp`.
  """
  @spec publish_bgp_sample(map(), keyword()) :: :ok | {:error, term()}
  def publish_bgp_sample(sample, opts \\ []) when is_map(sample) do
    batch = build_bgp_metric_batch(sample)
    publish_metric_batch("bgp", batch, sample, opts)
  end

  @doc """
  Publishes an IGP (IS-IS / OSPF / OSPFv3) adjacency state transition as a
  `MetricBatch` protobuf to `metrics.routing.igp`, and emits an OCSF routing
  state-change event to `events.ocsf.routing.v1` when an adjacency leaves an
  operational state.
  """
  @spec publish_igp_transition(map(), keyword()) :: :ok | {:error, term()}
  def publish_igp_transition(transition, opts \\ []) when is_map(transition) do
    batch = build_igp_metric_batch(transition)

    with :ok <- publish_metric_batch("igp", batch, transition, opts) do
      old_state = normalize_state(fetch(transition, :old_state))
      new_state = normalize_state(fetch(transition, :new_state))

      if should_emit_igp_loss_event?(old_state, new_state) do
        event_attrs =
          transition
          |> Map.put("status_id", 2)
          |> Map.put("status", "Failure")

        publish_ocsf_event("igp", build_ocsf_routing_event(event_attrs), transition, opts)
      else
        :ok
      end
    end
  end

  defp igp_operational?(state), do: state in ["up", "full"]

  defp should_emit_igp_loss_event?(old_state, new_state) when old_state == new_state, do: false

  defp should_emit_igp_loss_event?(old_state, new_state) do
    not igp_operational?(new_state) and
      (igp_operational?(old_state) or
         (old_state == "unknown" and
            new_state in ["down", "init", "initializing", "failed", "missing"]))
  end

  @doc """
  Publishes a BFD session state sample/transition as a `MetricBatch` protobuf
  to `metrics.routing.bfd`, and emits an OCSF routing state-change event to
  `events.ocsf.routing.v1` on down/failing/flapping transitions.
  """
  @spec publish_bfd_transition(map(), keyword()) :: :ok | {:error, term()}
  def publish_bfd_transition(transition, opts \\ []) when is_map(transition) do
    device_uid = to_string(fetch(transition, :device_uid) || "")
    local_ip = to_string(fetch(transition, :local_ip) || "")
    remote_ip = to_string(fetch(transition, :remote_ip) || "")

    if device_uid == "" or not valid_ip?(local_ip) or not valid_ip?(remote_ip) do
      {:error, :incomplete_bfd_identity}
    else
      batch = build_bfd_metric_batch(transition)

      with :ok <- publish_metric_batch("bfd", batch, transition, opts) do
        old_state = normalize_state(fetch(transition, :old_state))
        new_state = normalize_state(fetch(transition, :new_state))
        is_flapping = fetch(transition, :is_flapping) == true

        transitioned? =
          case fetch(transition, :transitioned) do
            bool when is_boolean(bool) -> bool
            _ -> old_state != new_state
          end

        if transitioned? and (is_flapping or new_state in ["down", "failing"]) do
          event_attrs = Map.put_new(transition, "protocol", "bfd")
          publish_ocsf_event("bfd", build_ocsf_routing_event(event_attrs), transition, opts)
        else
          :ok
        end
      end
    end
  end

  @doc "Builds a `MetricBatch` protobuf for a BGP peer sample."
  @spec build_bgp_metric_batch(map()) :: MetricBatch.t()
  def build_bgp_metric_batch(sample) when is_map(sample) do
    observed_at = parse_timestamp(fetch(sample, :observed_at)) || DateTime.utc_now()
    ts_ns = DateTime.to_unix(observed_at, :nanosecond)
    device_uid = to_string(fetch(sample, :device_uid) || "")
    vrf = to_string(fetch(sample, :vrf) || "default")
    peer_ip = to_string(fetch(sample, :peer_ip) || "")
    source = to_string(fetch(sample, :source) || "snmp")
    state = normalize_state(fetch(sample, :state))

    tags = [
      entry("vrf", vrf),
      entry("peer_ip", peer_ip),
      entry("source", source),
      entry("state", state)
    ]

    optional_metrics =
      Enum.flat_map(
        [
          {"routing.bgp.prefixes_received", fetch(sample, :prefixes_received), false},
          {"routing.bgp.prefixes_accepted", fetch(sample, :prefixes_accepted), false},
          {"routing.bgp.prefixes_advertised", fetch(sample, :prefixes_advertised), false},
          {"routing.bgp.updates_in", fetch(sample, :updates_in), true},
          {"routing.bgp.updates_out", fetch(sample, :updates_out), true}
        ],
        fn
          {name, val, is_cumulative_counter} when is_integer(val) or is_float(val) ->
            [
              build_metric(
                name,
                "routing_bgp",
                val * 1.0,
                "1",
                is_cumulative_counter,
                tags,
                ts_ns
              )
            ]

          _ ->
            []
        end
      )

    session_up = if state == "established", do: 1.0, else: 0.0

    metrics =
      optional_metrics ++
        [
          build_metric(
            "routing.bgp.session_up",
            "routing_bgp",
            session_up,
            "1",
            false,
            tags,
            ts_ns
          )
        ]

    build_batch(device_uid, peer_ip, ts_ns, metrics)
  end

  @doc "Builds a `MetricBatch` protobuf for an IGP adjacency transition."
  @spec build_igp_metric_batch(map()) :: MetricBatch.t()
  def build_igp_metric_batch(transition) when is_map(transition) do
    observed_at = parse_timestamp(fetch(transition, :observed_at)) || DateTime.utc_now()
    ts_ns = DateTime.to_unix(observed_at, :nanosecond)
    device_uid = to_string(fetch(transition, :device_uid) || "")
    protocol = to_string(fetch(transition, :protocol) || "igp")
    level_or_area = to_string(fetch(transition, :level_or_area) || "")
    neighbor_id = to_string(fetch(transition, :neighbor_id) || "")
    if_name = to_string(fetch(transition, :interface_name) || "")
    new_state = normalize_state(fetch(transition, :new_state))
    up_val = if igp_operational?(new_state), do: 1.0, else: 0.0

    tags = [
      entry("protocol", protocol),
      entry("level_or_area", level_or_area),
      entry("neighbor_id", neighbor_id),
      entry("interface_name", if_name),
      entry("state", new_state)
    ]

    metrics = [
      build_metric("routing.igp.adjacency_up", "routing_igp", up_val, "1", false, tags, ts_ns)
    ]

    build_batch(device_uid, to_string(fetch(transition, :neighbor_ip) || ""), ts_ns, metrics)
  end

  @doc "Builds a `MetricBatch` protobuf for a BFD session transition/sample."
  @spec build_bfd_metric_batch(map()) :: MetricBatch.t()
  def build_bfd_metric_batch(transition) when is_map(transition) do
    observed_at = parse_timestamp(fetch(transition, :observed_at)) || DateTime.utc_now()
    ts_ns = DateTime.to_unix(observed_at, :nanosecond)
    device_uid = to_string(fetch(transition, :device_uid) || "")
    vrf = to_string(fetch(transition, :vrf) || "default")
    local_ip = to_string(fetch(transition, :local_ip) || "")
    remote_ip = to_string(fetch(transition, :remote_ip) || "")
    if_name = to_string(fetch(transition, :interface_name) || "")
    new_state = normalize_state(fetch(transition, :new_state))
    flaps_1h = fetch(transition, :flaps_1h) || 0
    is_flapping = fetch(transition, :is_flapping) == true
    transitioned? = fetch(transition, :transitioned) == true

    tags = [
      entry("vrf", vrf),
      entry("local_ip", local_ip),
      entry("remote_ip", remote_ip),
      entry("interface_name", if_name),
      entry("state", new_state),
      entry("is_flapping", to_string(is_flapping)),
      entry("transitioned", to_string(transitioned?))
    ]

    metrics = [
      build_metric(
        "routing.bfd.session_up",
        "routing_bfd",
        if(new_state == "up", do: 1.0, else: 0.0),
        "1",
        false,
        tags,
        ts_ns
      ),
      build_metric("routing.bfd.flaps_1h", "routing_bfd", flaps_1h * 1.0, "1", false, tags, ts_ns)
    ]

    build_batch(device_uid, remote_ip, ts_ns, metrics)
  end

  @doc """
  Builds an OCSF Network Activity / Routing State-Change event payload for
  IGP adjacency loss or BFD flapping alerts, with a deterministic RFC 9562
  UUIDv7 `"id"` matching `rust/telemetry-writer/src/transforms/ids.rs`.
  """
  @spec build_ocsf_routing_event(map()) :: map()
  def build_ocsf_routing_event(attrs) when is_map(attrs) do
    protocol = to_string(fetch(attrs, :protocol) || "routing")
    device_uid = to_string(fetch(attrs, :device_uid) || "")
    vrf = to_string(fetch(attrs, :vrf) || "")
    level_or_area = to_string(fetch(attrs, :level_or_area) || "")
    interface_name = to_string(fetch(attrs, :interface_name) || "")
    local_ip = to_string(fetch(attrs, :local_ip) || "")
    neighbor = to_string(fetch(attrs, :neighbor_id) || fetch(attrs, :remote_ip) || "")
    old_state = to_string(fetch(attrs, :old_state) || "unknown")
    new_state = to_string(fetch(attrs, :new_state) || "unknown")
    observed_raw = fetch(attrs, :observed_at) || DateTime.utc_now()
    observed_dt = parse_timestamp(observed_raw) || DateTime.utc_now()
    observed_iso = to_iso8601(observed_raw)

    seed =
      Enum.join(
        [
          device_uid,
          vrf,
          protocol,
          level_or_area,
          interface_name,
          neighbor,
          local_ip,
          old_state,
          new_state,
          observed_iso
        ],
        "\u0000"
      )

    event_id = deterministic_uuid_v7(DateTime.to_unix(observed_dt, :millisecond), seed)

    severity_id =
      case String.downcase(new_state) do
        "down" -> 4
        "failing" -> 4
        "failed" -> 4
        "missing" -> 4
        "flapping" -> 3
        "up" -> 1
        "full" -> 1
        "established" -> 1
        _ -> 2
      end

    failure? = fetch(attrs, :status_id) == 2 or severity_id >= 3
    status_id = if(failure?, do: 2, else: 1)

    status =
      case fetch(attrs, :status) do
        val when is_binary(val) and val != "" -> val
        _ -> if(failure?, do: "Failure", else: new_state)
      end

    %{
      "id" => event_id,
      "class_uid" => 4001,
      "category_uid" => 4,
      "type_uid" => 400_199,
      "activity_id" => 99,
      "activity_name" => "Routing State Change",
      "severity_id" => severity_id,
      "severity" => severity_label(severity_id),
      "status_id" => status_id,
      "status" => status,
      "time" => observed_iso,
      "message" =>
        "#{String.upcase(protocol)} state changed from #{old_state} to #{new_state} on #{device_uid} (neighbor #{neighbor})",
      "log_name" => @event_subject,
      "log_provider" => "serviceradar.routing",
      "metadata" => %{
        "product" => %{"name" => "ServiceRadar", "vendor_name" => "Carver Automation"},
        "version" => "1.3.0"
      },
      "device" => %{"uid" => device_uid},
      "observables" => [],
      "actor" => %{},
      "src_endpoint" => %{},
      "dst_endpoint" => %{},
      "unmapped" => %{
        "protocol" => protocol,
        "neighbor" => neighbor,
        "old_state" => old_state,
        "new_state" => new_state,
        "interface_name" => fetch(attrs, :interface_name),
        "level_or_area" => fetch(attrs, :level_or_area),
        "flaps_1h" => fetch(attrs, :flaps_1h),
        "is_flapping" => fetch(attrs, :is_flapping) || false
      }
    }
  end

  @doc """
  Deterministic RFC 9562 UUIDv7 matching
  `rust/telemetry-writer/src/transforms/ids.rs:deterministic_uuid_v7_bytes`.
  """
  @spec deterministic_uuid_v7(integer(), binary()) :: String.t()
  def deterministic_uuid_v7(timestamp_ms, seed)
      when is_integer(timestamp_ms) and is_binary(seed) do
    clamped_ms = max(timestamp_ms, 0)
    <<digest_prefix::binary-size(10), _::binary>> = :crypto.hash(:sha256, seed)
    <<b6, b7, b8, rest::binary-size(7)>> = digest_prefix

    raw =
      <<clamped_ms::unsigned-big-integer-size(48), bor(band(b6, 0x0F), 0x70), b7,
        bor(band(b8, 0x3F), 0x80), rest::binary-size(7)>>

    Ecto.UUID.load!(raw)
  end

  defp publish_metric_batch(kind, %MetricBatch{} = batch, payload, opts) do
    encoded = MetricBatch.encode(batch)
    dest = subject(kind)
    msg_id = Keyword.get_lazy(opts, :msg_id, fn -> default_msg_id("metric", kind, payload) end)
    do_publish(kind, dest, encoded, msg_id, opts)
  end

  defp publish_ocsf_event(kind, event, payload, opts) do
    msg_id =
      Keyword.get_lazy(opts, :event_msg_id, fn -> default_msg_id("event", kind, payload) end)

    case Jason.encode(event) do
      {:ok, encoded} ->
        do_publish(kind, @event_subject, encoded, msg_id, opts)

      {:error, reason} ->
        Logger.warning("routing OCSF event encode failed", kind: kind, reason: inspect(reason))
        {:error, reason}
    end
  end

  defp do_publish(kind, dest, encoded, msg_id, opts) do
    use_durable? =
      not Keyword.has_key?(opts, :publish) or
        Keyword.has_key?(opts, :enqueue) or
        Keyword.has_key?(opts, :in_transaction?)

    result =
      if use_durable? do
        durable_opts =
          [msg_id: msg_id] ++
            Keyword.take(opts, [:publish, :in_transaction?, :enqueue, :after_publish])

        DurablePublish.publish(dest, encoded, durable_opts)
      else
        publish_fun = Keyword.fetch!(opts, :publish)
        publish_fun.(dest, encoded, msg_id: msg_id)
      end

    case result do
      :ok ->
        :ok

      {:ok, :enqueued} ->
        :ok

      {:error, reason} ->
        Logger.warning("routing telemetry publish failed",
          kind: kind,
          subject: dest,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  defp build_batch(device_uid, target_ip, ts_ns, metrics) do
    %MetricBatch{
      schema_version: @schema_version,
      emitted_at_unix_nano: ts_ns,
      resource: %MetricResource{
        agent_id: "core",
        gateway_id: "routing-telemetry",
        partition: "default",
        service_name: "core",
        service_type: "routing",
        device_id: device_uid,
        target_device_ip: target_ip
      },
      ingest_identity: %IngestIdentity{
        source: "routing-telemetry",
        payload_kind: @schema_version,
        producer_id: "core",
        producer_kind: "core"
      },
      metrics: metrics
    }
  end

  defp build_metric(name, metric_type, value, unit, is_cumulative_counter, tags, ts_ns) do
    %Metric{
      name: name,
      metric_type: metric_type,
      kind: if(is_cumulative_counter, do: :METRIC_KIND_SUM, else: :METRIC_KIND_GAUGE),
      temporality: :METRIC_TEMPORALITY_CUMULATIVE,
      is_monotonic: is_cumulative_counter,
      unit: unit,
      scale: 1.0,
      counter_width: if(is_cumulative_counter, do: 64, else: 0),
      tags: tags,
      points: [%MetricPoint{value: value, observed_at_unix_nano: ts_ns}]
    }
  end

  defp entry(key, value), do: %StringMapEntry{key: key, value: to_string(value)}

  defp default_msg_id(signal, kind, payload) do
    key_parts = [
      signal,
      kind,
      to_string(fetch(payload, :device_uid) || ""),
      to_string(fetch(payload, :vrf) || ""),
      to_string(fetch(payload, :protocol) || ""),
      to_string(fetch(payload, :level_or_area) || ""),
      to_string(fetch(payload, :interface_name) || ""),
      to_string(
        fetch(payload, :peer_ip) || fetch(payload, :neighbor_id) || fetch(payload, :remote_ip) ||
          ""
      ),
      to_string(fetch(payload, :local_ip) || ""),
      to_string(fetch(payload, :new_state) || fetch(payload, :state) || ""),
      to_string(fetch(payload, :observed_at) || "")
    ]

    digest =
      :sha256
      |> :crypto.hash(Enum.join(key_parts, "\u0000"))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    "routing-#{signal}:#{kind}:#{digest}"
  end

  defp severity_label(4), do: "High"
  defp severity_label(3), do: "Medium"
  defp severity_label(2), do: "Low"
  defp severity_label(1), do: "Informational"
  defp severity_label(_), do: "Unknown"

  defp valid_ip?(ip) when is_binary(ip) do
    trimmed = String.trim(ip)

    trimmed != "" and
      match?({:ok, _}, :inet.parse_address(String.to_charlist(trimmed)))
  end

  defp valid_ip?(_), do: false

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

  defp to_iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_iso8601(value) when is_binary(value), do: value
  defp to_iso8601(_), do: DateTime.to_iso8601(DateTime.utc_now())

  defp fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
