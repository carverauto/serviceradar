defmodule ServiceRadarWebNGWeb.Helpers.WebAddress do
  @moduledoc """
  Decides whether a value from outside this deployment can be shown as a link.
  """

  @doc "Whether the value is an http or https URL with a host. Show anything else as plain text."
  @spec web_address?(term()) :: boolean()
  def web_address?("https://" <> _rest = url), do: host?(url)
  def web_address?("http://" <> _rest = url), do: host?(url)
  def web_address?(_value), do: false

  defp host?(url), do: URI.parse(url).host not in [nil, ""]
end
