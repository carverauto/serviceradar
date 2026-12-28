defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Bmp do
  @moduledoc """
  Pass typed state events to the BMP projector. The stream sequence comes from
  the writer so a delayed peer event keeps its original ordering fence.
  """

  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector

  def router(event, sequence) do
    with {:ok, fields} <- fields(event) do
      Projector.parse_router_event(fields, stream_seq: sequence)
    end
  end

  def peer(event, sequence) do
    with {:ok, fields} <- fields(event) do
      Projector.parse_peer_event(fields, stream_seq: sequence)
    end
  end

  defp fields(event) when is_map(event) do
    with ns when is_integer(ns) and ns > 0 <-
           Map.get(event, :timestamp_ns, Map.get(event, "timestamp_ns")),
         {:ok, timestamp} <- DateTime.from_unix(ns, :nanosecond) do
      {:ok,
       event |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put("timestamp", timestamp)}
    else
      _ -> {:error, :invalid_event}
    end
  end

  defp fields(_), do: {:error, :invalid_event}
end
