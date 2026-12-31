defmodule ServiceRadar.Repo.Migrations.AddSysmonProfileCgroupControls do
  use Ecto.Migration

  @prefix "platform"

  def up do
    alter table(:sysmon_profiles, prefix: @prefix) do
      add :collect_cgroups, :boolean, null: false, default: false
      add :cgroup_roots, {:array, :string}, null: false, default: []
      add :cgroup_include, {:array, :string}, null: false, default: []
      add :cgroup_exclude, {:array, :string}, null: false, default: []
      add :cgroup_limit, :integer, null: false, default: 32
    end

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}'
          AND t.relname = 'sysmon_profiles'
          AND c.conname = 'sysmon_profiles_cgroup_limit_check'
      ) THEN
        ALTER TABLE #{@prefix}.sysmon_profiles
          ADD CONSTRAINT sysmon_profiles_cgroup_limit_check CHECK (cgroup_limit BETWEEN 1 AND 128);
      END IF;
    END $$;
    """)
  end

  def down do
    execute("""
    ALTER TABLE #{@prefix}.sysmon_profiles
      DROP CONSTRAINT IF EXISTS sysmon_profiles_cgroup_limit_check
    """)

    alter table(:sysmon_profiles, prefix: @prefix) do
      remove :cgroup_limit
      remove :cgroup_exclude
      remove :cgroup_include
      remove :cgroup_roots
      remove :collect_cgroups
    end
  end
end
