defmodule ServiceRadar.Repo.Migrations.CreateBmpPeerSessions do
  @moduledoc """
  Creates current-state BMP router connection and BGP peer session tables in `platform`.

  - `platform.bmp_router_connections` tracks each monitored router's current collector
    connection id, connection state, and liveness timestamp.
  - `platform.bmp_peer_sessions` stores the current state and confidence (`live` or
    `unknown`) per BGP session keyed by
    `(router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn)`, along with its
    inventory join to the owning router device and egress interface.
  """

  use Ecto.Migration

  def up do
    create table(:bmp_router_connections, primary_key: false, prefix: "platform") do
      add(:router_ip, :text, primary_key: true)
      add(:connection_id, :text, null: false)
      add(:state, :text, null: false)
      add(:connected_at, :utc_datetime_usec, null: false)
      add(:last_seen_at, :utc_datetime_usec, null: false)
      add(:disconnected_at, :utc_datetime_usec)
      add(:last_stream_seq, :bigint)
      add(:updated_at, :utc_datetime_usec, null: false)
    end

    create(
      index(:bmp_router_connections, [:state, :last_seen_at],
        name: :bmp_router_connections_state_last_seen_idx,
        prefix: "platform"
      )
    )

    create table(:bmp_peer_sessions, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:router_ip, :text, null: false)
      add(:peer_type, :integer, null: false, default: 0)
      add(:peer_distinguisher, :text, null: false, default: "")
      add(:peer_ip, :text, null: false)
      add(:peer_asn, :bigint, null: false)
      add(:peer_bgp_id, :text)
      add(:local_asn, :bigint)
      add(:state, :text, null: false)
      add(:confidence, :text, null: false)
      add(:last_transition_at, :utc_datetime_usec, null: false)
      add(:last_reason_code, :integer)
      add(:last_reason, :text)
      add(:connection_id, :text, null: false)
      add(:last_stream_seq, :bigint)
      add(:unknown_or_down_since, :utc_datetime_usec)
      add(:device_uid, :text)
      add(:interface_uid, :text)
      add(:interface_join_status, :text, null: false, default: "unmatched")
      add(:interface_join_candidates, {:array, :text}, null: false, default: [])

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :bmp_peer_sessions,
        [:router_ip, :peer_type, :peer_distinguisher, :peer_ip, :peer_asn],
        name: :bmp_peer_sessions_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:bmp_peer_sessions, [:router_ip],
        name: :bmp_peer_sessions_router_ip_idx,
        prefix: "platform"
      )
    )

    create(
      index(:bmp_peer_sessions, [:device_uid, :interface_uid, :peer_asn],
        name: :bmp_peer_sessions_egress_edge_idx,
        prefix: "platform"
      )
    )

    create(
      index(:bmp_peer_sessions, [:unknown_or_down_since],
        where: "unknown_or_down_since IS NOT NULL",
        name: :bmp_peer_sessions_unknown_or_down_idx,
        prefix: "platform"
      )
    )

    create(
      index(:bmp_peer_sessions, [:interface_join_status],
        where: "interface_join_status <> 'matched'",
        name: :bmp_peer_sessions_unmatched_idx,
        prefix: "platform"
      )
    )
  end

  def down do
    drop_if_exists(table(:bmp_peer_sessions, prefix: "platform"))
    drop_if_exists(table(:bmp_router_connections, prefix: "platform"))
  end
end
