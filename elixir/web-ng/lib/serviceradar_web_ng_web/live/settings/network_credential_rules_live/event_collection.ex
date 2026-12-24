defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollection do
  @moduledoc """
  The "collect events" setting of a credential rule.

  A plugin that can collect events from its targets reads the setting from the
  rule's metadata, and says so in the provisioning part of its manifest. The rule
  form offers the setting only for such a plugin.
  """

  @key "collect_events"

  @doc "Whether a plugin provisioned from this profile reads the setting from the rule."
  def supported?(profile), do: param(profile) != nil

  @doc "The value to show for a rule, or the plugin's default when the rule has none."
  def form_value(metadata, profile) do
    case metadata do
      %{@key => value} when is_boolean(value) -> value
      _missing -> default(profile)
    end
  end

  @doc "Adds the chosen value to a rule's metadata when the profile supports it."
  def put_metadata(metadata, profile, enabled?) do
    if supported?(profile), do: Map.put(metadata, @key, enabled?), else: metadata
  end

  defp default(profile) do
    case param(profile) do
      %{"default" => true} -> true
      _off_or_unsupported -> false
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
