defmodule ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession do
  @moduledoc """
  Current BGP peer session state projected from BMP Peer Up/Down notifications
  (`platform.bmp_peer_sessions`).
  """

  use Ecto.Schema

  @schema_prefix "platform"
  @primary_key {:id, :binary_id, autogenerate: true}

  schema "bmp_peer_sessions" do
    field(:router_ip, :string)
    field(:peer_type, :integer, default: 0)
    field(:peer_distinguisher, :string, default: "")
    field(:peer_ip, :string)
    field(:peer_asn, :integer)
    field(:peer_bgp_id, :string)
    field(:local_asn, :integer)
    field(:state, :string)
    field(:confidence, :string)
    field(:last_transition_at, :utc_datetime_usec)
    field(:last_reason_code, :integer)
    field(:last_reason, :string)
    field(:connection_id, :string)
    field(:last_stream_seq, :integer)
    field(:unknown_or_down_since, :utc_datetime_usec)
    field(:device_uid, :string)
    field(:interface_uid, :string)
    field(:interface_join_status, :string, default: "unmatched")
    field(:interface_join_candidates, {:array, :string}, default: [])

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          router_ip: String.t(),
          peer_type: integer(),
          peer_distinguisher: String.t(),
          peer_ip: String.t(),
          peer_asn: integer(),
          peer_bgp_id: String.t() | nil,
          local_asn: integer() | nil,
          state: String.t(),
          confidence: String.t(),
          last_transition_at: DateTime.t(),
          last_reason_code: integer() | nil,
          last_reason: String.t() | nil,
          connection_id: String.t(),
          last_stream_seq: integer() | nil,
          unknown_or_down_since: DateTime.t() | nil,
          device_uid: String.t() | nil,
          interface_uid: String.t() | nil,
          interface_join_status: String.t(),
          interface_join_candidates: [String.t()],
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }
end
