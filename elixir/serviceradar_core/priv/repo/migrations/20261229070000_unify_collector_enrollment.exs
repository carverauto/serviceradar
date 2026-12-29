defmodule ServiceRadar.Repo.Migrations.UnifyCollectorEnrollment do
  @moduledoc """
  Extends collector packages, managed components, and component certificates for
  unified cluster/edge enrollment and adds `platform.collector_instances` to track
  per-replica runtime identities and broker-observed connectivity.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS #{@prefix}")

    alter table(:collector_packages, prefix: @prefix) do
      add_if_not_exists :deployment_mode, :text, null: false, default: "edge_host"
      add_if_not_exists :attestation_mode, :text, null: false, default: "enrollment_token"
      add_if_not_exists :workload_identity, :text
      add_if_not_exists :metadata, :map, default: %{}
    end

    create_if_not_exists unique_index(:collector_packages, [:workload_identity],
                           name: :collector_packages_unique_workload_identity_index,
                           where: "workload_identity IS NOT NULL",
                           prefix: @prefix
                         )

    alter table(:managed_components, prefix: @prefix) do
      add_if_not_exists :attestation_mode, :text, null: false, default: "host_agent"
    end

    alter table(:component_certificates, prefix: @prefix) do
      add_if_not_exists :instance_id, :text
    end

    create_if_not_exists index(:component_certificates, [:component_id, :instance_id],
                           name: :component_certificates_component_instance_idx,
                           where: "instance_id IS NOT NULL",
                           prefix: @prefix
                         )

    create_if_not_exists table(:collector_instances, primary_key: false, prefix: @prefix) do
      add :id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true

      add :collector_package_id,
          references(:collector_packages,
            column: :id,
            name: "collector_instances_collector_package_id_fkey",
            type: :uuid,
            on_delete: :restrict,
            prefix: @prefix
          ),
          null: false

      add :component_id,
          references(:managed_components,
            column: :component_id,
            name: "collector_instances_component_id_fkey",
            type: :text,
            on_delete: :restrict,
            prefix: @prefix
          ),
          null: false

      add :instance_id, :text, null: false
      add :workload_name, :text, null: false
      add :namespace, :text
      add :node_name, :text
      add :image_digest, :text
      add :generation, :bigint, null: false, default: 1
      add :current_certificate_fingerprint, :text
      add :certificate_expires_at, :utc_datetime_usec
      add :status, :text, null: false, default: "enrolling"
      add :last_enrolled_at, :utc_datetime_usec
      add :last_renewed_at, :utc_datetime_usec
      add :last_seen_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec
      add :revoke_reason, :text

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(:collector_instances, [:collector_package_id, :instance_id],
                           name: :collector_instances_unique_package_instance_index,
                           prefix: @prefix
                         )

    create_if_not_exists index(:collector_instances, [:component_id, :status],
                           name: :collector_instances_component_status_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:collector_instances, [:current_certificate_fingerprint],
                           name: :collector_instances_fingerprint_idx,
                           prefix: @prefix
                         )

    ensure_check_constraint(
      "collector_instances_valid_status",
      "status IN ('enrolling', 'connected', 'stale', 'revoked', 'terminated')"
    )

    ensure_check_constraint(
      "collector_instances_positive_generation",
      "generation >= 1"
    )
  end

  def down do
    drop_if_exists table(:collector_instances, prefix: @prefix)

    drop_if_exists index(:component_certificates, [:component_id, :instance_id],
                     name: :component_certificates_component_instance_idx,
                     prefix: @prefix
                   )

    alter table(:component_certificates, prefix: @prefix) do
      remove_if_exists :instance_id, :text
    end

    alter table(:managed_components, prefix: @prefix) do
      remove_if_exists :attestation_mode, :text
    end

    drop_if_exists unique_index(:collector_packages, [:workload_identity],
                     name: :collector_packages_unique_workload_identity_index,
                     prefix: @prefix
                   )

    alter table(:collector_packages, prefix: @prefix) do
      remove_if_exists :metadata, :map
      remove_if_exists :workload_identity, :text
      remove_if_exists :attestation_mode, :text
      remove_if_exists :deployment_mode, :text
    end
  end

  defp ensure_check_constraint(name, check_expr) do
    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = '#{name}'
          AND conrelid = '#{@prefix}.collector_instances'::regclass
      ) THEN
        ALTER TABLE #{@prefix}.collector_instances
          ADD CONSTRAINT #{name} CHECK (#{check_expr});
      END IF;
    END $$;
    """)
  end
end
