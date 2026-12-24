defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventMode do
  @moduledoc """
  The "event delivery" setting of a credential rule: whether a plugin reads a few
  events at every poll or the agent keeps a connection to every device open.

  The rule form offers it only for a plugin that reads the setting from the
  rule's metadata and whose installed version can keep connections open.
  """

  @key "event_mode"
  @live "listen_websocket"
  @labels %{
    "pull_websocket" => "Sampled: read a few events at every poll",
    @live => "Live: keep a connection to every device open",
    "mqtt_push" => "MQTT: devices publish their events",
    "disabled" => "Off"
  }
  # The other modes need settings this form does not have. A rule that has one
  # keeps it.
  @offered ["pull_websocket", @live]

  @doc "Whether the plugin of this profile can be switched to live events by a rule."
  def supported?(profile), do: param(profile) != nil and @live in modes(profile)

  @doc "The mode the plugin would use for a rule with this metadata; nil when unsupported."
  def form_value(metadata, profile) do
    if supported?(profile) do
      valid(metadata, profile) || param(profile)["default"] || hd(@offered)
    end
  end

  @doc "The choices for a rule that now has the mode `current`."
  def options(current) do
    [current | @offered]
    |> Enum.filter(&Map.has_key?(@labels, &1))
    |> Enum.uniq()
    |> Enum.sort_by(&Enum.find_index(@offered, fn mode -> mode == &1 end))
    |> Enum.map(&{@labels[&1], &1})
  end

  @doc "Gives form params the plugin's default when missing, or drops the setting when unsupported."
  def put_form_default(params, profile) do
    case form_value(params, profile) do
      nil -> Map.delete(params, @key)
      mode -> Map.put(params, @key, mode)
    end
  end

  @doc "Adds the mode chosen in the form params to a rule's metadata when the profile supports it."
  def put_metadata(metadata, profile, params) do
    mode = supported?(profile) && valid(params, profile)
    if mode, do: Map.put(metadata, @key, mode), else: metadata
  end

  defp valid(%{@key => mode}, profile) when is_binary(mode) do
    mode = mode |> String.trim() |> String.downcase()
    if mode in modes(profile), do: mode
  end

  defp valid(_values, _profile), do: nil

  defp modes(profile) do
    case profile do
      %{"config_schema" => %{"properties" => %{@key => %{"enum" => modes}}}} when is_list(modes) -> modes
      _profile -> []
    end
  end

  defp param(%{"provisioning" => %{"consumers" => consumers}}) when is_list(consumers) do
    Enum.find_value(consumers, fn
      %{"params" => %{@key => %{"$source" => "metadata", "key" => @key} = param}} -> param
      _consumer -> nil
    end)
  end

  defp param(_profile), do: nil
end
