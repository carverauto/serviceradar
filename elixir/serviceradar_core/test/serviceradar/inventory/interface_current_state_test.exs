defmodule ServiceRadar.Inventory.InterfaceCurrentStateTest do
  @moduledoc """
  Current-state persistence: one row per `(device_id, interface_uid)`, and the
  SNMP targeting count is a DEVICE count (GitHub #4021).
  """

  use ServiceRadar.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.RekeyDiscoveredInterfacesCurrentState
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.HostInterfaceObservation

  require Ash.Query

  @migration_path Path.expand(
                    "../../../priv/repo/migrations/20260825030000_rekey_discovered_interfaces_current_state.exs",
                    __DIR__
                  )
  @external_resource @migration_path
  Code.require_file(@migration_path)

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:interface_current_state_test)}
  end

  test "a second observation of the same interface upserts, it does not append", %{actor: actor} do
    {:ok, device} = create_device(actor)
    uid = "name:eth0"
    t1 = ~U[2026-08-25 00:00:00Z]
    t2 = ~U[2026-08-25 00:05:00Z]

    assert :ok = upsert_interface(device.uid, uid, t1, "192.168.1.1", actor)
    assert :ok = upsert_interface(device.uid, uid, t2, "192.168.1.1", actor)

    rows = interfaces_for(device.uid, actor)
    assert [%Interface{interface_uid: ^uid, timestamp: ^t2}] = rows
  end

  test "collapse keeps mapper if_index when a later sparse sync row would win" do
    suffix = System.unique_integer([:positive])
    src = "collapse_src_#{suffix}"
    dest = "collapse_dest_#{suffix}"
    device_id = "sr:collapse-#{suffix}"
    uid = "name:eth0"
    t1 = ~U[2026-08-25 00:00:00Z]
    t2 = ~U[2026-08-25 00:05:00Z]

    Repo.query!("""
    CREATE TEMP TABLE #{src} (
      device_id text NOT NULL,
      interface_uid text NOT NULL,
      timestamp timestamptz NOT NULL,
      created_at timestamptz,
      if_index integer,
      if_speed bigint,
      speed_bps bigint,
      if_admin_status integer,
      if_oper_status integer,
      if_type integer,
      mtu integer,
      duplex text,
      available_metrics jsonb[]
    )
    """)

    Repo.query!(
      """
      INSERT INTO #{src} (
        device_id, interface_uid, timestamp, created_at,
        if_index, if_speed, speed_bps, if_admin_status, if_oper_status,
        if_type, mtu, duplex, available_metrics
      ) VALUES
        ($1, $2, $3, $3, 17, 1000000000, 1000000000, 1, 1, 6, 1500, 'full',
         ARRAY['{"name":"ifInOctets"}'::jsonb]),
        ($1, $2, $4, $4, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
      """,
      [device_id, uid, t1, t2]
    )

    Repo.query!("""
    CREATE TEMP TABLE #{dest} AS
    SELECT DISTINCT ON (device_id, interface_uid) *
    FROM #{src}
    ORDER BY device_id, interface_uid, timestamp DESC, created_at DESC NULLS LAST
    """)

    %{rows: [[nil]]} =
      Repo.query!("SELECT if_index FROM #{dest} WHERE device_id = $1", [device_id])

    Repo.query!(RekeyDiscoveredInterfacesCurrentState.coalesce_mapper_columns_sql(src, dest))

    %{rows: [[if_index, if_speed, duplex, available_metrics]]} =
      Repo.query!(
        "SELECT if_index, if_speed, duplex, available_metrics FROM #{dest} WHERE device_id = $1",
        [device_id]
      )

    assert if_index == 17
    assert if_speed == 1_000_000_000
    assert duplex == "full"
    assert available_metrics == [%{"name" => "ifInOctets"}]
  end

  test "a device with several matching interfaces counts once as an SNMP target", %{actor: actor} do
    {:ok, device} = create_device(actor)

    assert :ok = upsert_interface(device.uid, "name:eth0", DateTime.utc_now(), "10.0.0.1", actor)
    assert :ok = upsert_interface(device.uid, "name:eth1", DateTime.utc_now(), "10.0.0.2", actor)
    assert :ok = upsert_interface(device.uid, "name:eth2", DateTime.utc_now(), "10.0.0.3", actor)

    interface_count =
      Interface
      |> Ash.Query.filter(device_id == ^device.uid)
      |> Ash.count!(actor: actor)

    target_count =
      Interface
      |> Ash.Query.filter(device_id == ^device.uid)
      |> Ash.Query.distinct(:device_id)
      |> Ash.count!(actor: actor)

    assert interface_count == 3
    assert target_count == 1
  end

  test "mapper observations record oper status transitions in UTC and ignore older observations",
       %{actor: actor} do
    {:ok, device} = create_device(actor)
    uid = "name:eth0"
    t1 = ~U[2026-12-24 09:00:00Z]
    t2 = ~U[2026-12-24 09:05:00Z]
    stale = ~U[2026-12-24 09:02:00Z]
    later_stale = ~U[2026-12-24 09:03:00Z]
    t3 = ~U[2026-12-24 09:10:00Z]

    Repo.query!("SET LOCAL TIME ZONE 'Pacific/Auckland'")

    assert :ok = observe_mapper(device.uid, uid, t1, 1, actor)
    assert_transition(device.uid, actor, status: 1, prev: nil, changed_at: t1, last_up_at: t1)

    assert :ok = observe_mapper(device.uid, uid, t2, 2, actor)
    assert_transition(device.uid, actor, status: 2, prev: 1, changed_at: t2, last_up_at: t1)

    assert :ok = observe_mapper(device.uid, uid, stale, 1, actor)

    assert_transition(device.uid, actor,
      status: 2,
      prev: 1,
      changed_at: t2,
      last_up_at: t1,
      timestamp: t2
    )

    assert :ok = observe_mapper(device.uid, uid, later_stale, 3, actor)

    assert_transition(device.uid, actor,
      status: 2,
      prev: 1,
      changed_at: t2,
      last_up_at: t1,
      timestamp: t2
    )

    assert :ok = observe_mapper(device.uid, uid, t3, nil, actor)
    assert_transition(device.uid, actor, status: 2, prev: 1, changed_at: t2, last_up_at: t1)

    assert :ok = observe_mapper(device.uid, uid, t3, 1, actor)
    assert_transition(device.uid, actor, status: 1, prev: 2, changed_at: t3, last_up_at: t3)
  end

  describe "Sysmon interface observations" do
    setup do
      HostInterfaceObservation.prepare()
    end

    test "the first Sysmon observation schedules the reporting device and repeated samples do no work",
         ctx do
      assert {:ok, %{result: 1}} = HostInterfaceObservation.observe(ctx, 0)

      assert [%{if_name: "eth0", if_index: 7, interface_kind: "physical"}] =
               interfaces(ctx.device)

      assert [job] = HostInterfaceObservation.pending(ctx.device)
      # An executing job is outside the worker's coalescing set. A new enqueue
      # would now be visible, even if Oban normally combines it with the first.
      mark_executing(job)
      assert {:ok, %{result: 0}} = HostInterfaceObservation.observe(ctx, 0)
      assert {:ok, %{result: 0}} = HostInterfaceObservation.observe(ctx, 1)

      assert {:ok, %{result: 0}} =
               HostInterfaceObservation.observe(ctx, -1, %{"oper_state" => "down"})

      assert [] = HostInterfaceObservation.pending(ctx.device)
      assert [%{if_oper_status: 1}] = interfaces(ctx.device)

      assert {:ok, %{result: 1}} =
               HostInterfaceObservation.observe(ctx, 2, %{"oper_state" => "down"})

      assert [_] = HostInterfaceObservation.pending(ctx.device)
      assert [%{if_oper_status: 2}] = interfaces(ctx.device)
    end

    test "an agent that changed devices schedules the live owner only", ctx do
      live = HostInterfaceObservation.insert_device()

      Repo.query!("UPDATE platform.ocsf_agents SET device_uid = $1 WHERE uid = $2", [
        live,
        ctx.agent
      ])

      assert {:ok, %{result: 1}} = HostInterfaceObservation.observe(ctx, 0)
      assert [] = HostInterfaceObservation.pending(ctx.device)
      assert [] = interfaces(ctx.device)
      assert [_] = HostInterfaceObservation.pending(live)
      assert [%{if_index: 7}] = interfaces(live)
    end

    test "a replacement NIC updates the host MAC and schedules the changed interface", ctx do
      assert {:ok, %{result: 1}} = HostInterfaceObservation.observe(ctx, 0)
      assert [job] = HostInterfaceObservation.pending(ctx.device)
      mark_executing(job)
      mac = "02:00:00:00:00:72"

      assert {:ok, %{result: 1}} =
               HostInterfaceObservation.observe(ctx, 1, %{"interface_mac" => mac})

      assert [%{if_phys_address: ^mac}] = interfaces(ctx.device)
      assert [_] = HostInterfaceObservation.pending(ctx.device)
    end

    test "host observations cannot replace a mapper-owned MAC", ctx do
      assert {:ok, %{result: 1}} = HostInterfaceObservation.observe(ctx, 0)
      assert [job] = HostInterfaceObservation.pending(ctx.device)
      mark_executing(job)

      assert {1, _} =
               Repo.update_all(from(i in Interface, where: i.device_id == ^ctx.device),
                 set: [metadata: %{"source" => "mapper"}]
               )

      assert {:ok, %{result: 0}} =
               HostInterfaceObservation.observe(ctx, 1, %{"interface_mac" => "02:00:00:00:00:72"})

      assert [%{if_phys_address: "02:00:00:00:00:71"}] = interfaces(ctx.device)
      assert [] = HostInterfaceObservation.pending(ctx.device)
    end

    test "virtual host status updates preserve a mapper-owned MAC", %{actor: actor} = ctx do
      mac = "02:00:00:00:00:73"
      seen = DateTime.from_unix!(ctx.time)

      record =
        Map.merge(
          %{
            timestamp: seen,
            created_at: seen,
            device_id: ctx.device,
            interface_uid: "ifindex:7",
            device_ip: "192.0.2.44",
            if_index: 7,
            if_name: "tap100i0",
            interface_kind: "virtual",
            if_oper_status: 1,
            if_phys_address: mac,
            metadata: %{"source" => "mapper"}
          },
          Interface.initial_oper_status_timestamps(1, seen)
        )

      assert %Ash.BulkResult{status: :success} =
               Ash.bulk_create([record], Interface, :observe_mapper,
                 actor: actor,
                 return_errors?: true
               )

      assert {:ok, %{result: 1}} =
               HostInterfaceObservation.observe(ctx, 1, %{
                 "interface" => "tap100i0",
                 "interface_kind" => "virtual",
                 "oper_state" => "down",
                 "interface_mac" => nil
               })

      assert [%{if_oper_status: 2, if_phys_address: ^mac, metadata: %{"source" => "mapper"}}] =
               interfaces(ctx.device)

      assert [_] = HostInterfaceObservation.pending(ctx.device)
    end

    test "the projection waits for the outer transaction and is discarded on rollback", ctx do
      result =
        NotificationQueue.with_queue(fn ->
          Repo.transaction(fn ->
            assert {:ok, %{result: 1}} = HostInterfaceObservation.observe(ctx, 0)
            assert [_] = interfaces(ctx.device)
            assert [] = HostInterfaceObservation.pending(ctx.device)
            Repo.rollback(:abandon)
          end)
        end)

      assert {:error, :abandon} = result
      assert [] = interfaces(ctx.device)
      assert [] = HostInterfaceObservation.pending(ctx.device)
    end
  end

  defp interfaces(device), do: Repo.all(from(i in Interface, where: i.device_id == ^device))

  defp mark_executing(job) do
    assert {1, _} =
             Repo.update_all(
               from(j in Oban.Job, where: j.id == ^job.id),
               [set: [state: "executing"]],
               prefix: "platform"
             )
  end

  defp observe_mapper(device_id, interface_uid, timestamp, status, actor) do
    record =
      Map.merge(
        %{
          timestamp: timestamp,
          device_id: device_id,
          interface_uid: interface_uid,
          device_ip: "192.0.2.10",
          if_name: interface_uid,
          if_oper_status: status,
          created_at: timestamp
        },
        Interface.initial_oper_status_timestamps(status, timestamp)
      )

    case Ash.bulk_create([record], Interface, :observe_mapper,
           actor: actor,
           return_errors?: true
         ) do
      %Ash.BulkResult{status: :success} -> :ok
      other -> {:error, other}
    end
  end

  defp assert_transition(device_id, actor, expected) do
    [row] = interfaces_for(device_id, actor)

    assert row.if_oper_status == expected[:status]
    assert row.prev_if_oper_status == expected[:prev]
    assert DateTime.compare(row.oper_status_changed_at, expected[:changed_at]) == :eq
    assert DateTime.compare(row.last_up_at, expected[:last_up_at]) == :eq

    if expected[:timestamp] do
      assert DateTime.compare(row.timestamp, expected[:timestamp]) == :eq
    end
  end

  defp create_device(actor) do
    Device
    |> Ash.Changeset.for_create(:create, %{
      uid: "sr:" <> Ecto.UUID.generate(),
      hostname: "iface-current-state",
      ip: unique_ip()
    })
    |> Ash.create(actor: actor)
  end

  defp upsert_interface(device_id, interface_uid, timestamp, ip, actor) do
    record = %{
      timestamp: timestamp,
      device_id: device_id,
      interface_uid: interface_uid,
      device_ip: ip,
      if_name: interface_uid,
      ip_addresses: [ip],
      created_at: timestamp
    }

    result =
      Ash.bulk_create([record], Interface, :create,
        actor: actor,
        upsert?: true,
        upsert_identity: :unique_interface,
        upsert_fields: [:timestamp, :device_ip, :if_name, :ip_addresses]
      )

    case result do
      %Ash.BulkResult{status: :success} -> :ok
      other -> {:error, other}
    end
  end

  defp interfaces_for(device_id, actor) do
    Interface
    |> Ash.Query.filter(device_id == ^device_id)
    |> Ash.Query.sort(interface_uid: :asc)
    |> Ash.read!(actor: actor)
  end

  defp unique_ip do
    n = System.unique_integer([:positive])
    "100.82.#{rem(n, 200) + 1}.#{rem(div(n, 200), 200) + 1}"
  end
end
