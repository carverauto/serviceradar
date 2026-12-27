defmodule ServiceRadar.Inventory.DeletedDeviceSightingsDbTest do
  @moduledoc """
  What each evidence path records when it finds a device that an operator deleted, and when
  those rows go away (change `keep-operator-deletions`, D3). Every path runs through its own
  ingest entry point.
  """
  use ServiceRadar.DataCase, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.DeletedDeviceReports
  alias ServiceRadar.Camera.InventoryIngestor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Inventory.DeletedDeviceSighting
  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor
  alias ServiceRadar.Test.CameraLifecycleFixtures
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    n = System.unique_integer([:positive, :monotonic])

    {:ok,
     n: n,
     actor: SystemActor.system(:deleted_device_sightings_db_test),
     ip: TestSupport.unique_device_ip(),
     hostname: "sighted-#{n}.example.com",
     mac: mac(n)}
  end

  describe "a sweep" do
    test "that answers three times keeps one row with count 3", ctx do
      device = deleted_device!(ctx)
      group = sweep_group!(ctx)

      for _run <- 1..3, do: sweep!(ctx, group, %{"available" => true, "hostname" => ctx.hostname})

      assert [sighting] = sightings(ctx, device.uid)
      assert {sighting.observer_kind, sighting.observer_ref} == {:sweep, group.id}
      assert sighting.seen_count == 3
      assert {sighting.address, sighting.hostname} == {ctx.ip, ctx.hostname}
      assert DateTime.after?(sighting.last_seen_at, sighting.first_seen_at)
      refute sighting.acknowledged
    end

    test "that gets no answer records nothing", ctx do
      device = deleted_device!(ctx)
      group = sweep_group!(ctx)

      sweep!(ctx, group, %{"available" => false})
      assert sightings(ctx, device.uid) == []

      # The same sweep records the device once its address answers.
      sweep!(ctx, group, %{"available" => true})
      assert [%{seen_count: 1}] = sightings(ctx, device.uid)
    end

    test "records the deleted device its answering address would be seeded as", ctx do
      group = sweep_group!(ctx)
      sweep!(ctx, group, %{"available" => true})
      assert {:ok, [device]} = live_at(ctx)
      delete!(ctx, device)

      # The record no longer holds the address, but the seed uid is still the address's own.
      Repo.query!("UPDATE platform.ocsf_devices SET ip = NULL WHERE uid = $1", [device.uid])

      # Results from an unauthenticated reporter are quarantined and record nothing.
      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results(
                 [%{"available" => true, "host_ip" => ctx.ip}],
                 Ash.UUID.generate(),
                 actor: ctx.actor,
                 sweep_group_id: group.id,
                 config_version: "deleted-sightings"
               )

      assert sightings(ctx, device.uid) == []

      sweep!(ctx, group, %{"available" => true})

      assert [%{observer_kind: :sweep, seen_count: 1, address: address}] =
               sightings(ctx, device.uid)

      assert address == ctx.ip
      assert {:ok, []} = live_at(ctx)
    end
  end

  test "a discovery poll records its mapper job", ctx do
    job_id = Ash.UUID.generate()
    assert :ok = poll(ctx, job_id)
    assert {:ok, [device]} = live_at(ctx)
    delete!(ctx, device)

    assert :ok = poll(ctx, job_id)

    assert [sighting] = sightings(ctx, device.uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:mapper, job_id}

    assert {sighting.address, sighting.mac} ==
             {ctx.ip, String.replace(ctx.mac, ":", "")}
  end

  test "a discovery poll that reports only the device's address records its mapper job", ctx do
    device = deleted_device!(ctx)
    job_id = Ash.UUID.generate()

    assert :ok = poll(ctx, job_id, nil)

    assert {:ok, []} = live_at(ctx)
    assert [sighting] = sightings(ctx, device.uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:mapper, job_id}
    assert {sighting.address, sighting.mac} == {ctx.ip, nil}
  end

  test "a discovery batch records each job that polled the device, with its MAC", ctx do
    jobs = Enum.sort([Ash.UUID.generate(), Ash.UUID.generate()])
    # The second job reports only a locally administered MAC: no identity, but still its report.
    macs = [ctx.mac, mac(ctx.n, [0x02, 0x00, 0x0C])]
    assert :ok = poll(ctx, jobs, macs)
    assert {:ok, [device]} = live_at(ctx)
    delete!(ctx, device)

    # By its MACs, and by its address alone, which keeps the MAC each job reported.
    for {reported, count} <- [{macs, 1}, {nil, 2}] do
      assert :ok = poll(ctx, jobs, reported)

      observed =
        ctx
        |> sightings(device.uid)
        |> Enum.map(&{&1.observer_ref, &1.seen_count, &1.mac})
        |> Enum.sort()

      assert observed == Enum.zip_with(jobs, macs, &{&1, count, String.replace(&2, ":", "")})
    end
  end

  test "a discovery device report records its mapper job, not an integration", ctx do
    job_id = Ash.UUID.generate()

    report = %{
      "ip" => ctx.ip,
      "mac" => ctx.mac,
      "source" => "mapper",
      "agent_id" => "agent-poller-#{ctx.n}",
      "metadata" => %{
        "sync_service_id" => "agent-poller-#{ctx.n}",
        "mapper_job_id" => job_id,
        "identity_mac_kind" => "primary"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([report], actor: ctx.actor)
    assert {:ok, [device]} = live_at(ctx)
    delete!(ctx, device)

    SyncIngestor.ingest_updates([report], actor: ctx.actor)

    assert [sighting] = sightings(ctx, device.uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:mapper, job_id}
  end

  test "an integration sync records its source", ctx do
    source_id = Ash.UUID.generate()
    update = netbox_update(ctx, source_id)
    assert :ok = SyncIngestor.ingest_updates([update], actor: ctx.actor)
    assert {:ok, [device]} = live_at(ctx)
    delete!(ctx, device)

    SyncIngestor.ingest_updates([update], actor: ctx.actor)

    assert [sighting] = sightings(ctx, device.uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:sync, source_id}
    assert {sighting.address, sighting.hostname} == {ctx.ip, ctx.hostname}
    assert sighting.mac == String.replace(ctx.mac, ":", "")
  end

  test "an agent check-in records the agent", ctx do
    agent_id = "agent-sighted-#{ctx.n}"

    attrs = %{
      hostname: ctx.hostname,
      os: "linux",
      arch: "amd64",
      partition: "default",
      source_ip: ctx.ip,
      capabilities: []
    }

    assert {:ok, uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    {:ok, device} = Device.get_by_uid(uid, false, actor: ctx.actor)
    delete!(ctx, device)

    assert {:error, {:retained_tombstone, ^uid}} =
             AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)

    assert [sighting] = sightings(ctx, uid)
    assert {sighting.observer_kind, sighting.observer_ref} == {:agent, agent_id}
    assert {sighting.address, sighting.hostname} == {ctx.ip, ctx.hostname}
  end

  describe "a camera inventory" do
    setup do
      suffix = CameraLifecycleFixtures.unique()
      {:ok, assignment_id: CameraLifecycleFixtures.insert_plugin_assignment!(suffix)}
    end

    test "records the plugin assignment for a camera it knows", ctx do
      device = device!(ctx)

      source =
        CameraLifecycleFixtures.create_source!(device.uid, %{
          discovery_assignment_id: ctx.assignment_id
        })

      delete!(ctx, device)

      assert :ok = report_camera(ctx, device.uid, source.vendor_camera_id)
      assert :ok = report_camera(ctx, device.uid, source.vendor_camera_id)

      assert [sighting] = sightings(ctx, device.uid)
      assert {sighting.observer_kind, sighting.observer_ref} == {:camera, ctx.assignment_id}
      assert {sighting.seen_count, sighting.address} == {2, ctx.ip}
    end

    test "records nothing for a camera observed before the deletion", ctx do
      device = deleted_device!(ctx)
      before = DateTime.shift(DateTime.utc_now(), hour: -1)

      assert :ok = report_camera(ctx, device.uid, "cam-late-#{ctx.n}", observed_at: before)
      assert sightings(ctx, device.uid) == []

      assert :ok = report_camera(ctx, device.uid, "cam-late-#{ctx.n}")
      assert [%{observer_kind: :camera, seen_count: 1}] = sightings(ctx, device.uid)
    end

    test "records a camera it reports for the first time", ctx do
      device = deleted_device!(ctx)

      assert :ok = report_camera(ctx, device.uid, "cam-new-#{ctx.n}")

      assert [%{observer_kind: :camera, seen_count: 1}] = sightings(ctx, device.uid)
    end

    test "logs a stored camera it cannot read, and records the reported device", ctx do
      device = deleted_device!(ctx)
      missing = Ash.UUID.generate()

      sighting = %{
        device_uid: device.uid,
        observer_ref: ctx.assignment_id,
        address: ctx.ip,
        hostname: nil,
        mac: nil
      }

      log =
        capture_log(fn ->
          assert :ok =
                   DeletedDeviceReports.record({:observed_retired, missing}, sighting, ctx.actor)
        end)

      assert log =~
               "Could not record camera sightings of deleted devices: camera source #{missing}"

      assert [%{observer_kind: :camera}] = sightings(ctx, device.uid)
    end
  end

  describe "a report dated by its source" do
    test "records nothing for a time before the deletion, and records the same report undated",
         ctx do
      before = DateTime.utc_now() |> DateTime.shift(hour: -1) |> DateTime.to_iso8601()
      job_id = Ash.UUID.generate()
      source_id = Ash.UUID.generate()
      update = netbox_update(ctx, source_id)
      assert :ok = SyncIngestor.ingest_updates([update], actor: ctx.actor)
      assert {:ok, [device]} = live_at(ctx)
      delete!(ctx, device)
      group = sweep_group!(ctx)

      report_all = fn time ->
        sweep!(
          ctx,
          group,
          Map.reject(%{"available" => true, "last_sweep_time" => time}, &is_nil(elem(&1, 1)))
        )

        assert :ok = poll(ctx, job_id, nil, time)
        SyncIngestor.ingest_updates([Map.put(update, "timestamp", time)], actor: ctx.actor)
      end

      report_all.(before)
      assert sightings(ctx, device.uid) == []

      report_all.(nil)

      assert ctx
             |> sightings(device.uid)
             |> Enum.map(&{&1.observer_kind, &1.observer_ref})
             |> Enum.sort() ==
               Enum.sort([{:mapper, job_id}, {:sweep, group.id}, {:sync, source_id}])
    end

    test "an older report counts but keeps the newer evidence and its acknowledgement", ctx do
      device = deleted_device!(ctx)
      {:ok, %{deleted_at: deleted_at}} = Device.get_by_uid(device.uid, true, actor: ctx.actor)
      ref = Ash.UUID.generate()

      report = fn hostname, observed_at ->
        %{
          device_uid: device.uid,
          observer_ref: ref,
          address: ctx.ip,
          hostname: hostname,
          observed_at: observed_at
        }
      end

      assert :ok = DeletedDeviceSightings.record(:sweep, [report.("new01.example.com", nil)])
      assert [sighting] = sightings(ctx, device.uid)
      assert {:ok, _} = DeletedDeviceSighting.acknowledge(sighting, actor: ctx.actor)

      assert :ok =
               DeletedDeviceSightings.record(:sweep, [report.("old01.example.com", deleted_at)])

      assert [kept] = sightings(ctx, device.uid)
      assert {kept.hostname, kept.acknowledged, kept.seen_count} == {"new01.example.com", true, 2}
      assert kept.last_seen_at == sighting.last_seen_at
      assert DateTime.before?(kept.first_seen_at, sighting.first_seen_at)
    end

    test "one call merges a device's reports in the order they were observed", ctx do
      device = deleted_device!(ctx)
      {:ok, %{deleted_at: deleted_at}} = Device.get_by_uid(device.uid, true, actor: ctx.actor)
      ref = Ash.UUID.generate()

      assert :ok =
               DeletedDeviceSightings.record(:mapper, [
                 %{device_uid: device.uid, observer_ref: ref, hostname: "new01.example.com"},
                 %{
                   device_uid: device.uid,
                   observer_ref: ref,
                   hostname: "old01.example.com",
                   observed_at: deleted_at
                 }
               ])

      assert [%{hostname: "new01.example.com", seen_count: 1}] = sightings(ctx, device.uid)
    end

    test "a hostname reported in a delivery older than the row replaces an older hostname", ctx do
      device = deleted_an_hour_ago!(ctx)
      ref = Ash.UUID.generate()

      record = fn fields ->
        DeletedDeviceSightings.record(:mapper, [report(device, ref, fields)])
      end

      assert :ok = record.(hostname: "host01.example.com", observed_at: ago(minute: -50))
      assert [sighting] = sightings(ctx, device.uid)
      assert {:ok, _} = DeletedDeviceSighting.acknowledge(sighting, actor: ctx.actor)

      # The interface report of a discovery run arrives before its device report.
      interface_at = ago(minute: -30)
      assert :ok = record.(observed_at: interface_at)
      assert [%{hostname: "host01.example.com", acknowledged: true}] = sightings(ctx, device.uid)

      assert :ok = record.(hostname: "host02.example.com", observed_at: ago(minute: -31))

      assert [returned] = sightings(ctx, device.uid)

      assert {returned.hostname, returned.acknowledged, returned.seen_count} ==
               {"host02.example.com", false, 3}

      assert DateTime.compare(returned.last_seen_at, interface_at) == :eq
    end

    test "each reported field keeps the newest value reported for it", ctx do
      device = deleted_an_hour_ago!(ctx)
      ref = Ash.UUID.generate()

      record = fn fields ->
        DeletedDeviceSightings.record(:mapper, [report(device, ref, fields)])
      end

      assert :ok =
               record.(
                 hostname: "host01.example.com",
                 mac: "00:00:5E:00:01:01",
                 observed_at: ago(minute: -50)
               )

      assert :ok = record.(mac: "00:00:5E:00:01:03", observed_at: ago(minute: -20))
      assert [%{hostname: "host01.example.com", mac: "00005E000103"}] = sightings(ctx, device.uid)

      # Older than the MAC, newer than the hostname.
      assert :ok =
               record.(
                 hostname: "host02.example.com",
                 mac: "00:00:5E:00:01:02",
                 observed_at: ago(minute: -40)
               )

      assert [updated] = sightings(ctx, device.uid)

      assert {updated.hostname, updated.mac, updated.address, updated.seen_count} ==
               {"host02.example.com", "00005E000103", ctx.ip, 3}
    end

    test "one call keeps each field with the time of the report that carried it", ctx do
      device = deleted_an_hour_ago!(ctx)
      ref = Ash.UUID.generate()
      interface_at = ago(minute: -30)

      assert :ok =
               DeletedDeviceSightings.record(:mapper, [
                 report(device, ref,
                   hostname: "host01.example.com",
                   observed_at: ago(minute: -31)
                 ),
                 report(device, ref, observed_at: interface_at)
               ])

      # Older than the row, newer than its hostname.
      assert :ok =
               DeletedDeviceSightings.record(:mapper, [
                 report(device, ref,
                   hostname: "host02.example.com",
                   observed_at: ago(minute: -31, second: 30)
                 )
               ])

      assert [sighting] = sightings(ctx, device.uid)
      assert {sighting.hostname, sighting.seen_count} == {"host02.example.com", 2}
      assert DateTime.compare(sighting.last_seen_at, interface_at) == :eq
    end
  end

  test "restoring devices removes their rows", ctx do
    first = deleted_device!(ctx)
    second = deleted_device!(%{ctx | ip: TestSupport.unique_device_ip()})
    other = deleted_device!(%{ctx | ip: TestSupport.unique_device_ip()})
    for device <- [first, second, other], do: record!(device, "group-1")

    assert %Ash.BulkResult{status: :success} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid in ^[first.uid, second.uid])
             |> Ash.bulk_update(:restore, %{allow_retained: true},
               actor: ctx.actor,
               strategy: [:atomic, :stream],
               return_errors?: true
             )

    assert sightings(ctx, first.uid) == []
    assert sightings(ctx, second.uid) == []
    assert [_kept] = sightings(ctx, other.uid)
  end

  test "the retention purge keeps the rows, and a later sweep adds to them", ctx do
    device = deleted_device!(ctx)
    group = sweep_group!(ctx)
    sweep!(ctx, group, %{"available" => true})

    assert {%{errors: 0}, 1} =
             DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [
               %{uid: device.uid}
             ])

    assert [%{seen_count: 1}] = sightings(ctx, device.uid)
    sweep!(ctx, group, %{"available" => true})
    assert [%{seen_count: 2}] = sightings(ctx, device.uid)
  end

  test "only a device an operator deleted gets a row", ctx do
    live = device!(ctx)

    others =
      for reason <- ["merged", "source_retired", "seed_released", "stale_ephemeral"] do
        deleted_device!(%{ctx | ip: TestSupport.unique_device_ip()}, reason)
      end

    for device <- [live | others] do
      record!(device, "group-1")
      assert sightings(ctx, device.uid) == []
    end
  end

  describe "a sighting that cannot be recorded" do
    # PostgreSQL text cannot hold a zero byte, so the insert itself fails.
    @unstorable <<0>>

    test "does not fail the ingest that found the device", ctx do
      assert :ok = poll(ctx, Ash.UUID.generate())
      assert {:ok, [device]} = live_at(ctx)
      delete!(ctx, device)

      log =
        capture_log(fn ->
          assert :ok = poll(ctx, "job" <> @unstorable <> "1")
        end)

      assert log =~ "Could not record mapper sightings of deleted devices"
      assert sightings(ctx, device.uid) == []
    end

    test "leaves a surrounding transaction usable", ctx do
      device = deleted_device!(ctx)

      capture_log(fn ->
        assert {:ok, [_row]} =
                 Repo.transaction(fn ->
                   assert :ok = record!(device, "group" <> @unstorable)
                   assert :ok = record!(device, "group-1")
                   sightings(ctx, device.uid)
                 end)
      end)
    end
  end

  defp record!(device, ref) do
    DeletedDeviceSightings.record(:sweep, [
      %{device_uid: device.uid, observer_ref: ref, address: device.ip}
    ])
  end

  defp sightings(ctx, device_uid) do
    DeletedDeviceSighting
    |> Ash.Query.filter(device_uid == ^device_uid)
    |> Ash.read!(actor: ctx.actor)
  end

  defp device!(ctx) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      %{uid: "sr:" <> Ash.UUID.generate(), ip: ctx.ip, hostname: ctx.hostname},
      actor: ctx.actor
    )
    |> Ash.create!()
  end

  defp deleted_device!(ctx, reason \\ "ui_delete") do
    device = device!(ctx)
    delete!(ctx, device, reason)
    device
  end

  defp deleted_an_hour_ago!(ctx) do
    device = deleted_device!(ctx)

    Repo.query!(
      "UPDATE platform.ocsf_devices SET deleted_at = deleted_at - interval '1 hour' WHERE uid = $1",
      [device.uid]
    )

    device
  end

  defp ago(shift), do: DateTime.shift(DateTime.utc_now(), shift)

  defp report(device, ref, fields) do
    Map.merge(%{device_uid: device.uid, observer_ref: ref, address: device.ip}, Map.new(fields))
  end

  defp delete!(ctx, device, reason \\ "ui_delete") do
    assert {:ok, _} = Device.soft_delete(device, reason, "operator-1", actor: ctx.actor)
  end

  defp live_at(ctx) do
    Device |> Ash.Query.for_read(:by_ip, %{ip: ctx.ip}) |> Ash.read(actor: ctx.actor)
  end

  defp sweep_group!(ctx) do
    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Deleted sightings #{ctx.n}",
        partition: "default",
        agent_ids: [],
        static_targets: [ctx.ip]
      },
      actor: ctx.actor
    )
    |> Ash.create!()
  end

  defp sweep!(ctx, group, result) do
    agent_id = "agent-sweeper-#{ctx.n}"

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [Map.put(result, "host_ip", ctx.ip)],
               Ash.UUID.generate(),
               actor: ctx.actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "deleted-sightings"
             )
  end

  defp poll(ctx, job_id), do: poll(ctx, job_id, ctx.mac)

  # One interface per job in `job_ids`, all of one device. `mac` is every job's MAC, or a list
  # with one per job. `timestamp` is when the mapper polled, now by default.
  defp poll(ctx, job_ids, mac, timestamp \\ nil) do
    job_ids = List.wrap(job_ids)
    macs = if is_list(mac), do: mac, else: List.duplicate(mac, length(job_ids))

    interfaces =
      for {{job_id, mac}, index} <- job_ids |> Enum.zip(macs) |> Enum.with_index(1) do
        %{
          "device_id" => "default:#{ctx.ip}",
          "partition" => "default",
          "device_ip" => ctx.ip,
          "if_index" => index,
          "if_name" => "eth#{index}",
          "if_phys_address" => mac,
          "timestamp" => timestamp || DateTime.to_iso8601(DateTime.utc_now()),
          "metadata" => %{"mapper_job_id" => job_id}
        }
      end

    MapperResultsIngestor.ingest_interfaces(Jason.encode!(interfaces), %{})
  end

  defp netbox_update(ctx, source_id) do
    %{
      "ip" => ctx.ip,
      "mac" => ctx.mac,
      "hostname" => ctx.hostname,
      "source" => "netbox",
      "metadata" => %{"netbox_device_id" => "sighted-#{ctx.n}"},
      "sync_meta" => %{"sync_service_id" => source_id}
    }
  end

  defp report_camera(ctx, device_uid, camera_id, opts \\ []) do
    details = %{
      "camera_descriptors" => [
        %{
          "device_uid" => device_uid,
          "vendor" => "synthetic-nvr",
          "camera_id" => camera_id,
          "name" => "Gate camera",
          "ip" => ctx.ip
        }
      ]
    }

    InventoryIngestor.ingest(
      %{"status" => "OK", "details" => Jason.encode!(details)},
      %{
        agent_id: "agent-camera-#{ctx.n}",
        plugin_provenance: %{"assignment_id" => ctx.assignment_id}
      },
      Keyword.merge(
        [actor: ctx.actor, resolve_device_uid: fn _descriptor, _status, _actor -> {:ok, nil} end],
        opts
      )
    )
  end

  # A globally unique address: a locally administered one does not identify a device.
  defp mac(n, oui \\ [0x00, 0x00, 0x5E]) do
    <<a, b, c>> = <<rem(n, 16_777_216)::24>>

    Enum.map_join(oui ++ [a, b, c], ":", fn octet ->
      octet |> Integer.to_string(16) |> String.pad_leading(2, "0")
    end)
  end
end
