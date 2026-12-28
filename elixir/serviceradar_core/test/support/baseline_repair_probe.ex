defmodule ServiceRadar.TestSupport.BaselineRepairProbe do
  @moduledoc false

  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.SchemaBootstrap

  @relations ~w(deleted_device_sightings bgp_observation_receipts telemetry_writer_settings
                alerts_fire_key_unique_idx ansible_weekly_delegations webhook_endpoints
                webhook_group_times webhook_receipts)

  def missing do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT name
        FROM unnest($1::text[]) AS relation(name)
        WHERE to_regclass('platform.' || name) IS NULL
        ORDER BY name
        """,
        [@relations]
      )

    Enum.map(rows, &hd/1)
  end

  def upgrade! do
    path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")
    :empty = SchemaBootstrap.classify(Repo)
    :ok = SchemaBootstrap.apply_baseline!(Repo, path)
    SchemaBootstrap.sync_migration_ledgers!(Repo)

    # Reproduce the earlier bootstrap: every filename through the high-water
    # mark was counted even if it had landed after the snapshot was taken.
    metadata = SchemaBootstrap.baseline_metadata!()

    credited =
      path
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(&SchemaBootstrap.migration_version_from_file/1)
      |> Enum.filter(&(&1 <= metadata["included_through"]))
      |> Kernel.--(metadata["migration_versions"])
      |> Enum.sort()

    Repo.query!(
      """
      INSERT INTO platform.schema_migrations (version, inserted_at)
      SELECT version, now() FROM unnest($1::bigint[]) AS missing(version)
      """,
      [credited]
    )

    SchemaBootstrap.sync_migration_ledgers!(Repo)
    before = missing()
    applied = Ecto.Migrator.run(Repo, :up, all: true)
    SchemaBootstrap.sync_migration_ledgers!(Repo)

    %{
      credited: credited,
      missing_before: before,
      missing_after: missing(),
      applied: applied,
      repeated: Ecto.Migrator.run(Repo, :up, all: true)
    }
  end
end
