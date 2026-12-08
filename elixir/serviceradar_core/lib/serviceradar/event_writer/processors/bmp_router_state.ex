defmodule ServiceRadar.EventWriter.Processors.BmpRouterState do
  @moduledoc """
  EventWriter processor for BMP router connection lifecycle events on `arancini.routers.>`.

  Feeds router connection establishment, liveness heartbeats, and disconnect notifications
  into `ServiceRadar.NetworkDiscovery.BmpSessions.Projector` so BGP peer session
  confidence (`live` vs `unknown`) tracks the router's current BMP connection.
  """

  @behaviour ServiceRadar.EventWriter.Processor

  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector

  require Logger

  @impl true
  def table_name, do: "bmp_router_connections"

  @impl true
  def process_batch(messages) when is_list(messages) do
    events =
      Enum.flat_map(messages, fn message ->
        case parse_message(message) do
          {:ok, event} ->
            [event]

          {:error, reason} ->
            Logger.debug("Skipping malformed BMP router event: #{inspect(reason)}")
            []
        end
      end)

    case Projector.project_router_events(events) do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def parse_message(%{data: data, metadata: metadata})
      when is_binary(data) and is_map(metadata) do
    case Jason.decode(data) do
      {:ok, payload} when is_map(payload) ->
        opts = [
          received_at: metadata[:received_at],
          stream_seq: stream_sequence(metadata)
        ]

        Projector.parse_router_event(payload, opts)

      _ ->
        {:error, :invalid_payload}
    end
  end

  def parse_message(_), do: {:error, :invalid_payload}

  defp stream_sequence(%{jetstream_ack: %{stream_sequence: seq}}) when is_integer(seq), do: seq
  defp stream_sequence(_), do: nil
end
