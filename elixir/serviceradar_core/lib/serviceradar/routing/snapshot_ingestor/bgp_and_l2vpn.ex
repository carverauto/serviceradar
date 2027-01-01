defmodule ServiceRadar.Routing.SnapshotIngestor.BgpAndL2vpn do
  @moduledoc false

  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.SnapshotIngestor.Normalize
  alias ServiceRadar.Routing.TelemetryPublisher

  def ingest_bgp(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  def ingest_bgp(repo, device_uid, observed_at, now, peers, opts) do
    normalized =
      peers
      |> Enum.map(fn peer ->
        %{
          device_uid: device_uid,
          vrf: Normalize.get_val(peer, :vrf) || "default",
          peer_ip: Normalize.get_val(peer, :peer_ip) || "",
          local_ip: Normalize.get_val(peer, :local_ip),
          local_asn: Normalize.get_val(peer, :local_asn),
          remote_asn: Normalize.get_val(peer, :remote_asn),
          remote_bgp_id: Normalize.get_val(peer, :remote_bgp_id),
          state: Normalize.get_val(peer, :state) || "unknown",
          admin_status: Normalize.get_val(peer, :admin_status) || "enabled",
          source: Normalize.get_val(peer, :source) || "snmp",
          address_families: Normalize.get_map(peer, :address_families),
          prefixes_received: Normalize.get_opt_int(peer, :prefixes_received),
          prefixes_accepted: Normalize.get_opt_int(peer, :prefixes_accepted),
          prefixes_advertised: Normalize.get_opt_int(peer, :prefixes_advertised),
          updates_in: Normalize.get_opt_int(peer, :updates_in),
          updates_out: Normalize.get_opt_int(peer, :updates_out),
          uptime_seconds: Normalize.get_opt_int(peer, :uptime_seconds),
          last_error: Normalize.get_val(peer, :last_error),
          last_transition_at:
            Normalize.parse_timestamp(Normalize.get_val(peer, :last_transition_at)),
          observed_at: observed_at,
          metadata: Normalize.get_map(peer, :metadata)
        }
      end)
      |> Enum.reject(&(&1.peer_ip == ""))

    Normalize.run_in_tx(repo, fn ->
      with {:ok, _count} <- BgpPrecedence.upsert_peers(normalized, repo: repo, now: now) do
        pub_opts = Normalize.publish_opts(opts)

        Enum.reduce_while(normalized, :ok, fn peer, :ok ->
          sample =
            %{
              "device_uid" => peer.device_uid,
              "vrf" => peer.vrf,
              "peer_ip" => peer.peer_ip,
              "remote_asn" => peer.remote_asn,
              "state" => peer.state,
              "source" => peer.source,
              "observed_at" => DateTime.to_iso8601(observed_at)
            }
            |> Normalize.maybe_put("prefixes_received", peer.prefixes_received)
            |> Normalize.maybe_put("prefixes_accepted", peer.prefixes_accepted)
            |> Normalize.maybe_put("prefixes_advertised", peer.prefixes_advertised)
            |> Normalize.maybe_put("updates_in", peer.updates_in)
            |> Normalize.maybe_put("updates_out", peer.updates_out)

          case TelemetryPublisher.publish_bgp_sample(sample, pub_opts) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end
    end)
  end

  def ingest_l2vpn(_repo, _device_uid, _observed_at, _now, []), do: :ok

  def ingest_l2vpn(repo, device_uid, observed_at, now, services) do
    sql = """
    INSERT INTO platform.routing_l2vpn_services (
      id, device_uid, service_type, service_name, service_id, vrf_rd,
      oper_state, admin_state, pe_count, attachment_circuits,
      mac_fdb_count, mac_fdb_limit, source, observed_at, metadata,
      inserted_at, updated_at
    )
    VALUES (
      gen_random_uuid(), $1, $2, $3, $4, $5,
      $6, $7, $8, $9,
      $10, $11, $12, $13, $14::jsonb,
      $15, $15
    )
    ON CONFLICT (device_uid, service_type, service_name) DO UPDATE SET
      service_id = COALESCE(EXCLUDED.service_id, platform.routing_l2vpn_services.service_id),
      vrf_rd = COALESCE(EXCLUDED.vrf_rd, platform.routing_l2vpn_services.vrf_rd),
      oper_state = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.oper_state ELSE platform.routing_l2vpn_services.oper_state END,
      admin_state = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.admin_state ELSE platform.routing_l2vpn_services.admin_state END,
      pe_count = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.pe_count ELSE platform.routing_l2vpn_services.pe_count END,
      attachment_circuits = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.attachment_circuits ELSE platform.routing_l2vpn_services.attachment_circuits END,
      mac_fdb_count = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.mac_fdb_count ELSE platform.routing_l2vpn_services.mac_fdb_count END,
      mac_fdb_limit = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN COALESCE(EXCLUDED.mac_fdb_limit, platform.routing_l2vpn_services.mac_fdb_limit)
        ELSE platform.routing_l2vpn_services.mac_fdb_limit END,
      observed_at = GREATEST(EXCLUDED.observed_at, platform.routing_l2vpn_services.observed_at),
      metadata = platform.routing_l2vpn_services.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    Enum.reduce_while(services, :ok, fn svc, :ok ->
      svc_type = Normalize.normalize_l2vpn_type(Normalize.get_val(svc, :service_type))
      svc_name = to_string(Normalize.get_val(svc, :service_name) || "")

      if svc_name == "" do
        {:cont, :ok}
      else
        circuits =
          case Normalize.get_val(svc, :attachment_circuits) do
            list when is_list(list) -> Enum.filter(list, &is_map/1)
            _ -> []
          end

        params = [
          device_uid,
          svc_type,
          svc_name,
          Normalize.get_val(svc, :service_id),
          Normalize.get_val(svc, :vrf_rd),
          Normalize.normalize_state(Normalize.get_val(svc, :oper_state)),
          Normalize.normalize_state(Normalize.get_val(svc, :admin_state)),
          Normalize.get_int(svc, :pe_count, 0),
          circuits,
          Normalize.get_int(svc, :mac_fdb_count, 0),
          Normalize.get_val(svc, :mac_fdb_limit),
          Normalize.normalize_source(Normalize.get_val(svc, :source)),
          observed_at,
          Normalize.get_map(svc, :metadata),
          now
        ]

        case repo.query(sql, params) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
  end
end
