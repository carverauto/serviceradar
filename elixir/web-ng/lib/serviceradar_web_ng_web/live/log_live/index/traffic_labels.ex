defmodule ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels do
  @moduledoc false

  def format_bucket(seconds) when is_integer(seconds) and seconds < 60, do: "#{seconds}s"

  def format_bucket(seconds) when is_integer(seconds) and rem(seconds, 3600) == 0, do: "#{div(seconds, 3600)}h"

  def format_bucket(seconds) when is_integer(seconds) and rem(seconds, 60) == 0, do: "#{div(seconds, 60)}m"

  def format_bucket(seconds) when is_integer(seconds), do: "#{seconds}s"

  def format_netflow_bytes(nil), do: "0 B"

  def format_netflow_bytes(bytes) when is_binary(bytes) do
    case Integer.parse(bytes) do
      {value, _} -> format_netflow_bytes(value)
      _ -> "—"
    end
  end

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1_073_741_824,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  def format_netflow_bytes(bytes) when is_integer(bytes), do: "#{Float.round(bytes / 1_073_741_824, 2)} GB"

  def format_netflow_bytes(_), do: "—"

  def format_netflow_bps(nil), do: "0 bps"

  def format_netflow_bps(value) when is_integer(value) do
    format_netflow_bps(value * 1.0)
  end

  def format_netflow_bps(value) when is_float(value) do
    cond do
      value >= 1_000_000_000 -> "#{Float.round(value / 1_000_000_000, 2)} Gbps"
      value >= 1_000_000 -> "#{Float.round(value / 1_000_000, 2)} Mbps"
      value >= 1_000 -> "#{Float.round(value / 1_000, 1)} Kbps"
      value >= 0 -> "#{Float.round(value, 0)} bps"
      true -> "—"
    end
  end

  def format_netflow_bps(_), do: "—"
end
