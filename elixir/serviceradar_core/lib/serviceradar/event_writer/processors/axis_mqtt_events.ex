defmodule ServiceRadar.EventWriter.Processors.AxisMqttEvents do
  @moduledoc """
  EventWriter processor for native NATS MQTT camera events published by AXIS OS
  cameras onto `mqtt.events.axis.<site>.<camera_id>.<topic>`.

  Parses AXIS OS MQTT JSON payloads (`topic`, `timestamp`, `serial`,
  `message.source`, `message.data`), normalizes them into the OCSF Event Log
  Activity schema (`class_uid: 1008`, `log_provider: "axis-camera"`,
  `log_name: "mqtt_events"`) consistent with VAPIX WebSocket events, attributes
  canonical `device.uid` via `ServiceRadar.EventWriter.PluginDeviceAttribution`,
  and persists them through the shared dual-backend event store (StarRocks
  `events` when enabled, CNPG `ocsf_events` otherwise — never bypassing
  JetStream).
  """

  @behaviour ServiceRadar.EventWriter.Processor

  alias ServiceRadar.EventWriter.FieldParser
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.EventWriter.PluginDeviceAttribution
  alias ServiceRadar.EventWriter.Processors.Events
  alias ServiceRadar.EventWriter.StableId
  alias ServiceRadar.Observability.StatefulEvaluationLedger

  require Logger

  @log_provider "axis-camera"
  @log_name "mqtt_events"
  @log_version "1.0"

  @high_severity_topic_patterns [
    "tampering",
    "sabotage",
    "videoloss",
    "video_loss",
    "storagedisruption",
    "storagefailure",
    "hardwarefailure",
    "fanfailure",
    "temperatureabove",
    "casingopen",
    "shockdetected"
  ]

  @low_severity_topic_patterns [
    "motion",
    "vmd",
    "objectanalytics",
    "fenceguard",
    "loiteringguard",
    "crossline",
    "audio",
    "digitalinput",
    "trigger",
    "pir"
  ]

  @impl true
  def table_name, do: "ocsf_events"

  @impl true
  def process_batch(messages) do
    rows = build_rows(messages)

    if Enum.empty?(rows) do
      {:ok, 0}
    else
      with {:ok, count} <- Events.store_event_rows(rows),
           :ok <- StatefulEvaluationLedger.evaluate_once(rows) do
        {:ok, count}
      end
    end
  rescue
    error ->
      Logger.error("AXIS MQTT events batch processing failed: #{inspect(error)}")
      {:error, error}
  end

  @doc """
  Parses a batch of JetStream messages into attributed, deduplicated, and
  deterministically ordered OCSF Event Log Activity rows.

  Malformed messages are logged and dropped with structured telemetry without
  crashing the batch or dropping valid sibling events.

  ## Options

  Forwarded to `PluginDeviceAttribution.attribute_mqtt_event_rows/2` (e.g.,
  `:loader` for DB-free unit tests).
  """
  @spec build_rows([map()], keyword()) :: [map()]
  def build_rows(messages, opts \\ []) when is_list(messages) do
    messages
    |> Enum.map(&parse_message/1)
    |> Enum.reject(&is_nil/1)
    |> PluginDeviceAttribution.attribute_mqtt_event_rows(opts)
    |> Events.dedupe_event_rows()
  end

  @impl true
  def parse_message(%{data: data, metadata: metadata})
      when is_binary(data) and is_map(metadata) do
    subject = normalize_string(metadata[:base_subject] || metadata[:subject]) || ""

    with {:ok, payload} <- decode_payload(data),
         {:ok, normalized} <- validate_axis_payload(payload, subject) do
      build_ocsf_row(normalized, payload, metadata, subject, data)
    else
      {:error, reason} ->
        emit_drop(reason, subject)
        nil
    end
  rescue
    error ->
      Logger.warning("Failed to parse AXIS MQTT event",
        reason: inspect(error),
        subject: metadata[:subject]
      )

      emit_drop(:parse_exception, metadata[:subject])
      nil
  end

  def parse_message(message) do
    subject = is_map(message) && get_in(message, [:metadata, :subject])
    emit_drop(:invalid_message, subject)
    nil
  end

  defp decode_payload(data) do
    case Jason.decode(data) do
      {:ok, payload} when is_map(payload) -> {:ok, payload}
      {:ok, _other} -> {:error, :payload_not_object}
      {:error, _reason} -> {:error, :invalid_json}
    end
  end

  defp validate_axis_payload(payload, subject) do
    {site, camera_id, subject_topic} = parse_subject_context(subject)
    topic = normalize_string(payload["topic"]) || subject_topic
    raw_message = Map.get(payload, "message")

    cond do
      is_nil(topic) ->
        {:error, :missing_topic}

      not is_nil(raw_message) and not is_map(raw_message) ->
        {:error, :invalid_message_envelope}

      is_nil(raw_message) and not Map.has_key?(payload, "topic") ->
        {:error, :missing_axis_envelope}

      true ->
        message_map = raw_message || %{}
        source = map_or_empty(message_map["source"])
        data_map = map_or_empty(message_map["data"])
        serial = extract_serial(payload, source)
        mac = extract_mac(payload, source, serial)
        ip = extract_ip(payload, source)

        {:ok,
         %{
           topic: topic,
           site: site,
           camera_id: camera_id || serial || "unknown",
           serial: serial,
           mac: mac,
           ip: ip,
           source: source,
           data: data_map
         }}
    end
  end

  defp build_ocsf_row(normalized, payload, metadata, subject, raw_data) do
    event_time = parse_axis_timestamp(payload["timestamp"], metadata[:received_at])
    {severity_id, severity} = classify_severity(normalized.topic, normalized.data)
    event_id = deterministic_event_id(subject, normalized, event_time, raw_data)
    initial_uid = initial_device_uid(normalized)

    device =
      %{
        "uid" => initial_uid,
        "type" => "camera"
      }
      |> maybe_put("name", normalized.camera_id)
      |> maybe_put("serial", normalized.serial)
      |> maybe_put("mac", normalized.mac)
      |> maybe_put("ip", normalized.ip)

    service_radar =
      %{
        "source_type" => @log_provider,
        "ingest_transport" => "nats_mqtt",
        "camera_id" => normalized.camera_id
      }
      |> maybe_put("site", normalized.site)
      |> maybe_put("serial", normalized.serial)

    event_metadata =
      %{
        "version" => OCSF.schema_version(),
        "product" => %{
          "vendor_name" => "AXIS",
          "name" => "AXIS OS MQTT"
        },
        "logged_time" => DateTime.to_iso8601(DateTime.utc_now()),
        "mqtt_subject" => subject,
        "axis_topic" => normalized.topic,
        "service_radar" => service_radar
      }
      |> maybe_put("site", normalized.site)
      |> maybe_put("camera_id", normalized.camera_id)

    observables =
      OCSF.build_observables_from_endpoint(
        ip: normalized.ip,
        mac: normalized.mac
      )

    src_endpoint =
      %{}
      |> maybe_put("ip", normalized.ip)
      |> maybe_put("mac", normalized.mac)

    class_uid = OCSF.class_event_log_activity()
    activity_id = OCSF.activity_log_create()

    %{
      id: event_id,
      time: event_time,
      class_uid: class_uid,
      category_uid: OCSF.category_system_activity(),
      type_uid: OCSF.type_uid(class_uid, activity_id),
      activity_id: activity_id,
      activity_name: OCSF.log_activity_name(activity_id),
      severity_id: severity_id,
      severity: severity,
      message: "AXIS event: " <> normalized.topic,
      status_id: OCSF.status_success(),
      status: OCSF.status_name(OCSF.status_success()),
      status_code: nil,
      status_detail: nil,
      metadata: event_metadata,
      observables: observables,
      trace_id: nil,
      span_id: nil,
      actor: %{"app_name" => @log_provider},
      device: device,
      src_endpoint: src_endpoint,
      dst_endpoint: %{},
      log_name: @log_name,
      log_provider: @log_provider,
      log_level: String.downcase(severity),
      log_version: @log_version,
      unmapped: %{
        "axis_mqtt_payload" => payload,
        "notification" => %{
          "topic" => normalized.topic,
          "timestamp" => payload["timestamp"],
          "serial" => normalized.serial,
          "source" => normalized.source,
          "data" => normalized.data
        }
      },
      raw_data: normalize_raw_data(raw_data),
      created_at: DateTime.utc_now()
    }
  end

  # Parses `mqtt.events.axis.<site>.<camera_id>.<topic_segments...>`
  defp parse_subject_context(subject) when is_binary(subject) do
    case String.split(subject, ".") do
      ["mqtt", "events", "axis", site, camera_id | rest] ->
        topic =
          case rest do
            [] -> nil
            parts -> Enum.join(parts, "/")
          end

        {normalize_string(site), normalize_string(camera_id), normalize_string(topic)}

      _ ->
        {nil, nil, nil}
    end
  end

  defp parse_axis_timestamp(value, received_at) do
    cond do
      is_integer(value) and value > 0 ->
        epoch_to_datetime(value)

      is_float(value) and value > 0 ->
        epoch_to_datetime(trunc(value))

      is_binary(value) ->
        parse_timestamp_string(String.trim(value), received_at)

      match?(%DateTime{}, received_at) ->
        received_at

      true ->
        DateTime.utc_now()
    end
  end

  defp parse_timestamp_string("", received_at), do: fallback_timestamp(received_at)

  defp parse_timestamp_string(str, _received_at) do
    case Integer.parse(str) do
      {num, ""} when num > 0 ->
        epoch_to_datetime(num)

      _ ->
        case DateTime.from_iso8601(str) do
          {:ok, dt, _offset} -> dt
          _ -> FieldParser.parse_timestamp(str)
        end
    end
  end

  # Values >= 10^12 are Unix milliseconds (AXIS OS standard); smaller values are Unix seconds.
  defp epoch_to_datetime(value) when value >= 1_000_000_000_000 do
    DateTime.from_unix!(value, :millisecond)
  end

  defp epoch_to_datetime(value) do
    DateTime.from_unix!(value, :second)
  end

  defp fallback_timestamp(%DateTime{} = dt), do: dt
  defp fallback_timestamp(_), do: DateTime.utc_now()

  defp classify_severity(topic, data) do
    lower_topic = String.downcase(topic)
    active? = event_active?(data)

    severity_id =
      cond do
        not active? ->
          OCSF.severity_informational()

        Enum.any?(@high_severity_topic_patterns, &String.contains?(lower_topic, &1)) ->
          OCSF.severity_high()

        Enum.any?(@low_severity_topic_patterns, &String.contains?(lower_topic, &1)) ->
          OCSF.severity_low()

        true ->
          OCSF.severity_informational()
      end

    {severity_id, OCSF.severity_name(severity_id)}
  end

  defp event_active?(data) when is_map(data) and map_size(data) > 0 do
    indicator =
      Enum.find_value(
        ["active", "tampering", "state", "logical_state", "triggered", "alarm", "detected"],
        &Map.get(data, &1)
      )

    case indicator do
      nil -> true
      val when val in [false, 0, "0", "false", "False", "FALSE", "inactive", "clear"] -> false
      _ -> true
    end
  end

  defp event_active?(_data), do: true

  defp extract_serial(payload, source) do
    normalize_string(
      payload["serial"] ||
        payload["serialNumber"] ||
        payload["serial_number"] ||
        source["serial"] ||
        source["SerialNumber"]
    )
  end

  defp extract_mac(payload, source, serial) do
    raw =
      normalize_string(
        payload["mac"] ||
          payload["macAddress"] ||
          payload["mac_address"] ||
          source["mac"] ||
          source["MACAddress"]
      )

    PluginDeviceAttribution.normalize_mac(raw || serial)
  end

  defp extract_ip(payload, source) do
    normalize_string(
      payload["ip"] ||
        payload["ipAddress"] ||
        payload["ip_address"] ||
        payload["address"] ||
        source["ip"] ||
        source["address"]
    )
  end

  defp initial_device_uid(%{serial: serial}) when is_binary(serial), do: "axis:" <> serial
  defp initial_device_uid(%{camera_id: camera_id}), do: "axis:" <> camera_id

  defp deterministic_event_id(subject, normalized, event_time, raw_data) do
    payload_hash = Base.encode16(:crypto.hash(:sha256, raw_data), case: :lower)

    StableId.uuid(
      "axis-mqtt:" <>
        subject <>
        ":" <>
        (normalized.serial || normalized.camera_id) <>
        ":" <>
        Integer.to_string(DateTime.to_unix(event_time, :millisecond)) <>
        ":" <> payload_hash
    )
  end

  defp emit_drop(reason, subject) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :axis_mqtt, :dropped],
      %{count: 1},
      %{reason: reason, subject: subject || "mqtt.events.axis.unknown"}
    )

    Logger.warning("Dropped malformed AXIS MQTT event",
      reason: inspect(reason),
      subject: subject
    )
  end

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_), do: %{}

  defp normalize_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_string(_), do: nil

  defp normalize_raw_data(data) when is_binary(data) do
    if String.valid?(data), do: data, else: Base.encode64(data)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
