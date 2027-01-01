defmodule ServiceRadar.Repo.Migrations.CreateRoutingAndL2InventoryTables do
  @moduledoc """
  Creates control-plane routing observability tables and persisted L2 switching
  inventory tables in the `platform` schema.

  Routing tables:
  - `platform.routing_bgp_peers` — unified BGP peer sessions (`bmp > gnmi > snmp`)
  - `platform.routing_igp_adjacencies` — IS-IS, OSPF, and OSPFv3 adjacencies
  - `platform.routing_bfd_sessions` — BFD session state and flap counters
  - `platform.routing_l2vpn_services` — VPLS, VPWS, SPBM, and VRF transport inventory

  L2 switching inventory tables (all carry completed-snapshot generation tracking
  so unchanged re-observed rows advance freshness and only absent entries expire):
  - `platform.device_vlans`
  - `platform.device_stp_ports`
  - `platform.device_arp_entries`
  - `platform.device_fdb_entries`
  - `platform.interface_lag_members`
  """

  use Ecto.Migration

  def up do
    create_routing_bgp_peers()
    create_routing_igp_adjacencies()
    create_routing_bfd_sessions()
    create_routing_l2vpn_services()

    create_device_vlans()
    create_device_stp_ports()
    create_device_arp_entries()
    create_device_fdb_entries()
    create_interface_lag_members()

    backfill_bmp_peer_sessions()
    update_gnmi_preset_constraints()
  end

  def down do
    restore_gnmi_preset_constraints()
    drop_if_exists(table(:interface_lag_members, prefix: "platform"))
    drop_if_exists(table(:device_fdb_entries, prefix: "platform"))
    drop_if_exists(table(:device_arp_entries, prefix: "platform"))
    drop_if_exists(table(:device_stp_ports, prefix: "platform"))
    drop_if_exists(table(:device_vlans, prefix: "platform"))

    drop_if_exists(table(:routing_l2vpn_services, prefix: "platform"))
    drop_if_exists(table(:routing_bfd_sessions, prefix: "platform"))
    drop_if_exists(table(:routing_igp_adjacencies, prefix: "platform"))
    drop_if_exists(table(:routing_bgp_peers, prefix: "platform"))
  end

  defp create_routing_bgp_peers do
    create table(:routing_bgp_peers, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:vrf, :text, null: false, default: "default")
      add(:peer_ip, :text, null: false)
      add(:local_ip, :text)
      add(:local_asn, :bigint)
      add(:remote_asn, :bigint)
      add(:remote_bgp_id, :text)
      add(:state, :text, null: false, default: "unknown")
      add(:admin_status, :text, null: false, default: "enabled")
      add(:source, :text, null: false)
      add(:address_families, :map, null: false, default: %{})
      add(:prefixes_received, :bigint, null: false, default: 0)
      add(:prefixes_accepted, :bigint, null: false, default: 0)
      add(:prefixes_advertised, :bigint, null: false, default: 0)
      add(:updates_in, :bigint, null: false, default: 0)
      add(:updates_out, :bigint, null: false, default: 0)
      add(:uptime_seconds, :bigint, null: false, default: 0)
      add(:last_error, :text)
      add(:last_transition_at, :utc_datetime_usec)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:routing_bgp_peers, [:device_uid, :vrf, :peer_ip],
        name: :routing_bgp_peers_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_bgp_peers, [:state, :source],
        name: :routing_bgp_peers_state_source_idx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_bgp_peers, [:remote_asn],
        name: :routing_bgp_peers_remote_asn_idx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_bgp_peers, [:observed_at],
        name: :routing_bgp_peers_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_bgp_peers, :routing_bgp_peers_source_check,
        check: "source IN ('bmp', 'gnmi', 'snmp')",
        prefix: "platform"
      )
    )
  end

  defp create_routing_igp_adjacencies do
    create table(:routing_igp_adjacencies, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:protocol, :text, null: false)
      add(:level_or_area, :text, null: false, default: "")
      add(:interface_name, :text, null: false, default: "")
      add(:neighbor_id, :text, null: false)
      add(:neighbor_ip, :text)
      add(:neighbor_system_name, :text)
      add(:state, :text, null: false, default: "unknown")
      add(:uptime_seconds, :bigint, null: false, default: 0)
      add(:metric, :integer)
      add(:source, :text, null: false, default: "snmp")
      add(:last_transition_at, :utc_datetime_usec)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :routing_igp_adjacencies,
        [:device_uid, :protocol, :level_or_area, :interface_name, :neighbor_id],
        name: :routing_igp_adjacencies_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_igp_adjacencies, [:protocol, :state],
        name: :routing_igp_adjacencies_protocol_state_idx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_igp_adjacencies, [:observed_at],
        name: :routing_igp_adjacencies_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_igp_adjacencies, :routing_igp_adjacencies_protocol_check,
        check: "protocol IN ('isis', 'ospf', 'ospfv3')",
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_igp_adjacencies, :routing_igp_adjacencies_source_check,
        check: "source IN ('gnmi', 'snmp')",
        prefix: "platform"
      )
    )
  end

  defp create_routing_bfd_sessions do
    create table(:routing_bfd_sessions, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:vrf, :text, null: false, default: "default")
      add(:local_ip, :text, null: false, default: "")
      add(:remote_ip, :text, null: false)
      add(:interface_name, :text, null: false, default: "")
      add(:local_disc, :bigint)
      add(:remote_disc, :bigint)
      add(:state, :text, null: false, default: "unknown")
      add(:diagnostic, :text)
      add(:min_tx_ms, :integer)
      add(:min_rx_ms, :integer)
      add(:detect_multiplier, :integer)
      add(:flaps_1h, :integer, null: false, default: 0)
      add(:flaps_24h, :integer, null: false, default: 0)
      add(:is_flapping, :boolean, null: false, default: false)
      add(:source, :text, null: false, default: "snmp")
      add(:last_transition_at, :utc_datetime_usec)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :routing_bfd_sessions,
        [:device_uid, :vrf, :local_ip, :remote_ip, :interface_name],
        name: :routing_bfd_sessions_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_bfd_sessions, [:is_flapping, :state],
        name: :routing_bfd_sessions_flapping_state_idx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_bfd_sessions, [:observed_at],
        name: :routing_bfd_sessions_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_bfd_sessions, :routing_bfd_sessions_source_check,
        check: "source IN ('gnmi', 'snmp')",
        prefix: "platform"
      )
    )
  end

  defp create_routing_l2vpn_services do
    create table(:routing_l2vpn_services, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:service_type, :text, null: false)
      add(:service_name, :text, null: false)
      add(:service_id, :text)
      add(:vrf_rd, :text)
      add(:oper_state, :text, null: false, default: "unknown")
      add(:admin_state, :text, null: false, default: "unknown")
      add(:pe_count, :integer, null: false, default: 0)
      add(:attachment_circuits, {:array, :map}, null: false, default: [])
      add(:mac_fdb_count, :bigint, null: false, default: 0)
      add(:mac_fdb_limit, :bigint)
      add(:source, :text, null: false, default: "snmp")
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:routing_l2vpn_services, [:device_uid, :service_type, :service_name],
        name: :routing_l2vpn_services_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_l2vpn_services, [:service_type, :oper_state],
        name: :routing_l2vpn_services_type_state_idx,
        prefix: "platform"
      )
    )

    create(
      index(:routing_l2vpn_services, [:observed_at],
        name: :routing_l2vpn_services_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_l2vpn_services, :routing_l2vpn_services_type_check,
        check: "service_type IN ('vpls', 'vpws', 'spbm', 'vrf')",
        prefix: "platform"
      )
    )

    create(
      constraint(:routing_l2vpn_services, :routing_l2vpn_services_source_check,
        check: "source IN ('gnmi', 'snmp')",
        prefix: "platform"
      )
    )
  end

  defp create_device_vlans do
    create table(:device_vlans, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:vlan_id, :integer, null: false)
      add(:name, :text, null: false, default: "")
      add(:status, :text, null: false, default: "active")
      add(:tagged_ports, {:array, :text}, null: false, default: [])
      add(:untagged_ports, {:array, :text}, null: false, default: [])
      add(:unique_mac_count, :integer, null: false, default: 0)
      add(:last_seen_generation, :bigint, null: false, default: 0)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:device_vlans, [:device_uid, :vlan_id],
        name: :device_vlans_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:device_vlans, [:vlan_id],
        name: :device_vlans_vlan_id_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_vlans, [:device_uid, :last_seen_generation],
        name: :device_vlans_device_gen_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_vlans, [:observed_at],
        name: :device_vlans_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:device_vlans, :device_vlans_vlan_id_check,
        check: "vlan_id >= 0 AND vlan_id <= 4095",
        prefix: "platform"
      )
    )
  end

  defp create_device_stp_ports do
    create table(:device_stp_ports, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:instance_id, :integer, null: false, default: 0)
      add(:if_index, :integer)
      add(:if_name, :text, null: false)
      add(:bridge_port, :integer)
      add(:port_role, :text, null: false, default: "unknown")
      add(:port_state, :text, null: false, default: "unknown")
      add(:path_cost, :integer)
      add(:priority, :integer)
      add(:designated_root, :text)
      add(:designated_bridge, :text)
      add(:is_root_bridge, :boolean, null: false, default: false)
      add(:last_seen_generation, :bigint, null: false, default: 0)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:device_stp_ports, [:device_uid, :instance_id, :if_name],
        name: :device_stp_ports_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:device_stp_ports, [:device_uid, :last_seen_generation],
        name: :device_stp_ports_device_gen_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_stp_ports, [:observed_at],
        name: :device_stp_ports_observed_at_idx,
        prefix: "platform"
      )
    )
  end

  defp create_device_arp_entries do
    create table(:device_arp_entries, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:vrf, :text, null: false, default: "default")
      add(:ip_address, :text, null: false)
      add(:ip_version, :integer, null: false, default: 4)
      add(:mac_address, :text, null: false)
      add(:if_index, :integer)
      add(:if_name, :text)
      add(:vlan_id, :integer)
      add(:entry_type, :text, null: false, default: "dynamic")
      add(:last_seen_generation, :bigint, null: false, default: 0)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:device_arp_entries, [:device_uid, :vrf, :ip_address],
        name: :device_arp_entries_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:device_arp_entries, [:ip_address],
        name: :device_arp_entries_ip_address_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_arp_entries, [:mac_address],
        name: :device_arp_entries_mac_address_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_arp_entries, [:device_uid, :last_seen_generation],
        name: :device_arp_entries_device_gen_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_arp_entries, [:observed_at],
        name: :device_arp_entries_observed_at_idx,
        prefix: "platform"
      )
    )

    create(
      constraint(:device_arp_entries, :device_arp_entries_ip_version_check,
        check: "ip_version IN (4, 6)",
        prefix: "platform"
      )
    )
  end

  defp create_device_fdb_entries do
    create table(:device_fdb_entries, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:vlan_id, :integer, null: false, default: 0)
      add(:mac_address, :text, null: false)
      add(:if_index, :integer)
      add(:if_name, :text, null: false)
      add(:bridge_port, :integer)
      add(:entry_status, :text, null: false, default: "learned")
      add(:last_seen_generation, :bigint, null: false, default: 0)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:device_fdb_entries, [:device_uid, :vlan_id, :mac_address, :if_name],
        name: :device_fdb_entries_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:device_fdb_entries, [:mac_address],
        name: :device_fdb_entries_mac_address_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_fdb_entries, [:vlan_id],
        name: :device_fdb_entries_vlan_id_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_fdb_entries, [:device_uid, :last_seen_generation],
        name: :device_fdb_entries_device_gen_idx,
        prefix: "platform"
      )
    )

    create(
      index(:device_fdb_entries, [:observed_at],
        name: :device_fdb_entries_observed_at_idx,
        prefix: "platform"
      )
    )
  end

  defp create_interface_lag_members do
    create table(:interface_lag_members, primary_key: false, prefix: "platform") do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:lag_if_index, :integer)
      add(:lag_if_name, :text, null: false)
      add(:member_if_index, :integer)
      add(:member_if_name, :text, null: false)
      add(:lacp_state, :text, null: false, default: "unknown")
      add(:oper_state, :text, null: false, default: "unknown")
      add(:source, :text, null: false, default: "snmp")
      add(:last_seen_generation, :bigint, null: false, default: 0)
      add(:observed_at, :utc_datetime_usec, null: false)
      add(:metadata, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:interface_lag_members, [:device_uid, :lag_if_name, :member_if_name],
        name: :interface_lag_members_identity_uidx,
        prefix: "platform"
      )
    )

    create(
      index(:interface_lag_members, [:device_uid, :lag_if_name],
        name: :interface_lag_members_device_lag_idx,
        prefix: "platform"
      )
    )

    create(
      index(:interface_lag_members, [:device_uid, :last_seen_generation],
        name: :interface_lag_members_device_gen_idx,
        prefix: "platform"
      )
    )

    create(
      index(:interface_lag_members, [:observed_at],
        name: :interface_lag_members_observed_at_idx,
        prefix: "platform"
      )
    )
  end

  defp backfill_bmp_peer_sessions do
    execute("""
    DO $$
    BEGIN
      IF to_regclass('platform.bmp_peer_sessions') IS NOT NULL THEN
        INSERT INTO platform.routing_bgp_peers (
          id, device_uid, vrf, peer_ip, local_ip, local_asn, remote_asn, remote_bgp_id,
          state, admin_status, source, address_families,
          prefixes_received, prefixes_accepted, prefixes_advertised,
          updates_in, updates_out, uptime_seconds,
          last_error, last_transition_at, observed_at, metadata, inserted_at, updated_at
        )
        SELECT
          gen_random_uuid(),
          ranked.device_uid,
          ranked.vrf,
          ranked.peer_ip,
          ranked.router_ip,
          ranked.local_asn,
          ranked.peer_asn,
          ranked.peer_bgp_id,
          CASE WHEN lower(ranked.state) = 'up' THEN 'established' ELSE lower(ranked.state) END,
          'enabled',
          'bmp',
          '{}'::jsonb,
          0, 0, 0, 0, 0, 0,
          ranked.last_reason,
          ranked.last_transition_at,
          COALESCE(ranked.last_transition_at, ranked.updated_at, now()),
          jsonb_strip_nulls(jsonb_build_object('bmp_connection_id', ranked.connection_id, 'bmp_peer_type', ranked.peer_type)),
          now(),
          now()
        FROM (
          SELECT DISTINCT ON (
            COALESCE(NULLIF(s.device_uid, ''), s.router_ip),
            CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
                 THEN s.peer_distinguisher ELSE 'default' END,
            s.peer_ip
          )
            COALESCE(NULLIF(s.device_uid, ''), s.router_ip) AS device_uid,
            CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
                 THEN s.peer_distinguisher ELSE 'default' END AS vrf,
            s.peer_ip,
            s.router_ip,
            s.local_asn,
            s.peer_asn,
            s.peer_bgp_id,
            s.state,
            s.last_reason,
            s.last_transition_at,
            s.updated_at,
            s.connection_id,
            s.peer_type
          FROM platform.bmp_peer_sessions s
          WHERE COALESCE(NULLIF(s.device_uid, ''), s.router_ip) IS NOT NULL
            AND s.peer_ip IS NOT NULL
            AND s.confidence = 'live'
          ORDER BY
            COALESCE(NULLIF(s.device_uid, ''), s.router_ip),
            CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
                 THEN s.peer_distinguisher ELSE 'default' END,
            s.peer_ip,
            COALESCE(s.last_transition_at, s.updated_at) DESC NULLS LAST,
            CASE WHEN lower(s.state) = 'up' THEN 1 ELSE 0 END DESC,
            s.updated_at DESC NULLS LAST,
            s.id DESC
        ) ranked
        ON CONFLICT (device_uid, vrf, peer_ip) DO NOTHING;
      END IF;
    END $$;
    """)
  end

  defp update_gnmi_preset_constraints do
    execute("""
    DO $$
    BEGIN
      IF to_regclass('platform.gnmi_profiles') IS NOT NULL THEN
        ALTER TABLE platform.gnmi_profiles DROP CONSTRAINT IF EXISTS gnmi_profiles_preset_check;
        ALTER TABLE platform.gnmi_profiles ADD CONSTRAINT gnmi_profiles_preset_check
          CHECK (preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'routing_control_plane', 'custom'));
      END IF;
      IF to_regclass('platform.gnmi_device_overrides') IS NOT NULL THEN
        ALTER TABLE platform.gnmi_device_overrides DROP CONSTRAINT IF EXISTS gnmi_device_overrides_preset_check;
        ALTER TABLE platform.gnmi_device_overrides ADD CONSTRAINT gnmi_device_overrides_preset_check
          CHECK (preset IS NULL OR preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'routing_control_plane', 'custom'));
      END IF;
    END $$;
    """)
  end

  defp restore_gnmi_preset_constraints do
    execute("""
    DO $$
    BEGIN
      IF to_regclass('platform.gnmi_profiles') IS NOT NULL THEN
        ALTER TABLE platform.gnmi_profiles DROP CONSTRAINT IF EXISTS gnmi_profiles_preset_check;
        ALTER TABLE platform.gnmi_profiles ADD CONSTRAINT gnmi_profiles_preset_check
          CHECK (preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'custom'));
      END IF;
      IF to_regclass('platform.gnmi_device_overrides') IS NOT NULL THEN
        ALTER TABLE platform.gnmi_device_overrides DROP CONSTRAINT IF EXISTS gnmi_device_overrides_preset_check;
        ALTER TABLE platform.gnmi_device_overrides ADD CONSTRAINT gnmi_device_overrides_preset_check
          CHECK (preset IS NULL OR preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'custom'));
      END IF;
    END $$;
    """)
  end
end
