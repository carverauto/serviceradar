defmodule ServiceRadar.NetworkDiscovery.BmpSessions.RouterConnection do
  @moduledoc """
  Current BMP collector connection state for a monitored router (`platform.bmp_router_connections`).
  """

  use Ecto.Schema

  @schema_prefix "platform"
  @primary_key {:router_ip, :string, autogenerate: false}

  schema "bmp_router_connections" do
    field(:connection_id, :string)
    field(:state, :string)
    field(:connected_at, :utc_datetime_usec)
    field(:last_seen_at, :utc_datetime_usec)
    field(:disconnected_at, :utc_datetime_usec)
    field(:last_stream_seq, :integer)
    field(:updated_at, :utc_datetime_usec)
  end

  @type t :: %__MODULE__{
          router_ip: String.t(),
          connection_id: String.t(),
          state: String.t(),
          connected_at: DateTime.t(),
          last_seen_at: DateTime.t(),
          disconnected_at: DateTime.t() | nil,
          last_stream_seq: integer() | nil,
          updated_at: DateTime.t()
        }
end
