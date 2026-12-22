defmodule ServiceRadar.Repo.Migrations.AddDashboardCatalog do
  @moduledoc """
  Dashboard catalog: a folder tree shared by authored dashboards and package
  instances, folder access grants inherited down the tree, folder variables and
  the folder-template flag (add-camera-walls-and-dashboard-catalog, D3/D4).

  Two SQL functions own the recursive walks so every reader runs the same one:

    * `dashboard_folders_granted_to(actor, edit_only)` -- the folders an actor
      reaches through a folder grant on the folder or an ancestor. The walk never
      enters a private folder, so a grant cannot widen past a folder its holder
      could not see. Evaluated once per query as an uncorrelated subquery.
    * `dashboard_folders_visible_to(actor)` -- folders the actor may list:
      owned, public, or reached by a grant.

  A trigger refuses a move that would put a folder under its own descendant;
  moves take one transaction-scoped advisory lock so two concurrent moves cannot
  each pass the check and close a cycle together.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    create table(:dashboard_folders, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)

      add(
        :parent_id,
        references(:dashboard_folders, type: :uuid, prefix: @prefix, on_delete: :restrict)
      )

      add(:name, :text, null: false)
      add(:slug, :text, null: false)
      add(:position, :integer, null: false, default: 0)
      add(:variables, :map, null: false, default: %{})
      add(:visibility, :text, null: false, default: "shared")
      add(:owner_id, references(:ng_users, type: :uuid, prefix: @prefix, on_delete: :nilify_all))
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
    end

    create(
      constraint(:dashboard_folders, :dashboard_folders_visibility_check,
        check: "visibility IN ('private', 'shared', 'public')",
        prefix: @prefix
      )
    )

    create(
      constraint(:dashboard_folders, :dashboard_folders_variables_object_check,
        check: "jsonb_typeof(variables) = 'object'",
        prefix: @prefix
      )
    )

    create(
      constraint(:dashboard_folders, :dashboard_folders_not_own_parent_check,
        check: "parent_id IS NULL OR parent_id <> id",
        prefix: @prefix
      )
    )

    create(
      unique_index(:dashboard_folders, [:parent_id, :slug],
        name: :dashboard_folders_parent_slug_idx,
        prefix: @prefix,
        where: "parent_id IS NOT NULL"
      )
    )

    create(
      unique_index(:dashboard_folders, [:slug],
        name: :dashboard_folders_root_slug_idx,
        prefix: @prefix,
        where: "parent_id IS NULL"
      )
    )

    create(
      index(:dashboard_folders, [:parent_id, :position, :name],
        name: :dashboard_folders_parent_position_idx,
        prefix: @prefix
      )
    )

    create table(:dashboard_folder_access_grants, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)

      add(
        :folder_id,
        references(:dashboard_folders, type: :uuid, prefix: @prefix, on_delete: :delete_all),
        null: false
      )

      add(:subject_type, :text, null: false)
      add(:subject_user_id, references(:ng_users, type: :uuid, prefix: @prefix, on_delete: :delete_all))
      add(:subject_group_id, references(:user_groups, type: :uuid, prefix: @prefix, on_delete: :delete_all))
      add(:access, :text, null: false, default: "view")
      add(:granted_by_id, references(:ng_users, type: :uuid, prefix: @prefix, on_delete: :nilify_all))
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("(now() AT TIME ZONE 'utc')"))
    end

    create(
      constraint(:dashboard_folder_access_grants, :dashboard_folder_access_grants_subject_check,
        check: """
        (subject_type = 'user' AND subject_user_id IS NOT NULL AND subject_group_id IS NULL)
        OR (subject_type = 'group' AND subject_group_id IS NOT NULL AND subject_user_id IS NULL)
        """,
        prefix: @prefix
      )
    )

    create(
      constraint(:dashboard_folder_access_grants, :dashboard_folder_access_grants_access_check,
        check: "access IN ('view', 'edit')",
        prefix: @prefix
      )
    )

    create(
      unique_index(:dashboard_folder_access_grants, [:folder_id, :subject_user_id],
        name: :dashboard_folder_access_grants_unique_user_idx,
        prefix: @prefix,
        where: "subject_type = 'user' AND subject_user_id IS NOT NULL"
      )
    )

    create(
      unique_index(:dashboard_folder_access_grants, [:folder_id, :subject_group_id],
        name: :dashboard_folder_access_grants_unique_group_idx,
        prefix: @prefix,
        where: "subject_type = 'group' AND subject_group_id IS NOT NULL"
      )
    )

    create(
      index(:dashboard_folder_access_grants, [:subject_user_id],
        name: :dashboard_folder_access_grants_user_idx,
        prefix: @prefix
      )
    )

    create(
      index(:dashboard_folder_access_grants, [:subject_group_id],
        name: :dashboard_folder_access_grants_group_idx,
        prefix: @prefix
      )
    )

    for table <- [:authored_dashboards, :dashboard_instances] do
      alter table(table, prefix: @prefix) do
        add(
          :folder_id,
          references(:dashboard_folders,
            type: :uuid,
            prefix: @prefix,
            on_delete: :restrict,
            name: :"#{table}_folder_id_fkey"
          )
        )
      end

      create(index(table, [:folder_id], name: :"#{table}_folder_idx", prefix: @prefix))
    end

    alter table(:authored_dashboards, prefix: @prefix) do
      add(:folder_template, :boolean, null: false, default: false)
    end

    create_version_table(:dashboard_folder_versions)
    create_version_table(:dashboard_folder_access_grant_versions)

    execute("""
    CREATE FUNCTION #{@prefix}.dashboard_folders_granted_to(p_actor uuid, p_edit_only boolean)
    RETURNS SETOF uuid
    LANGUAGE sql STABLE
    AS $$
      WITH RECURSIVE granted(id) AS (
        SELECT g.folder_id
        FROM #{@prefix}.dashboard_folder_access_grants g
        JOIN #{@prefix}.dashboard_folders f ON f.id = g.folder_id
        WHERE f.visibility <> 'private'
          AND (NOT p_edit_only OR g.access = 'edit')
          AND (
            (g.subject_type = 'user' AND g.subject_user_id = p_actor)
            OR (
              g.subject_type = 'group'
              AND EXISTS (
                SELECT 1
                FROM #{@prefix}.user_group_memberships m
                WHERE m.group_id = g.subject_group_id AND m.user_id = p_actor
              )
            )
          )
        UNION
        SELECT child.id
        FROM #{@prefix}.dashboard_folders child
        JOIN granted ON child.parent_id = granted.id
        WHERE child.visibility <> 'private'
      )
      SELECT id FROM granted
    $$
    """)

    execute("""
    CREATE FUNCTION #{@prefix}.dashboard_folders_visible_to(p_actor uuid)
    RETURNS SETOF uuid
    LANGUAGE sql STABLE
    AS $$
      SELECT f.id
      FROM #{@prefix}.dashboard_folders f
      WHERE f.owner_id = p_actor
         OR f.visibility = 'public'
      UNION
      SELECT #{@prefix}.dashboard_folders_granted_to(p_actor, false)
    $$
    """)

    execute("""
    CREATE FUNCTION #{@prefix}.dashboard_folders_guard_cycle()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      IF NEW.parent_id IS NULL OR NEW.parent_id IS NOT DISTINCT FROM OLD.parent_id THEN
        RETURN NEW;
      END IF;

      PERFORM pg_advisory_xact_lock(hashtext('platform.dashboard_folders.parent_id'));

      IF EXISTS (
        WITH RECURSIVE up(id, parent_id) AS (
          SELECT f.id, f.parent_id FROM #{@prefix}.dashboard_folders f WHERE f.id = NEW.parent_id
          UNION
          SELECT p.id, p.parent_id
          FROM #{@prefix}.dashboard_folders p
          JOIN up ON p.id = up.parent_id
        )
        SELECT 1 FROM up WHERE up.id = NEW.id
      ) THEN
        RAISE EXCEPTION 'dashboard folder % cannot be moved under its own descendant', NEW.id
          USING ERRCODE = 'check_violation', CONSTRAINT = 'dashboard_folders_no_cycle';
      END IF;

      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER dashboard_folders_guard_cycle
    BEFORE UPDATE OF parent_id ON #{@prefix}.dashboard_folders
    FOR EACH ROW EXECUTE FUNCTION #{@prefix}.dashboard_folders_guard_cycle()
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS dashboard_folders_guard_cycle ON #{@prefix}.dashboard_folders")
    execute("DROP FUNCTION IF EXISTS #{@prefix}.dashboard_folders_guard_cycle()")
    execute("DROP FUNCTION IF EXISTS #{@prefix}.dashboard_folders_visible_to(uuid)")
    execute("DROP FUNCTION IF EXISTS #{@prefix}.dashboard_folders_granted_to(uuid, boolean)")

    drop_if_exists(table(:dashboard_folder_access_grant_versions, prefix: @prefix))
    drop_if_exists(table(:dashboard_folder_versions, prefix: @prefix))

    alter table(:authored_dashboards, prefix: @prefix) do
      remove(:folder_template)
    end

    for table <- [:authored_dashboards, :dashboard_instances] do
      drop_if_exists(index(table, [:folder_id], name: :"#{table}_folder_idx", prefix: @prefix))

      alter table(table, prefix: @prefix) do
        remove(:folder_id)
      end
    end

    drop(table(:dashboard_folder_access_grants, prefix: @prefix))
    drop(table(:dashboard_folders, prefix: @prefix))
  end

  # History outlives its source row, as for the instance grant history
  # (20260905130000_preserve_dashboard_access_history), so no source foreign key.
  defp create_version_table(table) do
    create table(table, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false, default: %{})
      add(:version_source_id, :uuid, null: false)
      add(:changes, :map)

      add(:version_inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:version_updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(table, [:version_source_id], name: :"#{table}_source_idx", prefix: @prefix))
  end
end
