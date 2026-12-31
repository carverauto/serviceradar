defmodule ServiceRadar.NetworkDiscovery.L2Inventory.Mac do
  @moduledoc """
  Canonical MAC address normalization shared across L2 inventory ingestion,
  queries, and Subnet Explorer tracing.

  All valid 48-bit MAC addresses are stored and queried as lowercase
  colon-delimited hex (`aa:bb:cc:dd:ee:ff`), matching Go mapper output and
  SRQL `mac:` filter canonicalization.
  """

  @spec canonicalize(term()) :: String.t()
  def canonicalize(mac) when is_binary(mac) do
    trimmed = String.trim(mac)

    hex =
      trimmed
      |> String.replace(~r/[:\-\.\s]/, "")
      |> String.downcase()

    if byte_size(hex) == 12 and String.match?(hex, ~r/\A[0-9a-f]{12}\z/) do
      <<a::binary-size(2), b::binary-size(2), c::binary-size(2), d::binary-size(2),
        e::binary-size(2), f::binary-size(2)>> =
        hex

      "#{a}:#{b}:#{c}:#{d}:#{e}:#{f}"
    else
      String.downcase(trimmed)
    end
  end

  def canonicalize(_), do: ""
end
