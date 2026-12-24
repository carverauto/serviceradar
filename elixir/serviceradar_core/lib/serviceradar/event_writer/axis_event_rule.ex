defmodule ServiceRadar.EventWriter.AxisEventRule do
  @moduledoc """
  What an AXIS device event means: whether something started or ended, and how
  severe it is.

  Events arrive over MQTT (`Processors.AxisMqttEvents`) and through the
  `axis-camera` plugin's WebSocket connection (`Processors.Events`). Both have
  the same topic and data, so both get their severity and message here.

  The plugin reads the same state values to decide which events are news. Its
  tests and this module's share `go/cmd/wasm-plugins/axis/testdata/axis_event_states.json`.
  """

  alias ServiceRadar.EventWriter.OCSF

  @log_provider "axis-camera"
  @message_prefix "AXIS event: "

  @state_keys [
    "active",
    "tampering",
    "state",
    "logical_state",
    "triggered",
    "alarm",
    "detected",
    "disruption",
    "is_moving"
  ]
  @cleared_values [false, 0, "0", "false", "False", "FALSE", "inactive", "clear"]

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

  @type state :: :active | :cleared | nil

  @doc "Whether the event starts or ends something; nil when it does not say."
  @spec state(term()) :: state()
  def state(data) when is_map(data) do
    case Enum.find_value(@state_keys, &wrap(Map.get(data, &1))) do
      nil -> nil
      {:ok, value} when value in @cleared_values -> :cleared
      {:ok, _value} -> :active
    end
  end

  def state(_data), do: nil

  @doc "The severity of an event. One that ends something is informational."
  @spec severity(String.t(), term()) :: {non_neg_integer(), String.t()}
  def severity(topic, data) do
    topic = String.downcase(topic)

    severity_id =
      cond do
        state(data) == :cleared -> OCSF.severity_informational()
        String.contains?(topic, @high_severity_topic_patterns) -> OCSF.severity_high()
        String.contains?(topic, @low_severity_topic_patterns) -> OCSF.severity_low()
        true -> OCSF.severity_informational()
      end

    {severity_id, OCSF.severity_name(severity_id)}
  end

  @doc "The event's message, which says when something is active or cleared."
  @spec message(String.t(), term()) :: String.t()
  def message(topic, data) do
    case state(data) do
      nil -> @message_prefix <> topic
      state -> "#{@message_prefix}#{topic} (#{state})"
    end
  end

  @doc "The topic in a message made by `message/2`, or nil for any other message."
  @spec topic_from_message(String.t()) :: String.t() | nil
  def topic_from_message(message) do
    case String.trim(message) do
      "AXIS event:" <> rest ->
        rest
        |> String.trim()
        |> String.replace_suffix(" (active)", "")
        |> String.replace_suffix(" (cleared)", "")

      _other ->
        nil
    end
  end

  @doc """
  Gives an event the plugin read over WebSocket its severity and message. Any
  other event is returned unchanged.
  """
  @spec put_classification(map()) :: map()
  def put_classification(
        %{
          "log_provider" => @log_provider,
          "unmapped" => %{
            "axis_ws_payload" => %{
              "params" => %{"notification" => %{"topic" => topic} = notification}
            }
          }
        } = event
      )
      when is_binary(topic) and topic != "" do
    data = notification_data(notification)
    {severity_id, severity} = severity(topic, data)

    Map.merge(event, %{
      "severity_id" => severity_id,
      "severity" => severity,
      "log_level" => String.downcase(severity),
      "message" => message(topic, data)
    })
  end

  def put_classification(event), do: event

  defp notification_data(%{"message" => %{"data" => data}}), do: data
  defp notification_data(_notification), do: nil

  # `false` is a value too, so it cannot stand for "not found".
  defp wrap(nil), do: nil
  defp wrap(value), do: {:ok, value}
end
