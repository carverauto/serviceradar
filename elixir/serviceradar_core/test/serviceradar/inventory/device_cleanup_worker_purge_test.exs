defmodule ServiceRadar.Inventory.DeviceCleanupWorkerPurgeTest do
  use ServiceRadar.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AutomationExecution
  alias ServiceRadar.Automation.Ansible.AutomationExecutionTarget
  alias ServiceRadar.Automation.Ansible.AutomationOperation
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupSettings
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.FleetIdentity
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  @moduletag :integration
  @actor SystemActor.system(:device_cleanup_worker_purge_test)
  @source_fingerprint "sha256:" <> String.duplicate("e", 64)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, prefix: "sr:purge-test-#{Ecto.UUID.generate()}"}
  end

  test "a device that still has source observations is purged", %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    insert_source_observation!(uid)

    assert {%{deleted: 1}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count("device_source_observations", "device_id", uid) == 0
  end

  test "a device whose agent has checkers is purged", %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    agent_uid = "#{prefix}-agent"

    Repo.query!("INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)", [
      agent_uid,
      uid
    ])

    Repo.query!(
      "INSERT INTO platform.checkers (name, type, agent_uid) VALUES ('ping', 'icmp', $1)",
      [agent_uid]
    )

    assert {%{deleted: 1}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count("ocsf_agents", "uid", agent_uid) == 0
    assert row_count("checkers", "agent_uid", agent_uid) == 0
  end

  test "purging a device an operator deleted keeps its agent and what the agent holds",
       %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    agent_uid = "#{prefix}-agent"

    Repo.query!("UPDATE platform.ocsf_devices SET deleted_reason = 'ui_delete' WHERE uid = $1", [
      uid
    ])

    Repo.query!("INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)", [
      agent_uid,
      uid
    ])

    Repo.query!(
      "INSERT INTO platform.checkers (name, type, agent_uid) VALUES ('ping', 'icmp', $1)",
      [agent_uid]
    )

    insert_source_observation!(uid)

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count("ocsf_agents", "uid", agent_uid) == 1
    assert row_count("checkers", "agent_uid", agent_uid) == 1
    assert row_count("device_source_observations", "device_id", uid) == 0
  end

  test "purging a device an operator deleted keeps its agent's checks and alerts that also name the device",
       %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    agent_uid = "#{prefix}-agent"
    set_deleted_reason!(uid, "ui_delete")
    insert_agent!(agent_uid, uid)

    agent_check = insert_service_check!(agent_uid, uid)
    device_check = insert_service_check!(nil, uid)
    agent_alert = insert_alert!(agent_uid, uid, nil)
    check_alert = insert_alert!(nil, uid, agent_check)
    device_alert = insert_alert!(nil, uid, nil)

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count("ocsf_agents", "uid", agent_uid) == 1
    assert row_count("service_checks", "id", agent_check) == 1
    assert row_count("service_checks", "id", device_check) == 0
    assert row_count("alerts", "id", agent_alert) == 1
    assert row_count("alerts", "id", check_alert) == 1
    assert row_count("alerts", "id", device_alert) == 0
  end

  test "an automatic deletion purges the agent's checks and alerts that name the device",
       %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    agent_uid = "#{prefix}-agent"
    set_deleted_reason!(uid, "stale_ephemeral")
    insert_agent!(agent_uid, uid)

    agent_check = insert_service_check!(agent_uid, uid)
    agent_alert = insert_alert!(agent_uid, uid, agent_check)

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count("ocsf_agents", "uid", agent_uid) == 0
    assert row_count("service_checks", "id", agent_check) == 0
    assert row_count("alerts", "id", agent_alert) == 0
  end

  test "a new restricting foreign key to a device does not stall the purge", %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    table = "purge_test_child_#{System.unique_integer([:positive])}"

    Repo.query!("""
    CREATE TABLE platform.#{table} (
      device_uid text NOT NULL REFERENCES platform.ocsf_devices(uid) ON DELETE RESTRICT
    )
    """)

    Repo.query!("INSERT INTO platform.#{table} (device_uid) VALUES ($1)", [uid])

    assert {%{deleted: 1}, 1} = purge([uid])

    assert_purged_identity!(uid)
    assert row_count(table, "device_uid", uid) == 0
  end

  test "a device whose delete fails is isolated from the rest of its batch", %{prefix: prefix} do
    failing = insert_expired_device!("#{prefix}-a")
    purgeable = insert_expired_device!("#{prefix}-b")
    table = guarded_child_table!()

    Repo.query!("INSERT INTO platform.#{table} (device_uid) VALUES ($1)", [failing])

    assert {%{deleted: 1, errors: 1}, 1} = purge([failing, purgeable])

    assert device_exists?(failing)
    assert row_count("device_fleet_ordinals", "uid", failing) == 0
    assert_purged_identity!(purgeable)
  end

  test "a device with automation history is skipped and the rest of its batch purged", %{
    prefix: prefix
  } do
    retained = insert_expired_device!("#{prefix}-a")
    purgeable = insert_expired_device!("#{prefix}-b")
    insert_source_observation!(purgeable)
    target_id = insert_execution_target!(retained)

    assert {%{deleted: 1, skipped: 1, errors: 0}, 1} = purge([retained, purgeable])

    assert device_exists?(retained)
    assert row_count("device_fleet_ordinals", "uid", retained) == 0

    assert row_count("ansible_automation_execution_targets", "id", Ecto.UUID.dump!(target_id)) ==
             1

    assert_purged_identity!(purgeable)
  end

  test "a device with an approved AWX membership is purged and the membership quarantined", %{
    prefix: prefix
  } do
    uid = insert_expired_device!("#{prefix}-a")
    {_controller_id, membership_id} = insert_approved_membership!(uid)

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert_purged_identity!(uid)

    assert %{
             disposition: "quarantined",
             device_uid: nil,
             evidence: %{"canonical_device_deleted" => %{"device_uid" => ^uid}},
             quarantine_reason: "canonical_device_deleted",
             quarantined_at: %NaiveDateTime{}
           } = membership(membership_id)
  end

  test "an approved AWX membership cannot drop a device that still exists", %{prefix: prefix} do
    uid = insert_expired_device!("#{prefix}-a")
    {_controller_id, membership_id} = insert_approved_membership!(uid)

    assert_raise Postgrex.Error, ~r/ansible_awx_host_memberships_approved_link/, fn ->
      Repo.query!(
        """
        UPDATE platform.ansible_awx_host_memberships SET canonical_device_uid = NULL
        WHERE id = CAST(CAST($1 AS text) AS uuid)
        """,
        [membership_id]
      )
    end

    assert %{disposition: "approved", device_uid: ^uid} = membership(membership_id)
  end

  test "a batch that purges nothing does not end the run", %{prefix: prefix} do
    # A full first batch (in uid order) of devices kept by automation history,
    # then one purgeable device after them.
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO platform.ocsf_devices (uid, deleted_at, deleted_reason)
        SELECT $1 || '-a-' || lpad(CAST(n AS text), 3, '0'), now() - interval '3 days', 'purge_test'
        FROM generate_series(1, 100) AS n
        RETURNING uid
        """,
        [prefix]
      )

    [first | rest] = rows |> List.flatten() |> Enum.sort()
    target_id = insert_execution_target!(first)

    # The other 99 devices are targets of the same execution, each through its
    # own AWX host membership.
    Repo.query!(
      """
      WITH t AS (
        SELECT * FROM platform.ansible_automation_execution_targets WHERE id = $1
      ),
      d AS (
        SELECT uid, row_number() OVER (ORDER BY uid) AS n
        FROM unnest(CAST($2 AS text[])) AS uid
      ),
      m AS (
        INSERT INTO platform.ansible_awx_host_memberships
          (controller_id, inventory_id, awx_host_id, canonical_device_uid, source_generation,
           host_name, enabled, current, last_seen_at, link_disposition, source_fingerprint)
        SELECT t.controller_id, t.inventory_id, 1000 + d.n, d.uid, 3, 'host01', true, true,
               now() AT TIME ZONE 'utc', 'approved', t.source_fingerprint
        FROM t CROSS JOIN d
        RETURNING id, awx_host_id, canonical_device_uid
      )
      INSERT INTO platform.ansible_automation_execution_targets
        (execution_id, membership_id, canonical_device_uid, controller_id, inventory_id,
         awx_host_id, membership_generation, source_fingerprint, host_name, snapshot_digest)
      SELECT t.execution_id, m.id, m.canonical_device_uid, t.controller_id, t.inventory_id,
             m.awx_host_id, 3, t.source_fingerprint, 'host01', t.snapshot_digest
      FROM t CROSS JOIN m
      """,
      [Ecto.UUID.dump!(target_id), rest]
    )

    purgeable = insert_expired_device!("#{prefix}-b")
    configure_cleanup!(batch_size: 100)

    assert :ok = DeviceCleanupWorker.perform(%Oban.Job{args: %{"manual" => true}})

    assert_purged_identity!(purgeable)
    assert device_exists?(first)
  end

  test "purging an allocated identity removes mutable state once and keeps its number", %{
    prefix: prefix
  } do
    require Ash.Query

    uid = "#{prefix}-allocated"

    past = ~N[2020-06-01 12:00:00]

    Repo.query!(
      "INSERT INTO platform.ocsf_devices(uid, hostname, ip, type_id, created_time, first_seen_time, modified_time, tags, discovery_sources, metadata) " <>
        "VALUES ($1, 'host01.example.com', '192.0.2.12', 42, $2, $2, '2020-01-02', " <>
        ~s|'{"role":"edge"}', ARRAY['mapper'], $3)|,
      [uid, past, %{"custom" => "value"}]
    )

    ordinal = FleetIdentity.device_ordinal(uid)
    assert ordinal > 0
    insert_source_observation!(uid)
    {_controller_id, membership_id} = insert_approved_membership!(uid)

    Repo.query!(
      "UPDATE platform.ocsf_devices SET deleted_at = now(), deleted_reason = 'purge_test' WHERE uid = $1",
      [uid]
    )

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert %{rows: [[nil, nil, %{}, %NaiveDateTime{}, ^ordinal, true]]} =
             Repo.query!(
               """
               SELECT d.hostname, d.ip, d.metadata, d.identity_purged_at, o.ordinal, o.tombstoned
               FROM platform.ocsf_devices d JOIN platform.device_fleet_ordinals o USING(uid) WHERE d.uid = $1
               """,
               [uid]
             )

    assert row_count("device_source_observations", "device_id", uid) == 0

    assert %{
             rows: [
               [
                 0,
                 %NaiveDateTime{} = created,
                 %NaiveDateTime{} = first_seen,
                 %NaiveDateTime{} = modified,
                 %{},
                 [],
                 []
               ]
             ]
           } =
             Repo.query!(
               "SELECT type_id, created_time, first_seen_time, modified_time, tags, discovery_sources, network_interfaces " <>
                 "FROM platform.ocsf_devices WHERE uid = $1",
               [uid]
             )

    assert created == past
    assert first_seen == past
    assert NaiveDateTime.after?(modified, past)

    assert %{disposition: "quarantined", device_uid: nil} = membership(membership_id)
    assert {%{deleted: 0, errors: 0}, 0} = purge([uid])

    assert %Ash.BulkResult{status: :success} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^uid)
             |> Ash.bulk_update(:restore, %{}, actor: @actor, return_errors?: true)

    assert FleetIdentity.device_ordinal(uid) == ordinal

    assert {:ok,
            %Device{
              type_id: 0,
              created_time: %DateTime{},
              modified_time: %DateTime{},
              tags: %{},
              discovery_sources: []
            }} =
             Device.get_by_uid(uid, false, actor: @actor)

    assert %{rows: [[nil]]} =
             Repo.query!("SELECT identity_purged_at FROM platform.ocsf_devices WHERE uid = $1", [
               uid
             ])
  end

  test "a purged identity keeps its partition and restores into that lookup scope", %{
    prefix: prefix
  } do
    require Ash.Query

    uid = "#{prefix}-site"
    ip = TestSupport.unique_device_ip()

    Repo.query!(
      "INSERT INTO platform.ocsf_devices(uid, hostname, ip, partition, type_id, created_time, modified_time) " <>
        "VALUES ($1, 'site-a.example.com', $2, 'site-a', 42, '2020-01-01', '2020-01-02')",
      [uid, ip]
    )

    ordinal = FleetIdentity.device_ordinal(uid)
    assert ordinal > 0

    Repo.query!(
      "UPDATE platform.ocsf_devices SET deleted_at = now(), deleted_reason = 'purge_test' WHERE uid = $1",
      [uid]
    )

    assert {%{deleted: 1, errors: 0}, 1} = purge([uid])

    assert %{rows: [["site-a", purged, nil]]} =
             Repo.query!(
               "SELECT partition, identity_purged_at, ip FROM platform.ocsf_devices WHERE uid = $1",
               [uid]
             )

    assert purged

    assert %Ash.BulkResult{status: :success} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^uid)
             |> Ash.bulk_update(:restore, %{ip: ip}, actor: @actor, return_errors?: true)

    assert {:ok, [%Device{uid: ^uid, partition: "site-a"}]} =
             Device
             |> Ash.Query.for_read(:by_ip, %{ip: ip, partition: "site-a"})
             |> Ash.read(actor: @actor)

    assert {:ok, []} =
             Device
             |> Ash.Query.for_read(:by_ip, %{ip: ip, partition: "default"})
             |> Ash.read(actor: @actor)

    assert row_count("ocsf_devices", "ip", ip) == 1
  end

  test "old tombstones receive permanent ordinals without losing deletion and successor lineage",
       %{
         prefix: prefix
       } do
    require Ash.Query

    for reason <- ["merged", "seed_released", "source_retired"] do
      uid = "#{prefix}-#{reason}"

      metadata = %{
        "_merged_into" => "#{prefix}-canonical",
        "_merged_at" => "2020-01-01T00:00:00Z",
        "_seed_successor" => "#{prefix}-successor",
        "private_payload" => "removed"
      }

      Repo.query!(
        "INSERT INTO platform.ocsf_devices(uid, partition, hostname, deleted_at, deleted_reason, metadata) " <>
          "VALUES ($1, 'site-a', 'old.example.com', '2020-01-01', $2, $3)",
        [uid, reason, metadata]
      )

      assert row_count("device_fleet_ordinals", "uid", uid) == 0
      assert {%{deleted: 1, errors: 0}, 1} = purge([uid])
      ordinal = assert_purged_identity!(uid)
      lineage = Map.delete(metadata, "private_payload")

      assert %{
               rows: [["site-a", ^reason, deleted_at, ^lineage, nil]]
             } =
               Repo.query!(
                 "SELECT partition, deleted_reason, deleted_at, metadata, hostname FROM platform.ocsf_devices WHERE uid = $1",
                 [uid]
               )

      assert NaiveDateTime.compare(deleted_at, ~N[2020-01-01 00:00:00]) == :eq

      %{rows: [[last_value]]} =
        Repo.query!("SELECT currval('platform.device_fleet_ordinals_ordinal_seq')")

      assert {%{deleted: 0, errors: 0}, 0} = purge([uid])

      assert %{rows: [[^last_value]]} =
               Repo.query!("SELECT currval('platform.device_fleet_ordinals_ordinal_seq')")

      assert assert_purged_identity!(uid) == ordinal
      assert FleetIdentity.device_ordinal(uid) == nil

      assert %Ash.BulkResult{status: :error, errors: errors} =
               Device
               |> Ash.Query.for_read(:read, %{include_deleted: true})
               |> Ash.Query.filter(uid == ^uid)
               |> Ash.bulk_update(:restore, %{}, actor: @actor, return_errors?: true)

      assert Enum.any?(errors, &(Exception.message(&1) =~ "is a retained tombstone"))
    end

    internal = "serviceradar:#{prefix}-internal"
    insert_expired_device!(internal)
    assert {%{deleted: 1, errors: 0}, 1} = purge([internal])
    refute device_exists?(internal)
    assert row_count("device_fleet_ordinals", "uid", internal) == 0
  end

  @tag sandbox: :unboxed
  test "a restore holding the row lock keeps its device and children when stale cleanup resumes",
       %{
         prefix: prefix
       } do
    require Ash.Query

    uid = insert_expired_device!("#{prefix}-restore-race")
    insert_source_observation!(uid)

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [uid])
      TestSupport.delete_device_fixtures!([uid])
    end)

    parent = self()

    task =
      Task.async(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)

        try do
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:purge_backend, self(), backend})

          receive do
            :purge -> purge([uid])
          end
        after
          Sandbox.checkin(Repo)
        end
      end)

    on_exit(fn ->
      ref = Process.monitor(task.pid)
      Process.exit(task.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000
    end)

    pid = task.pid
    assert_receive {:purge_backend, ^pid, backend}, 5_000

    assert {:ok, ordinal} =
             Repo.transaction(fn ->
               assert %Ash.BulkResult{status: :success} =
                        Device
                        |> Ash.Query.for_read(:read, %{include_deleted: true})
                        |> Ash.Query.filter(uid == ^uid)
                        |> Ash.bulk_update(:restore, %{}, actor: @actor, return_errors?: true)

               send(task.pid, :purge)
               await_blocked_purge!(backend, System.monotonic_time(:millisecond) + 5_000)
               FleetIdentity.device_ordinal(uid)
             end)

    assert {%{deleted: 0, errors: 0}, 0} = Task.await(task, 10_000)
    assert is_integer(ordinal) and ordinal > 0
    assert FleetIdentity.device_ordinal(uid) == ordinal
    assert row_count("device_source_observations", "device_id", uid) == 1

    assert %{rows: [[nil, nil]]} =
             Repo.query!(
               "SELECT deleted_at, identity_purged_at FROM platform.ocsf_devices WHERE uid = $1",
               [uid]
             )
  end

  defp await_blocked_purge!(backend, deadline) do
    %{rows: [[blocked]]} =
      Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [backend])

    if !blocked do
      assert System.monotonic_time(:millisecond) < deadline,
             "cleanup never reached the restored device row lock"

      Process.sleep(10)
      await_blocked_purge!(backend, deadline)
    end
  end

  defp assert_purged_identity!(uid) do
    assert %{rows: [[ordinal, true, %NaiveDateTime{}]]} =
             Repo.query!(
               "SELECT o.ordinal, o.tombstoned, d.identity_purged_at " <>
                 "FROM platform.ocsf_devices d JOIN platform.device_fleet_ordinals o USING (uid) WHERE uid = $1",
               [uid]
             )

    assert ordinal in 1..4_294_967_295
    ordinal
  end

  defp guarded_child_table! do
    table = "purge_test_guarded_#{System.unique_integer([:positive])}"

    Repo.query!("""
    CREATE TABLE platform.#{table} (
      device_uid text NOT NULL REFERENCES platform.ocsf_devices(uid) ON DELETE RESTRICT
    )
    """)

    Repo.query!("""
    CREATE FUNCTION platform.#{table}_refuse() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'refused'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER #{table}_refuse BEFORE DELETE ON platform.#{table}
    FOR EACH ROW EXECUTE FUNCTION platform.#{table}_refuse()
    """)

    table
  end

  defp purge(uids) do
    DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, Enum.map(uids, &%{uid: &1}))
  end

  defp insert_expired_device!(uid) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (uid, deleted_at, deleted_reason)
      VALUES ($1, now() - interval '3 days', 'purge_test')
      """,
      [uid]
    )

    uid
  end

  defp set_deleted_reason!(uid, reason) do
    Repo.query!("UPDATE platform.ocsf_devices SET deleted_reason = $2 WHERE uid = $1", [
      uid,
      reason
    ])
  end

  defp insert_agent!(agent_uid, device_uid) do
    Repo.query!("INSERT INTO platform.ocsf_agents (uid, device_uid) VALUES ($1, $2)", [
      agent_uid,
      device_uid
    ])
  end

  defp insert_service_check!(agent_uid, device_uid) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.service_checks (name, check_type, target, agent_uid, device_uid)
        VALUES ('ping', 'icmp', '192.0.2.10', $1, $2)
        RETURNING id
        """,
        [agent_uid, device_uid]
      )

    id
  end

  defp insert_alert!(agent_uid, device_uid, service_check_id) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO platform.alerts (title, agent_uid, device_uid, service_check_id)
        VALUES ('check failed', $1, $2, $3)
        RETURNING id
        """,
        [agent_uid, device_uid, service_check_id]
      )

    id
  end

  defp insert_source_observation!(uid) do
    Repo.query!(
      """
      INSERT INTO platform.device_source_observations
        (device_id, source, source_instance, source_object_id, source_integration_id,
         collection_id, content_hash, first_observed_at, last_observed_at)
      VALUES ($1, 'purge_test', 'instance-1', $1, 'integration-1', 'collection-1', 'hash-1',
              now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc')
      """,
      [uid]
    )
  end

  defp device_exists?(uid), do: row_count("ocsf_devices", "uid", uid) == 1

  defp row_count(table, column, value) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM platform.#{table} WHERE #{column} = $1", [value])

    count
  end

  defp configure_cleanup!(opts) do
    attrs = %{
      retention_days: 1,
      cleanup_interval_minutes: 60,
      batch_size: Keyword.fetch!(opts, :batch_size),
      enabled: true
    }

    {:ok, _settings} =
      case DeviceCleanupSettings.get_settings(actor: @actor) do
        {:ok, %DeviceCleanupSettings{} = settings} ->
          DeviceCleanupSettings.update_settings(settings, attrs, actor: @actor)

        _missing ->
          DeviceCleanupSettings.create_settings(attrs, actor: @actor)
      end
  end

  # A controller and an approved AWX host membership linked to `device_uid`.
  defp insert_approved_membership!(device_uid) do
    controller_id = Ash.UUID.generate()
    membership_id = Ash.UUID.generate()

    Repo.query!(
      """
      INSERT INTO platform.ansible_controllers
        (id, name, base_url, agent_id, credential_secret_id,
         sync_credential_secret_id, execution_credential_secret_id)
      VALUES (CAST(CAST($1 AS text) AS uuid), $2, 'https://awx.example.com', 'agent-purge-test',
              CAST(CAST($3 AS text) AS uuid), CAST(CAST($3 AS text) AS uuid), CAST(CAST($4 AS text) AS uuid))
      """,
      [
        controller_id,
        "purge-test-#{System.unique_integer([:positive])}",
        CredentialIntegrationFixtures.secret_id!(),
        CredentialIntegrationFixtures.secret_id!()
      ]
    )

    Repo.query!(
      """
      INSERT INTO platform.ansible_awx_host_memberships
        (id, controller_id, inventory_id, awx_host_id, canonical_device_uid,
         source_generation, host_name, ansible_host, enabled, current,
         last_seen_at, link_disposition, source_fingerprint)
      VALUES (CAST(CAST($1 AS text) AS uuid), CAST(CAST($2 AS text) AS uuid), 34, 7, $3, 3,
              'host01', '192.0.2.10', true, true,
              (now() AT TIME ZONE 'utc'), 'approved', $4)
      """,
      [membership_id, controller_id, device_uid, @source_fingerprint]
    )

    {controller_id, membership_id}
  end

  defp membership(membership_id) do
    %{rows: [[disposition, device_uid, evidence, quarantine_reason, quarantined_at]]} =
      Repo.query!(
        """
        SELECT link_disposition, canonical_device_uid, link_evidence, quarantine_reason,
               quarantined_at
        FROM platform.ansible_awx_host_memberships
        WHERE id = CAST(CAST($1 AS text) AS uuid)
        """,
        [membership_id]
      )

    %{
      disposition: disposition,
      device_uid: device_uid,
      evidence: evidence,
      quarantine_reason: quarantine_reason,
      quarantined_at: quarantined_at
    }
  end

  # An AWX execution that targeted `device_uid`: the audit row whose RESTRICT
  # foreign key keeps the device from being purged.
  defp insert_execution_target!(device_uid) do
    suffix = System.unique_integer([:positive])
    {controller_id, membership_id} = insert_approved_membership!(device_uid)

    {:ok, operation} =
      AutomationOperation.create_operation(
        %{
          tenant_id: "platform",
          action: "ansible.playbook.run",
          mutating: true,
          check_mode: false,
          initiator_principal_type: :human,
          initiator_principal_id: "purge-test-#{suffix}",
          authorization_version: String.duplicate("1", 64),
          authority_ceiling: %{"target_membership_ids" => [membership_id]},
          approval_snapshot: %{},
          request_source: "db_test",
          declared_inputs: %{},
          input_classifications: %{},
          input_digest: String.duplicate("2", 64),
          target_digest: String.duplicate("3", 64),
          callback_actions: [],
          run_budget: %{},
          metadata: %{}
        },
        actor: @actor
      )

    {:ok, execution} =
      AutomationExecution.create_execution(
        %{
          operation_id: operation.id,
          controller_id: controller_id,
          inventory_id: 34,
          job_template_id: 42,
          project_id: 3,
          scm_revision: String.duplicate("a", 40),
          content_sha256: String.duplicate("b", 64),
          execution_environment_id: 4,
          machine_credential_id: 5,
          credential_snapshot: %{"credential_ids" => [5]},
          check_mode: false,
          host_limit: "host01",
          dispatch_id: Ash.UUID.generate(),
          snapshot_digest: String.duplicate("c", 64),
          metadata: %{}
        },
        actor: @actor
      )

    {:ok, target} =
      AutomationExecutionTarget.create_target(
        %{
          execution_id: execution.id,
          membership_id: membership_id,
          canonical_device_uid: device_uid,
          controller_id: controller_id,
          inventory_id: 34,
          awx_host_id: 7,
          membership_generation: 3,
          source_fingerprint: @source_fingerprint,
          host_name: "host01",
          ansible_host: "192.0.2.10",
          snapshot_digest: String.duplicate("d", 64)
        },
        actor: @actor
      )

    target.id
  end
end
