defmodule ServiceRadar.TestSupport.DeviceFixtures do
  @moduledoc "Inventory fixture cleanup for serial tests that commit device identities."

  alias ServiceRadar.Inventory.DeviceCleanupWorker

  # Match the retention worker's normal page. Each call discovers the purge
  # plan and walks all child tables inside the same teardown transaction.
  @retention_batch_size 1_000
  @database_guard_path Path.expand("../../config/test_database_guard.exs", __DIR__)
  @external_resource @database_guard_path
  Code.require_file(@database_guard_path)

  @doc "Purges synthetic inventory payloads through retention while preserving permanent identities."
  def purge_devices!(uids) when is_list(uids) do
    uids
    |> Enum.uniq()
    |> Enum.chunk_every(@retention_batch_size)
    |> Enum.each(fn batch ->
      %{rows: rows} =
        ServiceRadar.Repo.query!(
          "UPDATE platform.ocsf_devices SET deleted_at = COALESCE(deleted_at, now()), " <>
            "deleted_reason = COALESCE(deleted_reason, 'test_cleanup'), " <>
            "identity_revision = identity_revision + 1 " <>
            "WHERE uid = ANY($1::text[]) AND identity_purged_at IS NULL RETURNING uid",
          [batch]
        )

      records = Enum.map(rows, fn [uid] -> %{uid: uid} end)

      case DeviceCleanupWorker.hard_delete_records(
             %{deleted: 0, errors: 0},
             records
           ) do
        {%{errors: 0}, count} when count == length(records) -> :ok
        result -> raise "synthetic device payload cleanup failed: #{inspect(result)}"
      end
    end)

    :ok
  end

  @doc """
  Removes exact test-owned device identities from a disposable fixture database.

  Only serial committing tests need this teardown; boxed tests roll back. Stop the
  test's writers first. Production retention remains `purge_devices!/1`. The named
  delete guard is suspended only inside this locked transaction, then restored before
  commit; an error rolls back both the DDL and deletes. Ordinals are never reset/reused.
  """
  def delete_device_fixtures!([]), do: :ok

  def delete_device_fixtures!(uids, fun \\ fn -> :ok end)
      when is_list(uids) and is_function(fun, 0) do
    validate_fixture_database!()
    uids = Enum.uniq(uids)

    {:ok, :ok} =
      ServiceRadar.Repo.transaction(fn ->
        ServiceRadar.Repo.query!("SET LOCAL lock_timeout = '1s'")
        ServiceRadar.Repo.query!("SET LOCAL statement_timeout = '10s'")

        ServiceRadar.Repo.query!(
          "LOCK TABLE platform.ocsf_devices, platform.device_fleet_ordinals IN ACCESS EXCLUSIVE MODE"
        )

        assert_identity_delete_guard!()
        fun.()
        purge_devices!(uids)
        ServiceRadar.TestSupport.ExposureTransitionCleanup.delete_for_devices!(uids)
        delete_availability_work!(uids)

        ServiceRadar.Repo.query!(
          "ALTER TABLE platform.device_fleet_ordinals DISABLE TRIGGER trg_protect_fleet_identity_delete"
        )

        Enum.each(Enum.chunk_every(uids, 100), fn batch ->
          ServiceRadar.Repo.query!(
            "DELETE FROM platform.device_fleet_ordinals WHERE uid = ANY($1::text[])",
            [batch]
          )

          ServiceRadar.Repo.query!(
            "DELETE FROM platform.ocsf_devices WHERE uid = ANY($1::text[])",
            [batch]
          )
        end)

        ServiceRadar.Repo.query!(
          "ALTER TABLE platform.device_fleet_ordinals ENABLE TRIGGER trg_protect_fleet_identity_delete"
        )

        assert_identity_delete_guard!()

        %{rows: [[0]]} =
          ServiceRadar.Repo.query!(
            "SELECT (SELECT count(*) FROM platform.ocsf_devices WHERE uid = ANY($1::text[])) + " <>
              "(SELECT count(*) FROM platform.device_fleet_ordinals WHERE uid = ANY($1::text[]))",
            [uids]
          )

        :ok
      end)

    :ok
  end

  # Merged availability resolves every device a committing test writes: its transition
  # outbox jobs and invalidation log rows are keyed by device uid, not by foreign key.
  defp delete_availability_work!(uids) do
    ServiceRadar.Repo.query!(
      """
      DELETE FROM platform.oban_jobs
      WHERE worker = 'ServiceRadar.Inventory.Availability.Transitions'
        AND (args -> 'invalidated') ?| $1::text[]
      """,
      [uids]
    )

    ServiceRadar.Repo.query!(
      "DELETE FROM platform.availability_invalidations WHERE device_uid = ANY($1::text[])",
      [uids]
    )
  end

  defp validate_fixture_database! do
    options = ServiceRadar.Repo.config()
    database = Keyword.get(options, :database)
    hostname = Keyword.get(options, :hostname)

    if !(is_binary(database) and is_binary(hostname)),
      do: raise("resolved fixture database destination is required")

    ssl = Keyword.get(options, :ssl, [])
    true = is_list(ssl) and Keyword.get(ssl, :verify) == :verify_peer

    # Ecto consumes :url during configuration. Validate the resolved destination without
    # reconstructing credentials, then check the actual checked-out connection as well.
    url = URI.to_string(%URI{scheme: "postgresql", host: hostname, path: "/" <> database})

    ServiceRadar.DB.TestDatabaseGuard.validate!(url,
      tls_server_name: Keyword.get(ssl, :server_name_indication),
      ssl_mode: "verify-full",
      ca_configured?: Keyword.has_key?(ssl, :cacerts) or Keyword.has_key?(ssl, :cacertfile)
    )

    case ServiceRadar.Repo.query!("SELECT current_database()") do
      %{rows: [[^database]]} -> :ok
      _ -> raise "fixture connection database differs from validated configuration"
    end
  end

  defp assert_identity_delete_guard! do
    %{rows: [["O"]]} =
      ServiceRadar.Repo.query!(
        "SELECT tgenabled::text FROM pg_trigger WHERE tgrelid = 'platform.device_fleet_ordinals'::regclass " <>
          "AND tgname = 'trg_protect_fleet_identity_delete' AND NOT tgisinternal"
      )

    :ok
  end
end
