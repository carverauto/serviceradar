defmodule ServiceRadar.Inventory.ProcessSnapshotSubjectDbTest do
  @moduledoc """
  Which device a host's process listing lands on.

  A `serviceradar.netprobe.process.v1` payload lists the sockets of the
  reporting agent's own host, so its subject is the attested agent and not the
  address the payload carries. On a multi-homed host that address can be one the
  device record does not hold, or one another device holds.

  Each test hands payload bytes to `DiscoveryIngestor` and lets the real queue
  and `SyncIngestor` write them, because the identity a listing is written under
  is decided across that whole path.
  """
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Agent.Discovery.V1.DiscoveryEnvelope
  alias Serviceradar.Agent.Netprobe.V1.ProcessSnapshot
  alias Serviceradar.Agent.Netprobe.V1.ProcessSnapshotBatch
  alias Serviceradar.Agent.Netprobe.V1.ProcessSnapshotEntry
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Ingestion.WorkerBudget
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DiscoveryIngestor
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Inventory.SyncIngestorQueue
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @host_ip "192.0.2.201"
  @collector_ip "198.51.100.201"
  @other_ip "192.0.2.202"
  @observed_at 1_787_500_000_000_000_000

  # Tests wait for the write's own signal. This only bounds a hang.
  @signal_timeout_ms 30_000

  defmodule SignallingIngestor do
    @moduledoc false
    def ingest_updates(updates, opts) do
      result = SyncIngestor.ingest_updates(updates, opts)

      send(
        Application.fetch_env!(:serviceradar_core, :process_snapshot_test_pid),
        {:written, result}
      )

      result
    end
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    if !Process.whereis(WorkerBudget), do: start_supervised!({WorkerBudget, pool_size: 8})
    tasks = start_supervised!({Task.Supervisor, []})
    queue = start_supervised!({SyncIngestorQueue, name: nil, task_supervisor: tasks})

    put_env(:sync_ingestor, SignallingIngestor)
    put_env(:process_snapshot_test_pid, self())
    put_env(:sync_ingestor_queue_server, queue)

    actor = SystemActor.system(:process_snapshot_subject_db_test)
    {:ok, actor: actor, agent_id: "agent-host-#{System.unique_integer([:positive])}"}
  end

  test "a listing lands on the agent's device when no device holds the collector's address", %{
    actor: actor,
    agent_id: agent_id
  } do
    uid = check_in!(agent_id, @host_ip)
    before = inventory(agent_id)

    ingest_process_snapshot(agent_id, @collector_ip)

    device = device!(uid, actor)
    assert device.metadata["local_processes.entry_count"] == "2"
    assert device.metadata["local_processes.protocols"] == "tcp,udp"

    assert [
             %{
               "comm" => "synthetic-a",
               "local_ip" => "0.0.0.0",
               "local_port" => 8080,
               "pid" => 101,
               "transport_protocol" => "tcp"
             },
             %{
               "comm" => "synthetic-b",
               "local_ip" => "0.0.0.0",
               "local_port" => 53,
               "pid" => 102,
               "transport_protocol" => "udp"
             }
           ] = Jason.decode!(device.metadata["local_processes.entries"])

    assert inventory(agent_id) == before
    refute Jason.encode!(device.metadata) =~ @collector_ip
  end

  for holding <- [:primary, :confirmed_alias] do
    test "a listing leaves another device holding the collector's address as its #{holding} alone",
         %{actor: actor, agent_id: agent_id} do
      uid = check_in!(agent_id, @host_ip)
      other = other_holder!(unquote(holding), actor)
      before = inventory(agent_id)

      ingest_process_snapshot(agent_id, @collector_ip)

      assert device!(uid, actor).metadata["local_processes.entry_count"] == "2"
      assert device!(other.uid, actor) == other
      assert inventory(agent_id) == before
    end
  end

  test "a listing from an agent with no device creates nothing", %{agent_id: agent_id} do
    before = inventory(agent_id)

    ingest_process_snapshot(agent_id, @collector_ip)

    assert inventory(agent_id) == before
  end

  test "a listing does not revive or replace the agent's deleted device", %{
    actor: actor,
    agent_id: agent_id
  } do
    uid = check_in!(agent_id, @host_ip)

    {:ok, _deleted} =
      uid |> device!(actor) |> Device.soft_delete("operator_removed", "operator", actor: actor)

    before = inventory(agent_id)

    ingest_process_snapshot(agent_id, @host_ip)

    assert inventory(agent_id) == before
  end

  test "a listing is not written to a device now bound to another agent", %{
    actor: actor,
    agent_id: agent_id
  } do
    uid = check_in!(agent_id, @host_ip)

    Repo.query!(
      "UPDATE platform.ocsf_devices SET agent_id = 'agent-replacement' WHERE uid = $1",
      [
        uid
      ]
    )

    bound_elsewhere = device!(uid, actor)
    before = inventory(agent_id)

    ingest_process_snapshot(agent_id, @collector_ip)

    assert device!(uid, actor) == bound_elsewhere
    assert inventory(agent_id) == before
  end

  defp check_in!(agent_id, ip) do
    {:ok, uid} =
      AgentGatewaySync.ensure_device_for_agent(agent_id, %{
        hostname: "agent-host.example.com",
        source_ip: ip,
        partition: "default"
      })

    uid
  end

  defp ingest_process_snapshot(agent_id, collector_ip) do
    payload =
      ProcessSnapshotBatch.encode(%ProcessSnapshotBatch{
        subject_ip: collector_ip,
        snapshot: %ProcessSnapshot{
          fingerprint: "synthetic-listing-1",
          observed_at_unix_nano: @observed_at,
          entries: [
            %ProcessSnapshotEntry{
              local_ip: "0.0.0.0",
              local_port: 8080,
              transport_protocol: "tcp",
              pid: 101,
              comm: "synthetic-a"
            },
            %ProcessSnapshotEntry{
              local_ip: "0.0.0.0",
              local_port: 53,
              transport_protocol: "udp",
              pid: 102,
              comm: "synthetic-b"
            }
          ]
        }
      })

    envelope =
      DiscoveryEnvelope.encode(%DiscoveryEnvelope{
        schema: "serviceradar.netprobe.process.v1",
        producer_id: "netprobe",
        observation_scope: "host",
        snapshot_id: "synthetic-snapshot-1",
        part_index: 0,
        part_count: 1,
        complete: true,
        generated_at_unix_nano: @observed_at,
        payload: payload
      })

    assert :ok =
             DiscoveryIngestor.ingest(envelope, %{
               producer_type: "native-addon",
               producer_id: "netprobe",
               agent_id: agent_id,
               gateway_id: "gateway-synthetic",
               partition_id: "default"
             })

    assert_receive {:written, :ok}, @signal_timeout_ms
  end

  # Another device at the collector's address. It owns no identifier, which is the
  # holder an alias conflict merges away rather than one it only invalidates.
  defp other_holder!(:primary, actor), do: create_device!(@collector_ip, actor)

  defp other_holder!(:confirmed_alias, actor) do
    device = create_device!(@other_ip, actor)

    {:ok, alias_state} =
      DeviceAliasState.create_detected(
        %{
          device_id: device.uid,
          partition: "default",
          alias_type: :ip,
          alias_value: @collector_ip,
          metadata: %{"source" => "test"}
        },
        actor: actor
      )

    {:ok, _confirmed} = DeviceAliasState.confirm(alias_state, actor: actor)
    device
  end

  defp create_device!(ip, actor) do
    uid = "sr:" <> Ecto.UUID.generate()

    Device
    |> Ash.Changeset.for_create(:create, %{uid: uid, hostname: "other.example.com", ip: ip})
    |> Ash.create!(actor: actor)

    device!(uid, actor)
  end

  defp device!(uid, actor) do
    {:ok, %Device{} = device} = Device.get_by_uid(uid, false, actor: actor)
    device
  end

  # Every row that says which device is which: the devices at either address or naming
  # the agent, the identifiers they or the agent hold, the alias rows of the addresses,
  # and the merges of those devices.
  defp inventory(agent_id) do
    addresses = [@host_ip, @collector_ip, @other_ip]

    devices =
      rows(
        """
        SELECT uid, ip, deleted_at IS NULL, identity_revision FROM platform.ocsf_devices
        WHERE ip = ANY($1) OR agent_id = $2 OR metadata->>'agent_id' = $2
        ORDER BY uid
        """,
        [addresses, agent_id]
      )

    uids = Enum.map(devices, &hd/1)

    %{
      devices: devices,
      identifiers:
        rows(
          """
          SELECT identifier_type, identifier_value, partition, device_id
          FROM platform.device_identifiers
          WHERE device_id = ANY($1) OR identifier_value = $2
          ORDER BY 1, 2, 3
          """,
          [uids, agent_id]
        ),
      aliases:
        rows(
          """
          SELECT device_id, alias_value, state, sighting_count
          FROM platform.device_alias_states
          WHERE device_id = ANY($1) OR alias_value = ANY($2)
          ORDER BY 1, 2
          """,
          [uids, addresses]
        ),
      merges:
        rows(
          """
          SELECT from_device_id, to_device_id FROM platform.merge_audit
          WHERE from_device_id = ANY($1) OR to_device_id = ANY($1)
          ORDER BY 1, 2
          """,
          [uids]
        )
    }
  end

  defp rows(sql, params), do: Repo.query!(sql, params).rows

  defp put_env(key, value) do
    previous = Application.fetch_env(:serviceradar_core, key)
    Application.put_env(:serviceradar_core, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:serviceradar_core, key, old)
        :error -> Application.delete_env(:serviceradar_core, key)
      end
    end)
  end
end
