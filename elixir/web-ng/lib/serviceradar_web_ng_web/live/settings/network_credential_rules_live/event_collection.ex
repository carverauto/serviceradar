defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollection do
  @moduledoc """
  The "collect events" setting of a credential rule.

  A plugin that can collect events from its targets reads the setting from the
  rule's metadata, and says so in the provisioning part of its manifest. The rule
  form offers the setting only for such a plugin.
  """

  alias ServiceRadar.Credentials.CredentialParameterTemplate

  @key "collect_events"

  @doc "Whether a plugin provisioned from this profile reads the setting from the rule."
  def supported?(profile), do: param(profile) != nil

  @doc """
  The value the plugin would read from a rule's metadata, or the plugin's default
  when the rule has none or an unreadable one.
  """
  def form_value(metadata, profile) do
    case param(profile) do
      nil ->
        false

      param ->
        with :error <- read(param, metadata),
             :error <- read(param, %{}) do
          false
        else
          {:ok, value} -> value
        end
    end
  end

  @doc "Gives form params the plugin's default when missing, or drops the setting when unsupported."
  def put_form_default(params, profile) do
    if supported?(profile),
      do: Map.put_new(params, @key, form_value(%{}, profile)),
      else: Map.delete(params, @key)
  end

  @doc "Adds the value chosen in the form params to a rule's metadata when the profile supports it."
  def put_metadata(metadata, profile, params) do
    if supported?(profile),
      do: Map.put(metadata, @key, form_value(Map.take(params, [@key]), profile)),
      else: metadata
  end

  defp read(param, metadata) do
    case CredentialParameterTemplate.render(
           %{@key => Map.put(param, "type", "boolean")},
           %{rule: %{metadata: metadata}}
         ) do
      {:ok, %{@key => value}} when is_boolean(value) -> {:ok, value}
      _unreadable -> :error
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
