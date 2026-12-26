defmodule ServiceRadar.Credentials.CredentialVersionPayloadMigrationDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.RemoveCredentialPayloadFromVersionHistory, as: Migration

  @migration_path Path.expand(
                    "../../../priv/repo/migrations/20261226200000_remove_credential_payload_from_version_history.exs",
                    __DIR__
                  )
  @external_resource @migration_path

  Code.require_file(@migration_path)

  # A copy of the real table, so the statement runs against its columns and
  # types without updating rows of other tests.
  setup do
    Repo.query!("""
    CREATE TEMP TABLE migration_network_credential_secret_versions
    (LIKE platform.network_credential_secret_versions INCLUDING DEFAULTS) ON COMMIT DROP
    """)

    :ok
  end

  test "removes only the payload key, only where present, and can run again" do
    created =
      version!("create", %{
        "name" => "example-credential",
        "metadata" => %{"note" => "kept"},
        "encrypted_secret_payload" => "c3ludGhldGlj"
      })

    empty_payload = version!("complete_rotation", %{"encrypted_secret_payload" => nil})
    edited = version!("edit_details", %{"description" => "kept"})
    without_changes = version!("disable_rotation", nil)

    assert run_migration() == 2

    expected = %{
      created => %{"name" => "example-credential", "metadata" => %{"note" => "kept"}},
      empty_payload => %{},
      edited => %{"description" => "kept"},
      without_changes => nil
    }

    assert stored_changes() == expected

    assert run_migration() == 0
    assert stored_changes() == expected
  end

  defp version!(action_name, changes) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO migration_network_credential_secret_versions
        (id, version_action_type, version_action_name, version_source_id, changes)
      VALUES (($1::text)::uuid, $2, $3, gen_random_uuid(), $4::jsonb)
      """,
      [id, if(action_name == "create", do: "create", else: "update"), action_name, changes]
    )

    id
  end

  defp run_migration do
    %Postgrex.Result{num_rows: num_rows} =
      Migration.remove_payload_sql()
      |> String.replace(
        "platform.network_credential_secret_versions",
        "migration_network_credential_secret_versions"
      )
      |> Repo.query!()

    num_rows
  end

  defp stored_changes do
    %Postgrex.Result{rows: rows} =
      Repo.query!("SELECT id::text, changes FROM migration_network_credential_secret_versions")

    Map.new(rows, fn [id, changes] -> {id, changes} end)
  end
end
