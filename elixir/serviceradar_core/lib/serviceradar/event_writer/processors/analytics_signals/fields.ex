defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Telemetry, as: EventWriterTelemetry

  @ocsf_detection_finding_class_uid Schema.ocsf_detection_finding_class_uid()

  def normalize_event_type(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> String.replace("-", "_")
    |> case do
      "" -> "unknown"
      normalized -> normalized
    end
  end

  def normalize_event_type(_), do: "unknown"

  def build_context(type, id) when is_binary(id) do
    normalized = String.trim(id)
    if normalized == "", do: nil, else: %{"type" => type, "id" => normalized}
  end

  def build_context(_type, _id), do: nil

  def normalize_time(value, subject)

  def normalize_time(%DateTime{} = dt, _subject), do: dt

  def normalize_time(value, subject) when is_integer(value) do
    value
    |> unix_time_unit()
    |> then(&DateTime.from_unix(value, &1))
    |> case do
      {:ok, dt} -> dt
      _ -> fallback_ingest_time(subject, :invalid_unix_time)
    end
  rescue
    _ -> fallback_ingest_time(subject, :invalid_unix_time)
  end

  def normalize_time(value, subject) when is_float(value) do
    value
    |> trunc()
    |> normalize_time(subject)
  end

  def normalize_time(value, subject) when is_binary(value) do
    trimmed = String.trim(value)

    case Integer.parse(trimmed) do
      {int, ""} ->
        normalize_time(int, subject)

      _ ->
        case DateTime.from_iso8601(trimmed) do
          {:ok, dt, _} -> dt
          _ -> fallback_ingest_time(subject, :malformed_timestamp)
        end
    end
  rescue
    _ -> fallback_ingest_time(subject, :malformed_timestamp)
  end

  def normalize_time(value, subject) do
    case DateTime.from_iso8601(to_string(value)) do
      {:ok, dt, _} -> dt
      _ -> fallback_ingest_time(subject, :malformed_timestamp)
    end
  rescue
    _ -> fallback_ingest_time(subject, :malformed_timestamp)
  end

  defp fallback_ingest_time(subject, reason) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :causal_signals, :timestamp_fallback],
      %{count: 1},
      %{
        subject_class: EventWriterTelemetry.subject_class(subject),
        reason: reason
      }
    )

    DateTime.utc_now()
  end

  defp unix_time_unit(value) do
    value
    |> abs()
    |> case do
      unix when unix >= 100_000_000_000_000_000 -> :nanosecond
      unix when unix >= 100_000_000_000_000 -> :microsecond
      unix when unix >= 100_000_000_000 -> :millisecond
      _ -> :second
    end
  end

  def anomaly_shaped_payload?(payload, event_type \\ nil)

  def anomaly_shaped_payload?(payload, event_type) when is_map(payload) do
    normalized_event_type =
      normalize_event_type(event_type || payload["event_type"] || payload["eventType"])

    finding_type = normalize_event_type(payload["finding_type"] || payload["findingType"])

    payload["class_uid"] == @ocsf_detection_finding_class_uid or
      is_map(payload["anomaly"]) or
      normalized_event_type in ["anomaly", "anomaly_detection"] or
      finding_type in ["detection", "anomaly", "anomaly_detection"]
  end

  def anomaly_shaped_payload?(_, _), do: false

  def payload_device_uid(payload) do
    first_non_blank([
      payload["device_uid"],
      payload["deviceUid"],
      get_in(payload, ["device", "uid"])
    ])
  end

  def put_if_missing(map, _key, nil), do: map
  def put_if_missing(map, key, value), do: Map.put_new(map, key, value)

  def normalize_src_endpoint(payload) do
    ip = payload["peer_ip"] || payload["peer_addr"] || payload["src_ip"] || payload["source_ip"]
    asn = normalize_int(payload["peer_asn"] || payload["peerAsn"])

    %{"ip" => normalize_optional_string(ip), "asn" => asn}
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  def stable_event_identity(subject, payload, raw_data) do
    source_id =
      payload["event_id"] ||
        payload["id"] ||
        payload["eventId"] ||
        payload["alert_id"] ||
        payload["message_id"]

    stable_key =
      if is_binary(source_id) and source_id != "" do
        "#{subject}:#{source_id}"
      else
        hash = Base.encode16(:crypto.hash(:sha256, raw_data), case: :lower)
        "#{subject}:#{hash}"
      end

    deterministic_uuid(stable_key)
  end

  def deterministic_uuid(key) do
    <<a1::32, a2::16, a3::16, a4::16, a5::48, _rest::binary>> = :crypto.hash(:sha256, key)
    # Set version 4 and variant 10xx for UUID compliance.
    versioned_a3 = a3 |> Bitwise.band(0x0FFF) |> Bitwise.bor(0x4000)
    versioned_a4 = a4 |> Bitwise.band(0x3FFF) |> Bitwise.bor(0x8000)

    "~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b"
    |> :io_lib.format([a1, a2, versioned_a3, versioned_a4, a5])
    |> IO.iodata_to_binary()
  end

  def first_non_blank(values) when is_list(values) do
    values
    |> Enum.map(&normalize_optional_string/1)
    |> Enum.find(&is_binary/1)
  end

  def first_present(values) when is_list(values) do
    Enum.find(values, fn
      nil -> false
      value when is_binary(value) -> String.trim(value) != ""
      _ -> true
    end)
  end

  defp normalize_optional_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_optional_string(value) when is_integer(value), do: Integer.to_string(value)
  defp normalize_optional_string(value) when is_float(value), do: Float.to_string(value)
  defp normalize_optional_string(_), do: nil

  def normalize_int(value) when is_integer(value), do: value

  def normalize_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  def normalize_int(_), do: nil

  def normalize_float(value) when is_float(value), do: value
  def normalize_float(value) when is_integer(value), do: value / 1

  def normalize_float(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {float, ""} -> float
      _ -> nil
    end
  end

  def normalize_float(_), do: nil

  def prefix_from_fields(payload) when is_map(payload) do
    with prefix_addr when is_binary(prefix_addr) <-
           normalize_optional_string(payload["prefix_addr"]),
         prefix_len when is_integer(prefix_len) <- normalize_int(payload["prefix_len"]) do
      "#{prefix_addr}/#{prefix_len}"
    else
      _ -> nil
    end
  end

  # A binary payload can be valid UTF-8 and still hold NUL, which text cannot store.
  def normalize_raw_data(data) when is_binary(data) do
    if String.valid?(data) and not String.contains?(data, <<0>>) do
      data
    else
      Base.encode64(data)
    end
  end

  def normalize_raw_data(data), do: inspect(data)
end
