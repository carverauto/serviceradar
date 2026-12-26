defmodule ServiceRadar.Inventory.Remediation.AgentLinksTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.AgentLinkRepairWorker
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Remediation.AgentLinks
  alias ServiceRadar.Inventory.Remediation.Manifest
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag :tmp_dir

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, actor: SystemActor.system(:agent_links_restore_test)}
  end

  test "an unpurged tombstone keeps its recorded address when another live device holds the agent IP",
       %{
         actor: actor,
         tmp_dir: tmp_dir
       } do
    seed = System.unique_integer([:positive])
    host = "sr-agent-#{seed}.example.com"
    agent_ip = TestSupport.unique_device_ip()
    recorded_ip = TestSupport.unique_device_ip()
    holder = create_device("sr:agent-links-holder-#{seed}", host <> ".holder", agent_ip, actor)
    tombstone = create_device("sr:agent-links-tomb-#{seed}", host, recorded_ip, actor)

    assert {:ok, _} =
             Device.soft_delete(tombstone, "stale", "system:agent_links_test", actor: actor)

    agent_uid = "sr:agent-links-#{seed}"

    Repo.query!(
      "UPDATE platform.ocsf_devices SET hostname = $1, ip = $2, identity_purged_at = NULL, agent_id = $4 WHERE uid = $3",
      [host, recorded_ip, tombstone.uid, agent_uid]
    )

    agent = register_agent(agent_uid, host, agent_ip, nil, actor)
    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.restore == 1
    assert {:ok, restored} = Device.get_by_uid(tombstone.uid, false, actor: actor)
    assert restored.deleted_at == nil
    assert restored.ip == recorded_ip
    assert {:ok, kept} = Device.get_by_uid(holder.uid, false, actor: actor)
    assert kept.deleted_at == nil
    assert kept.ip == agent_ip
  end

  test "an agent on a device an operator deleted stays there", %{actor: actor, tmp_dir: tmp_dir} do
    seed = System.unique_integer([:positive])
    host = "sr-agent-deleted-#{seed}.example.com"
    ip = TestSupport.unique_device_ip()
    device = create_device("sr:agent-links-deleted-#{seed}", host, ip, actor)
    agent = register_agent("sr:agent-deleted-#{seed}", host, ip, device.uid, actor)
    assert {:ok, _} = Device.soft_delete(device, "ui_delete", "operator-1", actor: actor)

    report = execute(agent, tmp_dir, actor)

    assert {report.skipped, report.restore, report.create} == {1, 0, 0}
    assert {:ok, %Agent{device_uid: device_uid}} = Ash.get(Agent, agent.uid, actor: actor)
    assert device_uid == device.uid

    assert %{rows: [[1, 1]]} =
             Repo.query!(
               "SELECT count(*), count(deleted_at) FROM platform.ocsf_devices WHERE hostname = $1",
               [host]
             )
  end

  test "a purge between planning and restore refills the scrubbed identity", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    # Active addresses are unique per partition: only a same-partition holder keeps it.
    for {holder_partition, takes_ip?} <- [
          {"default", false},
          {"isolation", true}
        ] do
      purge_between_plan_and_restore(actor, tmp_dir, holder_partition, takes_ip?)
    end
  end

  test "a created agent device takes its address unless a same-partition device holds it", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    for {holder_partition, takes_ip?} <- [
          {"default", false},
          {"isolation", true}
        ] do
      seed = System.unique_integer([:positive])
      host = "sr-agent-created-#{seed}.example.com"
      agent_ip = TestSupport.unique_device_ip()

      holder =
        create_device(
          "sr:agent-links-created-holder-#{seed}",
          "holder-#{seed}.example.net",
          agent_ip,
          actor,
          partition: holder_partition
        )

      agent = register_agent("sr:agent-created-#{seed}", host, agent_ip, nil, actor)
      report = execute(agent, tmp_dir, actor)

      assert report.errors == 0
      assert {:ok, %Agent{device_uid: device_uid}} = Ash.get(Agent, agent.uid, actor: actor)
      assert device_uid != holder.uid
      assert {:ok, created} = Device.get_by_uid(device_uid, false, actor: actor)
      assert created.partition == "default"
      assert created.ip == if(takes_ip?, do: agent_ip)
      assert {:ok, kept} = Device.get_by_uid(holder.uid, false, actor: actor)
      assert kept.deleted_at == nil
      assert kept.ip == agent_ip
    end
  end

  defp purge_between_plan_and_restore(actor, tmp_dir, holder_partition, takes_ip?) do
    seed = System.unique_integer([:positive])
    host = "sr-agent-purged-#{seed}.example.com"
    agent_ip = TestSupport.unique_device_ip()
    recorded_ip = TestSupport.unique_device_ip()
    successor_uid = "sr:agent-links-successor-#{seed}"

    holder =
      create_device("sr:agent-links-purged-holder-#{seed}", host <> ".holder", agent_ip, actor,
        partition: holder_partition
      )

    tombstone = create_device("sr:agent-links-purged-#{seed}", host, recorded_ip, actor)

    assert {:ok, _} =
             Device.soft_delete(tombstone, "stale", "system:agent_links_test", actor: actor)

    agent_uid = "sr:agent-purged-#{seed}"

    Repo.query!(
      """
      UPDATE platform.ocsf_devices
      SET hostname = $1, ip = $2, identity_purged_at = NULL, agent_id = $5,
          metadata = jsonb_build_object('_seed_successor', $4::text),
          attribute_provenance = '{"name": {"source": "hypervisor_enrichment", "strength": 5}}'::jsonb
      WHERE uid = $3
      """,
      [host, recorded_ip, tombstone.uid, successor_uid, agent_uid]
    )

    agent = register_agent(agent_uid, host, agent_ip, nil, actor)
    parent = self()
    flag = :agent_links_purge_during_execute
    Process.delete(flag)
    handler = {__MODULE__, :purge_during_restore, make_ref()}
    event = Repo.config() |> Keyword.fetch!(:telemetry_prefix) |> Kernel.++([:query])

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, {flag, agent_uid, uid, parent} ->
          if self() == parent and Process.get(flag) != true and
               param_equals?(metadata[:params], agent_uid) do
            Process.put(flag, true)
            DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])

            assert [[purged_at]] =
                     Repo.query!(
                       "SELECT identity_purged_at FROM platform.ocsf_devices WHERE uid = $1",
                       [uid]
                     ).rows

            assert purged_at
            send(parent, :purged_before_restore)
          end
        end,
        {flag, agent_uid, tombstone.uid, parent}
      )

    try do
      Repo.query!("SELECT $1::text", [host <> ".unrelated"])
      refute_received :purged_before_restore
      report = execute(agent, tmp_dir, actor)
      assert_receive :purged_before_restore
      assert report.errors == 0
      assert {:ok, restored} = Device.get_by_uid(tombstone.uid, false, actor: actor)
      assert restored.deleted_at == nil
      assert restored.hostname == host
      assert restored.ip == if(takes_ip?, do: agent_ip)
      assert restored.metadata["_seed_successor"] == successor_uid
      assert restored.metadata["created_by"] == "dire_remediation"
      assert restored.name == host

      assert restored.attribute_provenance == %{
               "name" => %{"source" => "agent", "strength" => 0}
             }

      sys_name = "sw-sysname-#{System.unique_integer([:positive])}.example.com"

      assert :ok =
               SyncIngestor.ingest_updates(
                 [
                   %{
                     "device_id" => tombstone.uid,
                     "ip" => restored.ip || TestSupport.unique_device_ip(),
                     "partition" => "default",
                     "source" => "mapper",
                     "hostname" => sys_name,
                     "metadata" => %{}
                   }
                 ],
                 actor: actor
               )

      assert {:ok, renamed} = Device.get_by_uid(tombstone.uid, false, actor: actor)
      assert renamed.name == sys_name
      assert renamed.hostname == sys_name
      assert {:ok, %Agent{device_uid: device_uid}} = Ash.get(Agent, agent.uid, actor: actor)
      assert device_uid == tombstone.uid
      assert {:ok, kept} = Device.get_by_uid(holder.uid, false, actor: actor)
      assert kept.deleted_at == nil
      assert kept.ip == agent_ip
    after
      :telemetry.detach(handler)
      Process.delete(flag)
    end
  end

  test "relocates an agent whose current device matches only by hostname", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    host = "sr-agent-hostname-only-#{seed}.example.com"
    ip = TestSupport.unique_device_ip()
    device = create_device("sr:agent-links-hostname-only-#{seed}", host, ip, actor)
    agent = register_agent("sr:agent-hostname-only-#{seed}", host, ip, device.uid, actor)

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 0
    assert report.create == 1
    assert {:ok, %Agent{device_uid: new_uid}} = Ash.get(Agent, agent.uid, actor: actor)
    assert new_uid != device.uid
    assert {:ok, %Device{agent_id: nil}} = Device.get_by_uid(device.uid, false, actor: actor)
    assert {:ok, %Device{agent_id: owner}} = Device.get_by_uid(new_uid, false, actor: actor)
    assert owner == agent.uid

    second = execute(Ash.get!(Agent, agent.uid, actor: actor), tmp_dir, actor)
    assert second.keep == 1
    assert second.create == 0
    assert second.identifier_moves == 0
    assert second.identifier_archives == 0
    assert second.identifier_registrations == 0
  end

  test "does not restore a tombstone matched only by hostname", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    host = "sr-agent-tomb-hostname-#{seed}.example.com"
    ip = TestSupport.unique_device_ip()
    tombstone = create_device("sr:agent-links-tomb-hostname-#{seed}", host, ip, actor)

    assert {:ok, _} =
             Device.soft_delete(tombstone, "stale", "system:agent_links_test", actor: actor)

    Repo.query!(
      "UPDATE platform.ocsf_devices SET hostname = $1, ip = $2, identity_purged_at = NULL, agent_id = NULL WHERE uid = $3",
      [host, ip, tombstone.uid]
    )

    agent = register_agent("sr:agent-tomb-hostname-#{seed}", host, ip, nil, actor)
    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.restore == 0
    assert report.create == 1

    assert {:ok, %Device{deleted_at: %DateTime{}}} =
             Device.get_by_uid(tombstone.uid, true, actor: actor)

    assert {:ok, %Agent{device_uid: new_uid}} = Ash.get(Agent, agent.uid, actor: actor)
    assert new_uid != tombstone.uid
  end

  test "skips other-agent and ambiguous carriers when keeping or relocating", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    host = "sr-agent-ambig-#{seed}.example.com"
    agent_uid = "sr:agent-ambig-#{seed}"
    other_uid = "sr:agent-other-#{seed}"

    other_device =
      create_device("sr:agent-links-other-#{seed}", host, TestSupport.unique_device_ip(), actor)

    ambig_device =
      create_device(
        "sr:agent-links-ambig-#{seed}",
        "other-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      other_uid,
      other_device.uid
    ])

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      ambig_device.uid
    ])

    seed_agent_id(actor, other_device.uid, other_uid, "default")
    seed_agent_id(actor, ambig_device.uid, other_uid <> "-b", "default")

    agent =
      register_agent(agent_uid, host, TestSupport.unique_device_ip(), other_device.uid, actor)

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 0
    assert report.adopt == 0
    assert report.create == 1
    assert {:ok, %Agent{device_uid: new_uid}} = Ash.get(Agent, agent.uid, actor: actor)
    refute new_uid in [other_device.uid, ambig_device.uid]
  end

  test "keeps agent_id in the device partition and archives duplicate-partition rows", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-dup-part-#{seed}"
    host = "sr-agent-dup-part-#{seed}.example.com"
    partition = "lab-#{seed}"

    device =
      create_device(
        "sr:agent-links-dup-part-#{seed}",
        host,
        TestSupport.unique_device_ip(),
        actor,
        partition: partition
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      device.uid
    ])

    {:ok, default_row} = seed_agent_id(actor, device.uid, agent_uid, "default")
    {:ok, partition_row} = seed_agent_id(actor, device.uid, agent_uid, partition)
    agent = register_agent(agent_uid, host, TestSupport.unique_device_ip(), device.uid, actor)

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 1
    assert report.identifier_archives == 1

    %{rows: live_rows} =
      Repo.query!(
        "SELECT id, partition FROM platform.device_identifiers WHERE identifier_type = 'agent_id' AND identifier_value = $1",
        [agent_uid]
      )

    assert live_rows == [[partition_row.id, partition]]

    %{rows: archived_rows} =
      Repo.query!(
        "SELECT id, device_id, partition, archive_reason, source FROM platform.device_identifier_archive WHERE id = $1",
        [default_row.id]
      )

    assert archived_rows == [
             [default_row.id, device.uid, "default", "duplicate_agent_id_partition", "test"]
           ]

    # Second run is a no-op.
    second = execute(Ash.get!(Agent, agent.uid, actor: actor), tmp_dir, actor)
    assert second.keep == 1
    assert second.identifier_archives == 0
    assert second.identifier_moves == 0
    assert second.identifier_registrations == 0
  end

  test "keeps a UID-only agent on the device that exclusively carries its agent_id", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-uid-only-#{seed}"

    device =
      create_device(
        "sr:agent-links-uid-only-#{seed}",
        "uid-only-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      device.uid
    ])

    agent = register_agent(agent_uid, nil, TestSupport.unique_device_ip(), device.uid, actor)
    assert agent.host == nil and agent.name == nil

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 1
    assert report.create == 0
    assert report.identifier_registrations == 1
    assert {:ok, %Agent{device_uid: device_uid}} = Ash.get(Agent, agent.uid, actor: actor)
    assert device_uid == device.uid

    %{rows: rows} =
      Repo.query!(
        "SELECT device_id, partition FROM platform.device_identifiers WHERE identifier_type = 'agent_id' AND identifier_value = $1",
        [agent_uid]
      )

    assert rows == [[device.uid, "default"]]
  end

  test "keeps the exact default-partition agent_id row over an older NULL-partition row", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-null-part-#{seed}"
    host = "sr-agent-null-part-#{seed}.example.com"

    device =
      create_device(
        "sr:agent-links-null-part-#{seed}",
        host,
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      device.uid
    ])

    {:ok, null_row} = seed_agent_id(actor, device.uid, agent_uid, "legacy")

    Repo.query!("UPDATE platform.device_identifiers SET partition = NULL WHERE id = $1", [
      null_row.id
    ])

    {:ok, default_row} = seed_agent_id(actor, device.uid, agent_uid, "default")
    assert null_row.id < default_row.id

    agent = register_agent(agent_uid, host, TestSupport.unique_device_ip(), device.uid, actor)
    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 1
    assert report.identifier_archives == 1

    %{rows: live_rows} =
      Repo.query!(
        "SELECT id, partition FROM platform.device_identifiers WHERE identifier_type = 'agent_id' AND identifier_value = $1",
        [agent_uid]
      )

    assert live_rows == [[default_row.id, "default"]]

    %{rows: archived_rows} =
      Repo.query!(
        "SELECT id, archive_reason FROM platform.device_identifier_archive WHERE id = $1",
        [null_row.id]
      )

    assert archived_rows == [[null_row.id, "duplicate_agent_id_partition"]]
  end

  test "an unlinked agent whose agent_id an operator-deleted device holds is not recreated", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-op-deleted-holder-#{seed}"

    tombstone =
      create_device(
        "sr:agent-links-op-deleted-holder-#{seed}",
        "op-deleted-holder-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    assert {:ok, _} = Device.soft_delete(tombstone, "ui_delete", "operator-1", actor: actor)
    {:ok, identifier} = seed_agent_id(actor, tombstone.uid, agent_uid, "default")

    agent = register_agent(agent_uid, nil, TestSupport.unique_device_ip(), nil, actor)
    report = execute(agent, tmp_dir, actor)

    assert {report.skipped, report.restore, report.create} == {1, 0, 0}
    assert {:ok, %Agent{device_uid: nil}} = Ash.get(Agent, agent.uid, actor: actor)

    assert %{rows: [[device_id]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
               [identifier.id]
             )

    assert device_id == tombstone.uid

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.ocsf_devices WHERE agent_id = $1",
               [agent_uid]
             )
  end

  test "the repair worker between remediation passes keeps an operator-deleted agent_id holder",
       %{actor: actor, tmp_dir: tmp_dir} do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-op-deleted-worker-#{seed}"

    tombstone =
      create_device(
        "sr:agent-links-op-deleted-worker-#{seed}",
        "op-deleted-worker-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    other_owned =
      create_device(
        "sr:agent-links-other-owned-#{seed}",
        "other-owned-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      "sr:agent-other-owner-#{seed}",
      other_owned.uid
    ])

    assert {:ok, _} = Device.soft_delete(tombstone, "ui_delete", "operator-1", actor: actor)
    {:ok, identifier} = seed_agent_id(actor, tombstone.uid, agent_uid, "default")

    agent =
      register_agent(agent_uid, nil, TestSupport.unique_device_ip(), other_owned.uid, actor)

    first = execute(agent, tmp_dir, actor)
    assert {first.skipped, first.restore, first.create} == {1, 0, 0}

    AgentLinkRepairWorker.run_repair()

    assert %{rows: [[device_id]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE id = $1",
               [identifier.id]
             )

    assert device_id == tombstone.uid

    second = execute(Ash.get!(Agent, agent.uid, actor: actor), tmp_dir, actor)
    assert {second.restore, second.create} == {0, 0}

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.ocsf_devices WHERE agent_id = $1",
               [agent_uid]
             )
  end

  test "retires a live duplicate while an operator-deleted device keeps its agent_id row", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-mixed-protected-#{seed}"
    host = "sr-agent-mixed-protected-#{seed}.example.com"
    partition = "lab-#{seed}"

    device =
      create_device(
        "sr:agent-links-mixed-live-#{seed}",
        host,
        TestSupport.unique_device_ip(),
        actor,
        partition: partition
      )

    tombstone =
      create_device(
        "sr:agent-links-mixed-deleted-#{seed}",
        "mixed-deleted-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      device.uid
    ])

    assert {:ok, _} = Device.soft_delete(tombstone, "ui_delete", "operator-1", actor: actor)
    {:ok, kept} = seed_agent_id(actor, device.uid, agent_uid, partition)
    {:ok, duplicate} = seed_agent_id(actor, device.uid, agent_uid, "default")
    {:ok, protected} = seed_agent_id(actor, tombstone.uid, agent_uid, "other-#{seed}")
    agent = register_agent(agent_uid, host, TestSupport.unique_device_ip(), device.uid, actor)

    preview = AgentLinks.run(:dry_run, [agent_uids: [agent.uid]], nil, actor)
    assert preview.identifier_archives == 1
    assert preview.identifier_moves == 0

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.keep == 1
    assert report.identifier_archives == 1

    %{rows: live_rows} =
      Repo.query!(
        "SELECT id, device_id FROM platform.device_identifiers WHERE identifier_type = 'agent_id' AND identifier_value = $1 ORDER BY id",
        [agent_uid]
      )

    assert live_rows == [[kept.id, device.uid], [protected.id, tombstone.uid]]

    assert %{rows: [[_]]} =
             Repo.query!(
               "SELECT archive_reason FROM platform.device_identifier_archive WHERE id = $1",
               [duplicate.id]
             )

    second = execute(Ash.get!(Agent, agent.uid, actor: actor), tmp_dir, actor)
    assert second.identifier_archives == 0
    assert second.identifier_moves == 0
  end

  test "retires a live duplicate when an operator-deleted row holds the device partition", %{
    actor: actor,
    tmp_dir: tmp_dir
  } do
    seed = System.unique_integer([:positive])
    agent_uid = "sr:agent-occupied-partition-#{seed}"
    host = "sr-agent-occupied-partition-#{seed}.example.com"
    partition = "lab-#{seed}"

    device =
      create_device(
        "sr:agent-links-occupied-live-#{seed}",
        host,
        TestSupport.unique_device_ip(),
        actor,
        partition: partition
      )

    tombstone =
      create_device(
        "sr:agent-links-occupied-deleted-#{seed}",
        "occupied-deleted-#{seed}.example.com",
        TestSupport.unique_device_ip(),
        actor
      )

    Repo.query!("UPDATE platform.ocsf_devices SET agent_id = $1 WHERE uid = $2", [
      agent_uid,
      device.uid
    ])

    assert {:ok, _} = Device.soft_delete(tombstone, "ui_delete", "operator-1", actor: actor)
    {:ok, protected} = seed_agent_id(actor, tombstone.uid, agent_uid, partition)
    {:ok, kept} = seed_agent_id(actor, device.uid, agent_uid, "default")
    {:ok, duplicate} = seed_agent_id(actor, device.uid, agent_uid, "alt-#{seed}")
    agent = register_agent(agent_uid, host, TestSupport.unique_device_ip(), device.uid, actor)

    preview = AgentLinks.run(:dry_run, [agent_uids: [agent.uid]], nil, actor)
    assert preview.identifier_archives == 1
    assert preview.identifier_moves == 0

    report = execute(agent, tmp_dir, actor)

    assert report.errors == 0
    assert report.identifier_archives == 1

    %{rows: live_rows} =
      Repo.query!(
        "SELECT id, device_id, partition FROM platform.device_identifiers WHERE identifier_type = 'agent_id' AND identifier_value = $1 ORDER BY id",
        [agent_uid]
      )

    assert live_rows == [
             [protected.id, tombstone.uid, partition],
             [kept.id, device.uid, "default"]
           ]

    assert %{rows: [[_]]} =
             Repo.query!(
               "SELECT archive_reason FROM platform.device_identifier_archive WHERE id = $1",
               [duplicate.id]
             )
  end

  defp seed_agent_id(actor, device_uid, agent_uid, partition) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:upsert, %{
      device_id: device_uid,
      identifier_type: :agent_id,
      identifier_value: agent_uid,
      partition: partition,
      confidence: :strong,
      source: "test"
    })
    |> Ash.create(actor: actor)
  end

  defp param_equals?(params, host) when is_list(params), do: Enum.any?(params, &(&1 == host))

  defp param_equals?(params, host) when is_map(params) do
    Enum.any?(Map.values(params), &(&1 == host))
  end

  defp param_equals?(_params, _host), do: false

  defp execute(agent, tmp_dir, actor) do
    path =
      Path.join(
        tmp_dir,
        "agent-links-#{agent.uid}-#{System.unique_integer([:positive, :monotonic])}.jsonl"
      )

    manifest = Manifest.open(path, %{test: "agent_links"})

    try do
      AgentLinks.run(:execute, [agent_uids: [agent.uid]], manifest, actor)
    after
      Manifest.close(manifest)
    end
  end

  defp register_agent(uid, host, ip, device_uid, actor) do
    Agent
    |> Ash.Changeset.for_create(
      :register_connected,
      %{uid: uid, name: host, host: host, ip: ip, port: 50_051, device_uid: device_uid},
      actor: actor
    )
    |> Ash.create!()
  end

  defp create_device(uid, hostname, ip, actor, opts \\ []) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: uid,
        hostname: hostname,
        ip: ip,
        partition: Keyword.get(opts, :partition, "default"),
        discovery_sources: ["mapper"]
      },
      actor: actor
    )
    |> Ash.create!()
  end
end
