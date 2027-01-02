defmodule ServiceRadar.Routing.SnapshotIngestor do
  @moduledoc """
  Ingests control-plane routing snapshots (SNMP mapper and gNMI updates) into
  canonical CNPG current-state tables, tracks BFD flap windows via
  `ServiceRadar.Routing.BfdFlapTracker`, and publishes metrics and OCSF events
  to JetStream (`metrics.routing.{bgp,igp,bfd}` and `events.ocsf.routing.v1`).
  """

  alias ServiceRadar.Inventory.DeviceUidResolver
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.SnapshotIngestor.BgpAndL2vpn
  alias ServiceRadar.Routing.SnapshotIngestor.IgpAndBfd
  alias ServiceRadar.Routing.SnapshotIngestor.Normalize

  require Logger

  @all_tables [:bgp_peers, :igp_adjacencies, :bfd_sessions, :l2vpn_services]

  @doc """
  Ingests a JSON-encoded routing snapshot payload delivered over the durable
  edge-record pipeline.
  """
  @spec ingest_payload(binary(), keyword()) :: :ok | {:error, term()}
  def ingest_payload(message, opts \\ []) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, %{} = snapshot} ->
        ingest_snapshot(snapshot, opts)

      {:error, reason} ->
        Logger.warning("routing snapshot decode failed", reason: inspect(reason))
        {:error, {:invalid_json, reason}}
    end
  end

  @doc """
  Persists one routing snapshot (BGP, IGP, BFD, L2VPN) for a device and
  publishes BGP samples plus IGP/BFD state transitions over JetStream.
  """
  @spec ingest_snapshot(map(), keyword()) :: :ok | {:error, term()}
  def ingest_snapshot(snapshot, opts \\ []) when is_map(snapshot) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    observed_at = Normalize.parse_timestamp(Normalize.get_val(snapshot, :observed_at)) || now

    raw_device_uid =
      snapshot |> Normalize.get_val(:device_uid) |> to_string() |> String.trim()

    if raw_device_uid == "" do
      {:error, :missing_device_uid}
    else
      device_uid = DeviceUidResolver.resolve(raw_device_uid, repo: repo)
      bgp_peers = Normalize.get_list(snapshot, :bgp_peers)
      igp_adjacencies = Normalize.get_list(snapshot, :igp_adjacencies)
      bfd_sessions = Normalize.get_list(snapshot, :bfd_sessions)
      l2vpn_services = Normalize.get_list(snapshot, :l2vpn_services)
      table_status = extract_table_status(snapshot)

      if table_status.truncated != [] or table_status.failed_tables != [] do
        Logger.warning("routing snapshot contains incomplete tables",
          device_uid: device_uid,
          complete: table_status.complete,
          completed_tables: table_status.completed_tables,
          truncated: table_status.truncated,
          failed_tables: table_status.failed_tables
        )
      end

      with :ok <- BgpAndL2vpn.ingest_bgp(repo, device_uid, observed_at, now, bgp_peers, opts),
           :ok <-
             IgpAndBfd.ingest_igp(repo, device_uid, observed_at, now, igp_adjacencies, opts),
           :ok <- IgpAndBfd.ingest_bfd(repo, device_uid, observed_at, now, bfd_sessions, opts),
           :ok <-
             BgpAndL2vpn.ingest_l2vpn(repo, device_uid, observed_at, now, l2vpn_services) do
        :telemetry.execute(
          [:serviceradar, :routing, :snapshot_ingested],
          %{
            bgp_peers: length(bgp_peers),
            igp_adjacencies: length(igp_adjacencies),
            bfd_sessions: length(bfd_sessions),
            l2vpn_services: length(l2vpn_services)
          },
          %{
            device_uid: device_uid,
            complete: table_status.complete,
            completed_tables: table_status.completed_tables,
            truncated: table_status.truncated,
            failed_tables: table_status.failed_tables
          }
        )

        :ok
      end
    end
  end

  defp extract_table_status(snapshot) do
    truncated_flags = normalize_table_flags(Normalize.get_val(snapshot, :truncated))
    failed_flags = normalize_table_flags(Normalize.get_val(snapshot, :failed_tables))
    explicit_complete = Normalize.get_val(snapshot, :complete)

    candidates =
      case Normalize.get_val(snapshot, :completed_tables) do
        list when is_list(list) -> normalize_table_list(list)
        _ -> if explicit_complete == false, do: [], else: @all_tables
      end

    completed =
      Enum.filter(candidates, fn t ->
        not Map.get(truncated_flags, t, false) and not Map.get(failed_flags, t, false)
      end)

    truncated = for t <- @all_tables, Map.get(truncated_flags, t, false), do: t
    failed = for t <- @all_tables, Map.get(failed_flags, t, false), do: t

    %{
      complete: length(completed) == length(@all_tables) and truncated == [] and failed == [],
      completed_tables: completed,
      truncated: truncated,
      failed_tables: failed
    }
  end

  defp normalize_table_flags(map) when is_map(map) do
    Map.new(@all_tables, fn key ->
      val = Map.get(map, key) == true or Map.get(map, Atom.to_string(key)) == true
      {key, val}
    end)
  end

  defp normalize_table_flags(_), do: %{}

  defp normalize_table_list(list) do
    allowed = Map.new(@all_tables, &{Atom.to_string(&1), &1})

    list
    |> Enum.reduce([], fn
      atom, acc when atom in @all_tables ->
        [atom | acc]

      str, acc when is_binary(str) ->
        case Map.fetch(allowed, String.trim(str)) do
          {:ok, key} -> [key | acc]
          :error -> acc
        end

      _, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.uniq()
  end

  @doc """
  Projects a gNMI control-plane routing event (`bgp_session_state`,
  `isis_adjacency_state`, `ospf_neighbor_state`, `bfd_session_state`) into
  canonical current-state tables with `source: "gnmi"` and emits JetStream
  routing telemetry.
  """
  @spec ingest_gnmi_event(map(), keyword()) :: :ok | {:error, term()}
  def ingest_gnmi_event(event, opts \\ []) when is_map(event) do
    device_uid = to_string(Normalize.get_val(event, :device_uid) || "")

    observed_at =
      Normalize.parse_timestamp(Normalize.get_val(event, :observed_at)) || DateTime.utc_now()

    kind =
      to_string(Normalize.get_val(event, :event_kind) || Normalize.get_val(event, :kind) || "")

    case kind do
      "bgp_session_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            bgp_peers: [
              %{
                vrf: Normalize.get_val(event, :vrf) || "default",
                peer_ip: Normalize.get_val(event, :peer_ip),
                local_ip: Normalize.get_val(event, :local_ip),
                remote_asn: Normalize.get_val(event, :remote_asn),
                state: Normalize.get_val(event, :state),
                prefixes_received: Normalize.get_opt_int(event, :prefixes_received),
                prefixes_accepted: Normalize.get_opt_int(event, :prefixes_accepted),
                prefixes_advertised: Normalize.get_opt_int(event, :prefixes_advertised),
                updates_in: Normalize.get_opt_int(event, :updates_in),
                updates_out: Normalize.get_opt_int(event, :updates_out),
                uptime_seconds: Normalize.get_opt_int(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "isis_adjacency_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            igp_adjacencies: [
              %{
                protocol: "isis",
                level_or_area: Normalize.get_val(event, :level_or_area) || "L1/L2",
                interface_name: Normalize.get_val(event, :interface_name) || "",
                neighbor_id: Normalize.get_val(event, :neighbor_id) || "",
                neighbor_ip: Normalize.get_val(event, :neighbor_ip),
                state: Normalize.get_val(event, :state),
                uptime_seconds: Normalize.get_val(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "ospf_neighbor_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            igp_adjacencies: [
              %{
                protocol: Normalize.get_val(event, :protocol) || "ospf",
                level_or_area: Normalize.get_val(event, :level_or_area) || "0.0.0.0",
                interface_name: Normalize.get_val(event, :interface_name) || "",
                neighbor_id: Normalize.get_val(event, :neighbor_id) || "",
                neighbor_ip: Normalize.get_val(event, :neighbor_ip),
                state: Normalize.get_val(event, :state),
                uptime_seconds: Normalize.get_val(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "bfd_session_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            bfd_sessions: [
              %{
                vrf: Normalize.get_val(event, :vrf) || "default",
                local_ip: Normalize.get_val(event, :local_ip) || "",
                remote_ip: Normalize.get_val(event, :remote_ip) || "",
                interface_name: Normalize.get_val(event, :interface_name) || "",
                local_disc: Normalize.get_opt_int(event, :local_disc),
                remote_disc: Normalize.get_opt_int(event, :remote_disc),
                state: Normalize.get_val(event, :state),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      _ ->
        :ok
    end
  end
end
