defmodule ServiceRadar.NetworkDiscovery.MapperInterfacesFenceDbTest do
  @moduledoc """
  Identity fence enforcement on `MapperResultsIngestor.ingest_interfaces/2`.

  Pins each resolved device before writing interface MAC corroboration, role
  metadata, alias states, and `discovered_interfaces`, then re-checks under row
  locks before writing. A concurrent merge redirects once to the canonical
  survivor; a retained tombstone is withheld without affecting healthy siblings;
  a second transition abandons the affected device with telemetry.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceInterfaceMac
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:mapper_interfaces_fence_db_test)
    test_pid = self()
    handler_id = "mapper-interfaces-fence-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :identity_fence, :stale],
          [:serviceradar, :identity_fence, :retained],
          [:serviceradar, :identity_fence, :abandoned]
        ],
        fn event, _measurements, metadata, _config ->
          if metadata[:pipeline] == :mapper_interfaces do
            send(test_pid, {:fence, List.last(event), metadata})
          end
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Application.delete_env(:serviceradar_core, :identity_fence_test_hooks)
    end)

    {:ok, actor: actor}
  end

  test "healthy batch writes interfaces, interface MACs, and aliases without fence drift", ctx do
    %{actor: actor} = ctx
    device = seed_device!(actor, "192.0.2.10", "00:00:5e:00:53:10", "healthy.example.com")

    payload =
      Jason.encode!([
        interface_entry(device.ip, "00:00:5e:00:53:10", 1, "eth1", [device.ip])
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    assert [%{interface_uid: "ifindex:1"}] = interfaces!(device.uid, actor)
    assert ["00005E005310"] = interface_macs!(device.uid, actor)
    assert Enum.any?(aliases!(device.uid, actor), &(&1.alias_value == device.ip))

    device_uid = device.uid
    refute_received {:fence, :stale, %{device_id: ^device_uid}}
    refute_received {:fence, :retained, %{device_id: ^device_uid}}
    refute_received {:fence, :abandoned, %{device_id: ^device_uid}}
  end

  test "concurrent merge between pin and write redirects all interface evidence to the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed_device!(actor, "192.0.2.20", "00:00:5e:00:53:20", "merge-src.example.com")
    survivor = seed_device!(actor, "192.0.2.21", "00:00:5e:00:53:21", "merge-dst.example.com")
    ts = DateTime.truncate(DateTime.utc_now(), :second)
    newer_ts = DateTime.shift(ts, minute: 1)

    once(fn ->
      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    payload =
      Jason.encode!([
        interface_entry(source.ip, "00:00:5e:00:53:20", 1, "eth1", [source.ip], newer_ts),
        interface_entry(survivor.ip, "00:00:5e:00:53:21", 1, "eth1", [survivor.ip], ts)
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_interfaces, device_id: ^source_uid}}
    refute_received {:fence, :abandoned, %{device_id: ^source_uid}}

    assert interfaces!(source.uid, actor) == []
    assert interface_macs!(source.uid, actor) == []
    assert aliases!(source.uid, actor) == []

    assert [%{interface_uid: "ifindex:1", if_phys_address: "00:00:5e:00:53:20"}] =
             interfaces!(survivor.uid, actor)

    survivor_macs = interface_macs!(survivor.uid, actor)
    assert "00005E005320" in survivor_macs
    assert "00005E005321" in survivor_macs

    survivor_alias_ips = Enum.map(aliases!(survivor.uid, actor), & &1.alias_value)
    assert source.ip in survivor_alias_ips
    assert survivor.ip in survivor_alias_ips
  end

  test "operator deletion between pin and write withholds the tombstoned device without affecting siblings",
       ctx do
    %{actor: actor} = ctx
    healthy = seed_device!(actor, "198.51.100.10", "00:00:5e:00:53:30", "keep.example.com")
    victim = seed_device!(actor, "198.51.100.11", "00:00:5e:00:53:31", "drop.example.com")

    once(fn ->
      {:ok, current} = Device.get_by_uid(victim.uid, false, actor: actor)
      assert {:ok, _} = Device.soft_delete(current, "ui_delete", "operator", actor: actor)
    end)

    payload =
      Jason.encode!([
        interface_entry(healthy.ip, "00:00:5e:00:53:30", 1, "eth1", [healthy.ip]),
        interface_entry(victim.ip, "00:00:5e:00:53:31", 1, "eth1", [victim.ip])
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    victim_uid = victim.uid
    healthy_uid = healthy.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_interfaces, device_id: ^victim_uid}}
    assert_receive {:fence, :retained, %{pipeline: :mapper_interfaces, device_id: ^victim_uid}}
    refute_received {:fence, :stale, %{device_id: ^healthy_uid}}

    assert [%{interface_uid: "ifindex:1"}] = interfaces!(healthy.uid, actor)
    assert ["00005E005330"] = interface_macs!(healthy.uid, actor)
    assert Enum.any?(aliases!(healthy.uid, actor), &(&1.alias_value == healthy.ip))

    assert interfaces!(victim.uid, actor) == []
    assert interface_macs!(victim.uid, actor) == []
    assert aliases!(victim.uid, actor) == []
  end

  test "second revision bump abandons the affected device without failing healthy siblings",
       ctx do
    %{actor: actor} = ctx
    healthy = seed_device!(actor, "198.51.100.20", "00:00:5e:00:53:40", "stable.example.com")
    churning = seed_device!(actor, "198.51.100.21", "00:00:5e:00:53:41", "storm.example.com")

    hook(fn ->
      {:ok, current} = Device.get_by_uid(churning.uid, false, actor: actor)
      assert {:ok, _} = Device.bump_identity_revision(current, actor: actor)
    end)

    payload =
      Jason.encode!([
        interface_entry(healthy.ip, "00:00:5e:00:53:40", 1, "eth1", [healthy.ip]),
        interface_entry(churning.ip, "00:00:5e:00:53:41", 1, "eth1", [churning.ip])
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    churning_uid = churning.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_interfaces, device_id: ^churning_uid}}
    assert_receive {:fence, :abandoned, %{pipeline: :mapper_interfaces, device_id: ^churning_uid}}

    assert [%{interface_uid: "ifindex:1"}] = interfaces!(healthy.uid, actor)
    assert ["00005E005340"] = interface_macs!(healthy.uid, actor)
    assert Enum.any?(aliases!(healthy.uid, actor), &(&1.alias_value == healthy.ip))

    assert interfaces!(churning.uid, actor) == []
    assert interface_macs!(churning.uid, actor) == []
    assert aliases!(churning.uid, actor) == []
  end

  test "unmerge between canonical lookup and retry pin abandons the redirected source without writing to the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed_device!(actor, "192.0.2.30", "00:00:5e:00:53:50", "unmerge-src.example.com")
    survivor = seed_device!(actor, "192.0.2.31", "00:00:5e:00:53:51", "unmerge-dst.example.com")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      mapper_interfaces_after_pin:
        once_fun(fn ->
          assert :ok =
                   IdentityReconciler.merge_devices(source.uid, survivor.uid,
                     actor: actor,
                     reason: "manual_merge"
                   )
        end),
      mapper_interfaces_before_retry_pin:
        once_fun(fn ->
          assert :ok = IdentityReconciler.unmerge_device(source.uid, actor: actor)
        end)
    })

    payload =
      Jason.encode!([
        interface_entry(source.ip, "00:00:5e:00:53:50", 1, "eth1", [source.ip]),
        interface_entry(survivor.ip, "00:00:5e:00:53:51", 2, "eth2", [survivor.ip])
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(payload, %{})

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_interfaces, device_id: ^source_uid}}
    assert_receive {:fence, :abandoned, %{pipeline: :mapper_interfaces, device_id: ^source_uid}}

    assert interfaces!(source.uid, actor) == []

    assert [%{interface_uid: "ifindex:2", if_phys_address: "00:00:5e:00:53:51"}] =
             interfaces!(survivor.uid, actor)
  end

  test "timestamp-superseded interface observation is not reported as persisted or projected",
       ctx do
    %{actor: actor} = ctx
    device = seed_device!(actor, "198.51.100.30", "00:00:5e:00:53:60", "older.example.com")
    suffix = System.unique_integer([:positive])

    newer_job =
      Ash.create!(MapperJob, %{name: "Fence newer #{suffix}"}, action: :create, actor: actor)

    older_job =
      Ash.create!(MapperJob, %{name: "Fence older #{suffix}"}, action: :create, actor: actor)

    newer_ts = DateTime.truncate(DateTime.utc_now(), :second)
    older_ts = DateTime.shift(newer_ts, minute: -5)

    newer_payload =
      Jason.encode!([
        interface_entry(
          device.ip,
          "00:00:5e:00:53:60",
          1,
          "eth1",
          [device.ip],
          newer_ts,
          %{"mapper_job_id" => newer_job.id}
        )
      ])

    older_payload =
      Jason.encode!([
        interface_entry(
          device.ip,
          "00:00:5e:00:53:60",
          1,
          "eth1",
          [device.ip],
          older_ts,
          %{"mapper_job_id" => older_job.id}
        )
      ])

    assert :ok = MapperResultsIngestor.ingest_interfaces(newer_payload, %{})
    assert [%{timestamp: stored_ts}] = interfaces!(device.uid, actor)
    assert DateTime.compare(stored_ts, newer_ts) == :eq

    assert %{last_run_status: :success, last_run_interface_count: 1} =
             Ash.get!(MapperJob, newer_job.id, actor: actor)

    assert :ok = MapperResultsIngestor.ingest_interfaces(older_payload, %{})
    assert [%{timestamp: after_ts}] = interfaces!(device.uid, actor)
    assert DateTime.compare(after_ts, newer_ts) == :eq

    assert %{last_run_status: nil, last_run_at: nil} =
             Ash.get!(MapperJob, older_job.id, actor: actor)
  end

  defp seed_device!(actor, ip, mac, hostname) do
    uid = "sr:" <> Ecto.UUID.generate()
    normalized_mac = mac |> String.replace(":", "") |> String.upcase()

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: uid,
        ip: ip,
        hostname: hostname,
        discovery_sources: ["mapper"]
      })
      |> Ash.create(actor: actor)

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: uid,
        identifier_type: :mac,
        identifier_value: normalized_mac,
        partition: "default"
      })
      |> Ash.create(actor: actor)

    device
  end

  defp interface_entry(
         device_ip,
         mac,
         if_index,
         if_name,
         ip_addresses,
         timestamp \\ nil,
         metadata \\ %{}
       ) do
    ts =
      (timestamp || DateTime.utc_now())
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    %{
      "device_id" => "default:#{device_ip}",
      "partition" => "default",
      "device_ip" => device_ip,
      "if_index" => if_index,
      "if_name" => if_name,
      "if_type" => 6,
      "if_phys_address" => mac,
      "ip_addresses" => ip_addresses,
      "timestamp" => ts,
      "metadata" => metadata
    }
  end

  defp interfaces!(device_id, actor) do
    {:ok, rows} = Interface.list_by_device(device_id, actor: actor)
    rows
  end

  defp interface_macs!(device_id, actor) do
    DeviceInterfaceMac
    |> Ash.Query.filter(device_id == ^device_id)
    |> Ash.read!(actor: actor)
    |> Enum.map(& &1.mac)
    |> Enum.sort()
  end

  defp aliases!(device_id, actor) do
    {:ok, rows} = DeviceAliasState.list_by_device(device_id, actor: actor)
    rows
  end

  defp once(fun), do: hook(once_fun(fun))

  defp once_fun(fun) do
    fired = :atomics.new(1, [])

    fn ->
      if :atomics.compare_exchange(fired, 1, 0, 1) == :ok, do: fun.()
    end
  end

  defp hook(fun) do
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      mapper_interfaces_after_pin: fun
    })
  end
end
