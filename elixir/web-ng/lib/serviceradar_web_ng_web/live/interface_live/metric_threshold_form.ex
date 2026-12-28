defmodule ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]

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
        %{} -> Map.get(metric, "name") || Map.get(metric, :name) || "Unknown"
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

  defp percentage_available?(metric_name, interface),
    do: InterfaceMetrics.octet_counter?(metric_name) and is_number(InterfaceMetrics.link_speed_bps(interface))

  defp submitted_number(text, min) do
    case text |> String.replace(~r/\A(-?)\./, "\\g{1}0.") |> Float.parse() do
      {number, ""} when is_nil(min) -> number
      {number, ""} when number >= min and trunc(number) == number -> trunc(number)
      _ -> nil
    end
  end

  defp settings_map_value(nil, _key), do: %{}
  defp settings_map_value(settings, key) when is_struct(settings), do: normalize_map(Map.get(settings, key))
  defp settings_map_value(settings, key) when is_map(settings), do: normalize_map(Map.get(settings, key))
  defp settings_map_value(_, _), do: %{}

  defp normalize_map(value) when is_map(value), do: value
  defp normalize_map(_), do: %{}

  defp config_value(config, key, default \\ nil)

  defp config_value(config, key, default) when is_map(config) do
    Enum.find([Map.get(config, key), Map.get(config, Atom.to_string(key))], default, &(not is_nil(&1)))
  end

  defp config_value(_, _key, default), do: default

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(value) when is_integer(value), do: value
  defp parse_int(_), do: nil
end
