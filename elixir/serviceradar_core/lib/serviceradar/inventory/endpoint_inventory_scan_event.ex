defmodule ServiceRadar.Inventory.EndpointInventoryScanEvent do
  @moduledoc false

  alias ServiceRadar.Inventory.EndpointInventoryPayload, as: Payload
  alias ServiceRadar.TelemetryWriter.StateOwners.DeterministicUUID

  # The writer originally received a deterministic UUIDv4 string and used
  # its text as the seed for the stored UUIDv7. Keep that exact identity
  # when the same scan is replayed across an upgrade.
  @spec id(map(), DateTime.t()) :: String.t()
  def id(context, event_time) do
    seed =
      Enum.join(
        [
          "endpoint_inventory",
          context.agent_id,
          context.scan_id,
          Payload.iso8601(context.last_scan_at),
          context.state
        ],
        ":"
      )

    <<prefix::48, _::4, mid::12, _::2, tail::62, _::binary>> = :crypto.hash(:sha256, seed)
    wire_id = Ecto.UUID.load!(<<prefix::48, 4::4, mid::12, 2::2, tail::62>>)
    DeterministicUUID.v7(DateTime.to_unix(event_time, :millisecond), wire_id)
  end
end
