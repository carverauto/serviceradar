defmodule ServiceRadar.Observability.DiscardedAdvisoryFeeds do
  @moduledoc """
  Settles plugin results that carry vulnerability advisory feeds.

  Nothing stores advisories any more, but older plugins can still send them. The status of
  the result is recorded like any other. The feeds beside it are dropped, and the ingestor
  logs the reason below with the identity of the plugin.
  """

  @behaviour ServiceRadar.Observability.PluginResultHandler

  alias ServiceRadar.Observability.PluginResultHandler

  @feed_keys ["advisory_feed", "advisory_feeds", "vulnerability_advisories"]

  @impl PluginResultHandler
  def settled_reasons, do: [:advisory_feeds_no_longer_stored]

  @impl PluginResultHandler
  def refused_reasons, do: []

  @impl PluginResultHandler
  def supports?(payload, _status) when is_map(payload) do
    carries_feeds?(payload) or payload |> Map.get("details") |> decode() |> carries_feeds?()
  end

  def supports?(_payload, _status), do: false

  @impl PluginResultHandler
  def ingest(_payload, _status, _opts), do: {:settled, :advisory_feeds_no_longer_stored}

  defp carries_feeds?(map) when is_map(map) do
    Enum.any?(@feed_keys, &(Map.get(map, &1) not in [nil, [], %{}]))
  end

  defp carries_feeds?(_other), do: false

  defp decode(details) when is_binary(details) do
    case Jason.decode(details) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> nil
    end
  end

  defp decode(details), do: details
end
