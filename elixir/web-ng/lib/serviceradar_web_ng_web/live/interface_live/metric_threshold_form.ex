defmodule ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias ServiceRadar.Inventory.InterfaceMetrics

  @submitted_numbers [
    {"value", "Threshold value", nil},
    {"duration_seconds", "Duration", 0},
    {"alert_threshold", "Event count", 1},
    {"alert_window_seconds", "Window", 1},
    {"alert_cooldown_seconds", "Cooldown", 0},
    {"alert_renotify_seconds", "Renotify", 0}
  ]

  def open(socket, metric_name) do
    config = threshold_config(socket.assigns.settings, metric_name)
    form = to_form(form_values(metric_name, config, socket.assigns.interface), as: :metric)

    socket
    |> assign(:metric_form, form)
    |> assign(:metric_modal_metric, metric_name)
    |> assign(:metric_modal_open, true)
  end

  def submitted_numbers(params) do
    Enum.reduce_while(@submitted_numbers, {:ok, params}, fn {field, label, min}, {:ok, params} ->
      text = to_string(params[field])
      number = submitted_number(text, min)

      cond do
        text == "" -> {:cont, {:ok, params}}
        number -> {:cont, {:ok, Map.put(params, field, number)}}
        min -> {:halt, {:invalid, "#{label} must be a whole number of at least #{min}."}}
        true -> {:halt, {:invalid, "#{label} must be a number."}}
      end
    end)
  end

  def threshold_config(settings, metric) do
    metric_name =
      case metric do
        %{} -> metric_raw_name(metric)
        name -> name
      end

    thresholds = settings_map_value(settings, :metric_thresholds)
    normalize_map(Map.get(thresholds, metric_name) || Map.get(thresholds, to_string(metric_name)))
  end

  def form_values(metric_name, config, interface) do
    alert = config_value(config, :alert, %{})
    event = config_value(config, :event, %{})

    %{
      "name" => metric_name,
      "threshold_type" => current_threshold_type(metric_name, config, interface),
      "comparison" => config_value(config, :comparison, ""),
      "value" => InterfaceMetrics.threshold_number(config_value(config, :value)) || "",
      "duration_seconds" => InterfaceMetrics.duration_seconds(config_value(config, :duration_seconds)),
      "event_severity" => InterfaceMetrics.event_severity(config),
      "event_message" => config_value(event, :message, ""),
      "alert_threshold" => parse_int(config_value(alert, :threshold)) || 1,
      "alert_window_seconds" => parse_int(config_value(alert, :window_seconds)) || 300,
      "alert_cooldown_seconds" => parse_int(config_value(alert, :cooldown_seconds)) || 300,
      "alert_renotify_seconds" => parse_int(config_value(alert, :renotify_seconds)) || 21_600,
      "alert_severity" => config_value(alert, :severity, "warning"),
      "alert_title" => config_value(alert, :title, ""),
      "alert_description" => config_value(alert, :description, "")
    }
    |> Map.new(fn {key, value} -> {key, if(is_binary(value) or is_number(value), do: value, else: "")} end)
    |> Map.merge(%{
      "enabled" => InterfaceMetrics.enabled_flag?(config_value(config, :enabled), true),
      "alert_enabled" => InterfaceMetrics.enabled_flag?(config_value(alert, :enabled), false)
    })
  end

  def keep_threshold_type(params, metric_name, socket) do
    %{settings: settings, interface: interface} = socket.assigns

    type =
      case params["threshold_type"] do
        "absolute" ->
          "absolute"

        submitted ->
          if submitted == "percentage" and percentage_available?(metric_name, interface),
            do: submitted,
            else: current_threshold_type(metric_name, threshold_config(settings, metric_name), interface)
      end

    Map.put(params, "threshold_type", type)
  end

  defp current_threshold_type(metric_name, config, interface) do
    default =
      if config == %{} and percentage_available?(metric_name, interface),
        do: "percentage",
        else: "absolute"

    if config_value(config, :threshold_type, default) == "percentage", do: "percentage", else: "absolute"
  end

  defp submitted_number(text, min) do
    case text |> String.replace(~r/\A(-?)\./, "\\g{1}0.") |> Float.parse() do
      {number, ""} when is_nil(min) -> number
      {number, ""} when number >= min and trunc(number) == number -> trunc(number)
      _ -> nil
    end
  end

  def metric_event_enabled?(settings, metric, interface) do
    config = threshold_config(settings, metric)

    InterfaceMetrics.evaluated_threshold?(
      settings_list_value(settings, :metrics_selected),
      metric_raw_name(metric),
      config
    ) and (config_value(config, :threshold_type) != "percentage" or has_interface_speed?(interface))
  end

  def metric_alert_enabled?(settings, metric, interface) do
    alert = settings |> threshold_config(metric) |> config_value(:alert)

    metric_event_enabled?(settings, metric, interface) and
      InterfaceMetrics.enabled_flag?(config_value(alert, :enabled), false)
  end

  def invalid_percentage?(metric_name, threshold_type),
    do: threshold_type == "percentage" and not InterfaceMetrics.octet_counter?(metric_name)

  def edited_metric_config(params, metric_name, stored, interface) do
    [shown, edited] =
      for values <- [form_values(metric_name, stored, interface), params] do
        values
        |> Map.new(fn {key, value} -> {key, value |> to_string() |> String.replace(["\r", "\n"], "")} end)
        |> build_metric_config()
      end

    cond do
      edited == shown -> stored
      stored == %{} -> edited
      edited["severity"] == shown["severity"] -> apply_edits(stored, shown, edited)
      true -> stored |> apply_edits(shown, edited) |> Map.update!("event", &Map.delete(&1, "severity_id"))
    end
  end

  defp apply_edits(stored, shown, edited) do
    for key <- Map.keys(Map.merge(shown, edited)), shown[key] != edited[key], reduce: stored do
      config ->
        case edited[key] do
          nil -> Map.delete(config, key)
          %{} = nested -> Map.put(config, key, config |> settings_map_value(key) |> apply_edits(shown[key], nested))
          value -> Map.put(config, key, value)
        end
    end
  end

  defp build_metric_config(params) do
    event = %{}
    event = maybe_put(event, "severity", blank_to_nil(params["event_severity"]))
    event = maybe_put(event, "message", blank_to_nil(params["event_message"]))

    alert = %{
      "enabled" => param_bool(params["alert_enabled"], false),
      "threshold" => parse_int(params["alert_threshold"]) || 1,
      "window_seconds" => parse_int(params["alert_window_seconds"]) || 300,
      "cooldown_seconds" => parse_int(params["alert_cooldown_seconds"]) || 300,
      "renotify_seconds" => parse_int(params["alert_renotify_seconds"]) || 21_600,
      "severity" => blank_to_nil(params["alert_severity"]),
      "title" => blank_to_nil(params["alert_title"]),
      "description" => blank_to_nil(params["alert_description"])
    }

    %{
      "enabled" => param_bool(params["enabled"], true),
      "threshold_type" => params["threshold_type"],
      "comparison" => blank_to_nil(params["comparison"]),
      "value" => InterfaceMetrics.threshold_number(params["value"]),
      "duration_seconds" => InterfaceMetrics.duration_seconds(params["duration_seconds"]),
      "severity" => blank_to_nil(params["event_severity"]),
      "event" => compact_map(event),
      "alert" => compact_map(alert)
    }
  end

  def param_bool(nil, default), do: default
  def param_bool("true", _default), do: true
  def param_bool("on", _default), do: true
  def param_bool(true, _default), do: true
  def param_bool(false, _default), do: false
  def param_bool("false", _default), do: false
  def param_bool(_value, default), do: default

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  def blank_to_nil(nil), do: nil
  def blank_to_nil(""), do: nil
  def blank_to_nil(value), do: value

  defp compact_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end
end
