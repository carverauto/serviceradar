defmodule ServiceRadar.Repo.SchemaBootstrapTest do
  @moduledoc """
  Contract for the bootstrap classifier.

  These cases previously existed only against
  `ServiceRadar.Cluster.StartupMigrations.classify_bootstrap_state/2`, which is now a delegate.
  They are asserted here too because this module is the one every entry point calls -- service
  startup, the CI fixture template, and `mix serviceradar.db.migrate` -- so its contract should
  be stated where it lives rather than only where it used to.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.Repo.SchemaBootstrap

  describe "classify_state/2" do
    test "an empty database with no history is a fresh install" do
      assert :empty = SchemaBootstrap.classify_state([], 0)
    end

    test "migration history wins over object count" do
      # A database that recorded any migration is an upgrade, however few platform objects it
      # happens to hold. Baselining over it would overwrite a real schema.
      assert :migrated = SchemaBootstrap.classify_state([20_260_519_162_000], 0)
      assert :migrated = SchemaBootstrap.classify_state([20_260_519_162_000], 42)
    end

    test "platform objects without history fail closed" do
      assert {:ambiguous, %{platform_object_count: 2, migration_versions: []}} =
               SchemaBootstrap.classify_state([], 2)
    end

    test "duplicate and unsorted versions do not change the verdict" do
      # Versions arrive from three separate ledgers, so duplicates are expected.
      assert :migrated =
               SchemaBootstrap.classify_state(
                 [20_260_707_120_000, 20_260_519_162_000, 20_260_707_120_000],
                 0
               )
    end
  end

  describe "migration_ledger_table/1" do
    # Stubs: the helper only reads `repo.config/0`, which needs no started repo.
    defmodule DefaultLedgerRepo do
      def config, do: []
    end

    defmodule AshLedgerRepo do
      def config, do: [migration_source: "ash_schema_migrations"]
    end

    test "defaults to schema_migrations when the repo sets no migration_source" do
      assert SchemaBootstrap.migration_ledger_table(DefaultLedgerRepo) ==
               "platform.schema_migrations"
    end

    test "uses the repo's configured migration_source" do
      # web-ng sets `migration_source: "ash_schema_migrations"` for the shared repo; the
      # baseline must record its marks where that repo's migrator reads (issue #321).
      assert SchemaBootstrap.migration_ledger_table(AshLedgerRepo) ==
               "platform.ash_schema_migrations"
    end
  end

  describe "migration_version_from_file/1" do
    test "reads the version prefix from a migration filename" do
      assert SchemaBootstrap.migration_version_from_file(
               "priv/repo/migrations/20260126120000_move_public_schema_objects_to_platform.exs"
             ) == 20_260_126_120_000
    end
  end

  describe "baseline_versions!/2" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      for version <- [100, 200, 300] do
        File.write!(Path.join(dir, "#{version}_sample.exs"), "")
      end

      %{metadata: %{"included_through" => 300, "migration_versions" => [100, 300]}}
    end

    test "a later merge with an earlier timestamp stays pending", %{
      tmp_dir: path,
      metadata: metadata
    } do
      assert SchemaBootstrap.baseline_versions!(path, metadata) == [100, 300]
    end

    test "rejects missing, duplicate, out-of-order or unknown versions", %{
      tmp_dir: path,
      metadata: metadata
    } do
      for versions <- [nil, [], [100, 200], [100, 100, 300], [200, 100, 300], [100, 250, 300]] do
        assert_raise RuntimeError, ~r/schema baseline/, fn ->
          SchemaBootstrap.baseline_versions!(
            path,
            Map.put(metadata, "migration_versions", versions)
          )
        end
      end
    end
  end

  describe "baseline_metadata!/0" do
    test "the committed baseline declares the fields startup reads" do
      metadata = SchemaBootstrap.baseline_metadata!()

      assert is_integer(metadata["included_through"])
      assert is_binary(metadata["schema_file"])
      assert is_binary(metadata["schema_sha256"])
    end
  end
end
