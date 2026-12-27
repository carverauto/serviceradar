defmodule ServiceRadar.TelemetryWriter.StateOwners.DeterministicUUID do
  @moduledoc false

  @spec v7(integer(), iodata()) :: String.t()
  def v7(ts_ms, seed) when is_integer(ts_ms) do
    ms = ts_ms |> max(0) |> min(0xFFFF_FFFF_FFFF)
    <<_::4, a::12, _::2, b::62, _::bitstring>> = :crypto.hash(:sha256, seed)
    Ecto.UUID.load!(<<ms::48-big, 7::4, a::12, 2::2, b::62>>)
  end
end
