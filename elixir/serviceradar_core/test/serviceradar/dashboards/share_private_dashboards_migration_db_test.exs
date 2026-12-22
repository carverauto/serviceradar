defmodule ServiceRadar.Dashboards.SharePrivateDashboardsMigrationDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Repo
  alias ServiceRadar.Repo.Migrations.SharePrivateDashboardsWithGrants, as: Migration

  @migration_path Path.expand(
                    "../../../priv/repo/migrations/20261221400000_share_private_dashboards_with_grants.exs",
                    __DIR__
                  )
  @external_resource @migration_path

  Code.require_file(@migration_path)

  # Copies of the real tables, so the statement runs against their columns,
  # defaults and NOT NULL constraints without updating rows of other tests.
  @tables ~w(authored_dashboards dashboard_access_grants authored_dashboard_versions)

  @actor_id "system:private_dashboard_migration"

  setup do
    for table <- @tables do
      Repo.query!("""
      CREATE TEMP TABLE migration_#{table}
      (LIKE platform.#{table} INCLUDING DEFAULTS) ON COMMIT DROP
      """)
    end

    :ok
  end

  test "shares only private dashboards with a grant, and records it in their history" do
    private_user_only = dashboard!("private")
    private_group_only = dashboard!("private")
    private_several = dashboard!("private")
    private_ungranted = dashboard!("private")
    shared_granted = dashboard!("shared")
    public_granted = dashboard!("public")

    grant!(private_user_only, "user")
    grant!(private_group_only, "group")
    grant!(private_several, "group")
    grant!(private_several, "user")
    grant!(private_several, "user")
    grant!(shared_granted, "user")
    grant!(public_granted, "group")

    before = updated_at(private_group_only)
    run_migration()

    for id <- [private_user_only, private_group_only, private_several] do
      assert visibility(id) == "shared"
    end

    assert visibility(private_ungranted) == "private"
    assert visibility(shared_granted) == "shared"
    assert visibility(public_granted) == "public"
    assert updated_at(private_group_only) == before

    expected_history =
      Enum.sort(
        for id <- [private_user_only, private_group_only, private_several] do
          [id, "update", %{"visibility" => "shared"}, "system", @actor_id, @actor_id]
        end
      )

    assert history() == expected_history

    run_migration()
    assert history() == expected_history
  end

  defp dashboard!(visibility) do
    id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO migration_authored_dashboards (id, dashboard_ref, title, visibility, updated_at)
      VALUES (($1::text)::uuid, $2, 'Synthetic dashboard', $3, '2026-01-02 03:04:05')
      """,
      [id, 1_000_000 + :erlang.phash2(id, 8_999_999), visibility]
    )

    id
  end

  defp grant!(dashboard_id, subject_type) do
    Repo.query!(
      """
      INSERT INTO migration_dashboard_access_grants (dashboard_id, subject_type)
      VALUES (($1::text)::uuid, $2)
      """,
      [dashboard_id, subject_type]
    )
  end

  defp run_migration do
    @tables
    |> Enum.reduce(Migration.share_sql(), fn table, sql ->
      String.replace(sql, "platform.#{table}", "migration_#{table}")
    end)
    |> Repo.query!()
  end

  defp visibility(id), do: dashboard_value(id, "visibility")
  defp updated_at(id), do: dashboard_value(id, "updated_at")

  defp dashboard_value(id, column) do
    %{rows: [[value]]} =
      Repo.query!(
        "SELECT #{column} FROM migration_authored_dashboards WHERE id = ($1::text)::uuid",
        [id]
      )

    value
  end

  defp history do
    %{rows: rows} =
      Repo.query!("""
      SELECT version_source_id::text, version_action_type, changes, actor ->> 'role', actor ->> 'id', actor_id
      FROM migration_authored_dashboard_versions
      """)

    Enum.sort(rows)
  end
end
