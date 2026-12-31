defmodule ServiceRadarWebNGWeb.EventLive.Show.Presentation do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload

  @field_labels %{
    "_remote_addr" => "Remote Address",
    "short_message" => "Message",
    "timestamp" => "Timestamp",
    "event_timestamp" => "Event Time",
    "time" => "Event Time",
    "created_at" => "Created At",
    "updated_at" => "Updated At",
    "trace_id" => "Trace ID",
    "span_id" => "Span ID",
    "host" => "Host",
    "level" => "Level",
    "severity" => "Severity",
    "severity_id" => "Severity ID",
    "class_uid" => "Class UID",
    "category_uid" => "Category UID",
    "type_uid" => "Type UID",
    "activity_id" => "Activity ID",
    "activity_name" => "Activity",
    "status_id" => "Status ID",
    "status_code" => "Status Code",
    "status_detail" => "Status Detail",
    "log_name" => "Log Name",
    "log_provider" => "Log Provider",
    "log_level" => "Log Level",
    "log_version" => "Log Version"
  }

  attr(:value, :any, default: nil)

  def severity_badge(assigns) do
    variant = severity_variant(assigns.value)
    label = severity_label(assigns.value)

    assigns = assigns |> assign(:variant, variant) |> assign(:label, label)

    ~H"""
    <.ui_badge variant={@variant} size="sm">{@label}</.ui_badge>
    """
  end

  defp severity_variant(value) do
    case normalize_severity(value) do
      s when s in ["critical", "fatal", "error"] -> "error"
      s when s in ["high", "warn", "warning"] -> "warning"
      s when s in ["medium", "info", "informational"] -> "info"
      s when s in ["low", "debug", "ok"] -> "success"
      _ -> "ghost"
    end
  end

  defp severity_label(nil), do: "—"
  defp severity_label(""), do: "—"
  defp severity_label(value) when is_binary(value), do: value
  defp severity_label(value), do: to_string(value)

  defp normalize_severity(nil), do: ""
  defp normalize_severity(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp normalize_severity(v), do: v |> to_string() |> normalize_severity()

  def entry_id(event, idx) do
    case Map.get(event, "id") || Map.get(event, "event_id") do
      <<_::binary-size(16)>> = bin -> uuid_to_string(bin)
      id when is_binary(id) and id != "" -> id
      _ -> "row-#{idx}"
    end
  end

  defp uuid_to_string(<<a::binary-size(4), b::binary-size(2), c::binary-size(2), d::binary-size(2), e::binary-size(6)>>) do
    Base.encode16(a, case: :lower) <>
      "-" <>
      Base.encode16(b, case: :lower) <>
      "-" <>
      Base.encode16(c, case: :lower) <>
      "-" <>
      Base.encode16(d, case: :lower) <>
      "-" <>
      Base.encode16(e, case: :lower)
  end

  defp uuid_to_string(other), do: to_string(other)

  def message_preview(body, max \\ 72)

  def message_preview(body, max) when is_binary(body) do
    body = body |> String.trim() |> String.replace(~r/\s+/, " ")

    cond do
      body == "" -> "—"
      String.length(body) <= max -> body
      true -> String.slice(body, 0, max - 1) <> "…"
    end
  end

  def message_preview(_, _), do: "—"

  def event_message(event) when is_map(event) do
    case Map.get(event, "short_message") || Map.get(event, "message") do
      v when is_binary(v) -> AnomalyCapacityComponents.plain_reason(v)
      _ -> ""
    end
  end

  def event_message(_), do: ""

  def event_headline(event) when is_map(event) do
    msg = event_message(event)

    cond do
      String.trim(msg) != "" ->
        msg
        |> String.trim()
        |> String.replace(~r/\s+/, " ")
        |> then(fn s ->
          if String.length(s) > 120, do: String.slice(s, 0, 119) <> "…", else: s
        end)

      is_binary(Map.get(event, "activity_name")) and Map.get(event, "activity_name") != "" ->
        Map.get(event, "activity_name")

      true ->
        nil
    end
  end

  def event_headline(_), do: nil

  def event_source_kind(event) when is_map(event) do
    log_name = Map.get(event, "log_name")
    provider = Map.get(event, "log_provider")

    cond do
      Payload.anomaly_finding?(event) ->
        "anomaly"

      Payload.capacity_forecast_event?(event) ->
        "capacity"

      Payload.waf_event?(event) ->
        "waf"

      Payload.falco_event?(event) ->
        "falco"

      is_binary(log_name) and String.contains?(log_name, "oban") ->
        "oban"

      is_binary(provider) and provider != "" ->
        provider

      is_binary(Map.get(event, "activity_name")) and Map.get(event, "activity_name") != "" ->
        Map.get(event, "activity_name")

      true ->
        "event"
    end
  end

  def event_source_kind(_), do: "event"

  def nested_string(map, path) when is_map(map) and is_list(path) do
    case Payload.nested_value(map, path) do
      v when is_binary(v) and v != "" -> v
      v when is_number(v) or is_boolean(v) -> to_string(v)
      _ -> nil
    end
  end

  def nested_string(_, _), do: nil

  def shorten_module(nil), do: nil
  def shorten_module(""), do: nil

  def shorten_module(name) when is_binary(name) do
    parts = String.split(name, ".")

    if length(parts) > 3 do
      parts |> Enum.take(-3) |> Enum.join(".")
    else
      name
    end
  end

  def shorten_module(other), do: to_string(other)

  def blank_value?(nil), do: true
  def blank_value?(""), do: true
  def blank_value?("—"), do: true
  def blank_value?(_), do: false

  def display_value(value) when value in [nil, ""], do: "—"
  def display_value(value) when is_binary(value), do: value
  def display_value(value), do: to_string(value)

  def blank?(value), do: value in [nil, ""]

  def field_label(field) when is_binary(field) do
    case Map.get(@field_labels, field) do
      nil -> humanize_field(field)
      label -> label
    end
  end

  def field_label(field), do: to_string(field)

  def humanize_field(field) when is_binary(field) do
    field
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def escape_value(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  def escape_value(other), do: escape_value(to_string(other))

  def format_error(%Jason.DecodeError{} = err), do: Exception.message(err)
  def format_error(%ArgumentError{} = err), do: Exception.message(err)
  def format_error(%{errors: errors}) when is_list(errors), do: Enum.map_join(errors, "; ", &format_error/1)

  def format_error(%{field: field, message: message}) when is_atom(field) and is_binary(message),
    do: "#{field} #{message}"

  def format_error(%{message: message}) when is_binary(message), do: message
  def format_error(reason) when is_binary(reason), do: reason
  def format_error(reason), do: inspect(reason)

  # RBAC check - only operators and admins can create rules
  def can_create_rules?(%{user: _} = scope), do: ServiceRadarWebNG.RBAC.can?(scope, "observability.rules.create")

  def can_create_rules?(_), do: false
end
