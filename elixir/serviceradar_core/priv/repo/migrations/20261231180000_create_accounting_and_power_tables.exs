defmodule ServiceRadar.Repo.Migrations.CreateAccountingAndPowerTables do
  @moduledoc """
  Creates control-plane tables for traffic accounting (95th-percentile billing),
  backbone capacity groups, datacenter power topology/billing, and immutable
  statement PDF artifacts inside the `platform` schema.

  Closed billing periods (`status = 'closed'`) are protected by database
  triggers so finalized billing figures, completeness audit counts, and PDF
  artifact references/digests remain immutable.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    create_if_not_exists table(:billing_accounts, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:name, :text, null: false)
      add(:customer_name, :text, null: false)
      add(:account_type, :text, null: false, default: "transit")
      add(:calculation_method, :text, null: false, default: "max_in_out_5m")
      add(:commitment_bps, :bigint, null: false, default: 0)
      add(:currency, :text, null: false, default: "USD")
      add(:rate_per_mbps, :decimal, precision: 14, scale: 6, null: false, default: 0)
      add(:billing_day, :integer, null: false, default: 1)
      add(:recipient_emails, {:array, :text}, null: false, default: [])
      add(:auto_email_on_close, :boolean, null: false, default: false)
      add(:notes, :text)
      add(:status, :text, null: false, default: "active")
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:billing_accounts, [:name], prefix: @prefix, name: :billing_accounts_name_idx)
    )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_accounts_calculation_method_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_accounts
          ADD CONSTRAINT billing_accounts_calculation_method_check
          CHECK (calculation_method IN ('max_in_out_5m', 'combined_5m', 'in_only_5m', 'out_only_5m'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_accounts_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_accounts
          ADD CONSTRAINT billing_accounts_status_check
          CHECK (status IN ('active', 'suspended', 'archived'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_accounts_billing_day_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_accounts
          ADD CONSTRAINT billing_accounts_billing_day_check
          CHECK (billing_day >= 1 AND billing_day <= 28);
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_accounts_commitment_bps_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_accounts
          ADD CONSTRAINT billing_accounts_commitment_bps_check
          CHECK (commitment_bps >= 0);
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_accounts_auto_email_recipients_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_accounts
          ADD CONSTRAINT billing_accounts_auto_email_recipients_check
          CHECK (NOT auto_email_on_close OR COALESCE(array_length(recipient_emails, 1), 0) > 0);
      END IF;
    END $$;
    """)

    create_if_not_exists table(:billing_port_members, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))

      add(
        :billing_account_id,
        references(:billing_accounts, type: :uuid, on_delete: :delete_all, prefix: @prefix),
        null: false
      )

      add(:device_uid, :text, null: false)
      add(:interface_uid, :text, null: false)
      add(:if_index, :integer)
      add(:label, :text)
      add(:capacity_bps, :bigint)
      add(:active, :boolean, null: false, default: true)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:billing_port_members, [:billing_account_id, :device_uid, :interface_uid],
        prefix: @prefix,
        name: :billing_port_members_account_port_idx
      )
    )

    create_if_not_exists(
      index(:billing_port_members, [:device_uid, :interface_uid],
        prefix: @prefix,
        name: :billing_port_members_device_interface_idx
      )
    )

    create_if_not_exists table(:statement_artifacts, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:artifact_ref, :text, null: false)
      add(:content_type, :text, null: false, default: "application/pdf")
      add(:sha256, :text, null: false)
      add(:byte_size, :bigint, null: false)
      add(:bytes, :binary, null: false)
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:statement_artifacts, [:artifact_ref],
        prefix: @prefix,
        name: :statement_artifacts_ref_idx
      )
    )

    create_if_not_exists table(:billing_periods, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))

      add(
        :billing_account_id,
        references(:billing_accounts, type: :uuid, on_delete: :restrict, prefix: @prefix),
        null: false
      )

      add(:period_start, :utc_datetime_usec, null: false)
      add(:period_end, :utc_datetime_usec, null: false)
      add(:status, :text, null: false, default: "open")
      add(:calculation_method, :text, null: false)
      add(:commitment_bps, :bigint, null: false, default: 0)
      add(:p95_in_bps, :bigint, null: false, default: 0)
      add(:p95_out_bps, :bigint, null: false, default: 0)
      add(:p95_billable_bps, :bigint, null: false, default: 0)
      add(:avg_in_bps, :bigint, null: false, default: 0)
      add(:avg_out_bps, :bigint, null: false, default: 0)
      add(:max_in_bps, :bigint, null: false, default: 0)
      add(:max_out_bps, :bigint, null: false, default: 0)
      add(:total_in_bytes, :bigint, null: false, default: 0)
      add(:total_out_bytes, :bigint, null: false, default: 0)
      add(:overage_bps, :bigint, null: false, default: 0)
      add(:headroom_bps, :bigint, null: false, default: 0)
      add(:estimated_amount, :decimal, precision: 18, scale: 4, null: false, default: 0)
      add(:observed_bucket_count, :integer, null: false, default: 0)
      add(:expected_bucket_count, :integer, null: false, default: 0)
      add(:incomplete_bucket_count, :integer, null: false, default: 0)
      add(:statement_artifact_ref, :text)
      add(:statement_sha256, :text)
      add(:closed_at, :utc_datetime_usec)
      add(:email_dispatched_at, :utc_datetime_usec)
      add(:auto_email_dispatched_at, :utc_datetime_usec)
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:billing_periods, [:billing_account_id, :period_start, :period_end],
        prefix: @prefix,
        name: :billing_periods_account_window_idx
      )
    )

    create_if_not_exists(
      index(:billing_periods, [:overage_bps],
        prefix: @prefix,
        name: :billing_periods_overage_bps_idx
      )
    )

    create_if_not_exists(
      index(:billing_periods, [:period_start],
        prefix: @prefix,
        name: :billing_periods_period_start_idx
      )
    )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_periods_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_periods
          ADD CONSTRAINT billing_periods_status_check
          CHECK (status IN ('open', 'closed'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_periods_window_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_periods
          ADD CONSTRAINT billing_periods_window_check
          CHECK (period_end > period_start);
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'billing_periods_calculation_method_check'
      ) THEN
        ALTER TABLE #{@prefix}.billing_periods
          ADD CONSTRAINT billing_periods_calculation_method_check
          CHECK (calculation_method IN ('max_in_out_5m', 'combined_5m', 'in_only_5m', 'out_only_5m'));
      END IF;
    END $$;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.prevent_closed_billing_period_mutation()
    RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'DELETE' AND OLD.status = 'closed' THEN
        RAISE EXCEPTION 'closed billing period % is immutable', OLD.id;
      END IF;

      IF TG_OP = 'UPDATE' AND OLD.status = 'closed' THEN
        IF NEW.id IS DISTINCT FROM OLD.id
          OR NEW.status IS DISTINCT FROM OLD.status
          OR NEW.billing_account_id IS DISTINCT FROM OLD.billing_account_id
          OR NEW.period_start IS DISTINCT FROM OLD.period_start
          OR NEW.period_end IS DISTINCT FROM OLD.period_end
          OR NEW.calculation_method IS DISTINCT FROM OLD.calculation_method
          OR NEW.commitment_bps IS DISTINCT FROM OLD.commitment_bps
          OR NEW.p95_in_bps IS DISTINCT FROM OLD.p95_in_bps
          OR NEW.p95_out_bps IS DISTINCT FROM OLD.p95_out_bps
          OR NEW.p95_billable_bps IS DISTINCT FROM OLD.p95_billable_bps
          OR NEW.avg_in_bps IS DISTINCT FROM OLD.avg_in_bps
          OR NEW.avg_out_bps IS DISTINCT FROM OLD.avg_out_bps
          OR NEW.max_in_bps IS DISTINCT FROM OLD.max_in_bps
          OR NEW.max_out_bps IS DISTINCT FROM OLD.max_out_bps
          OR NEW.total_in_bytes IS DISTINCT FROM OLD.total_in_bytes
          OR NEW.total_out_bytes IS DISTINCT FROM OLD.total_out_bytes
          OR NEW.overage_bps IS DISTINCT FROM OLD.overage_bps
          OR NEW.headroom_bps IS DISTINCT FROM OLD.headroom_bps
          OR NEW.estimated_amount IS DISTINCT FROM OLD.estimated_amount
          OR NEW.observed_bucket_count IS DISTINCT FROM OLD.observed_bucket_count
          OR NEW.expected_bucket_count IS DISTINCT FROM OLD.expected_bucket_count
          OR NEW.incomplete_bucket_count IS DISTINCT FROM OLD.incomplete_bucket_count
          OR NEW.statement_artifact_ref IS DISTINCT FROM OLD.statement_artifact_ref
          OR NEW.statement_sha256 IS DISTINCT FROM OLD.statement_sha256
          OR NEW.closed_at IS DISTINCT FROM OLD.closed_at
          OR NEW.metadata IS DISTINCT FROM OLD.metadata
          OR NEW.inserted_at IS DISTINCT FROM OLD.inserted_at
        THEN
          RAISE EXCEPTION 'closed billing period % is immutable', OLD.id;
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("DROP TRIGGER IF EXISTS billing_periods_immutable_trg ON #{@prefix}.billing_periods")

    execute("""
    CREATE TRIGGER billing_periods_immutable_trg
      BEFORE UPDATE OR DELETE ON #{@prefix}.billing_periods
      FOR EACH ROW EXECUTE FUNCTION #{@prefix}.prevent_closed_billing_period_mutation();
    """)

    create_if_not_exists table(:backbone_capacity_groups, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:name, :text, null: false)
      add(:description, :text)
      add(:members, :map, null: false, default: %{})
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:backbone_capacity_groups, [:name],
        prefix: @prefix,
        name: :backbone_capacity_groups_name_idx
      )
    )

    create_if_not_exists table(:power_topology_edges, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:source_uid, :text, null: false)
      add(:source_kind, :text, null: false)
      add(:source_label, :text)
      add(:target_uid, :text, null: false)
      add(:target_kind, :text, null: false)
      add(:target_label, :text)
      add(:phase, :text)
      add(:feed, :text)
      add(:rated_kw, :decimal, precision: 12, scale: 3)
      add(:rated_amps, :decimal, precision: 12, scale: 3)
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:power_topology_edges, [:source_uid, :target_uid, :phase, :feed],
        prefix: @prefix,
        name: :power_topology_edges_src_tgt_phase_feed_idx,
        nulls_distinct: false
      )
    )

    create_if_not_exists(
      index(:power_topology_edges, [:source_uid],
        prefix: @prefix,
        name: :power_topology_edges_source_idx
      )
    )

    create_if_not_exists(
      index(:power_topology_edges, [:target_uid],
        prefix: @prefix,
        name: :power_topology_edges_target_idx
      )
    )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_topology_edges_source_kind_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_topology_edges
          ADD CONSTRAINT power_topology_edges_source_kind_check
          CHECK (source_kind IN ('utility_meter', 'ups', 'ats', 'busway', 'rpp', 'pdu', 'rack_outlet', 'device'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_topology_edges_target_kind_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_topology_edges
          ADD CONSTRAINT power_topology_edges_target_kind_check
          CHECK (target_kind IN ('utility_meter', 'ups', 'ats', 'busway', 'rpp', 'pdu', 'rack_outlet', 'device'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_topology_edges_no_self_loop_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_topology_edges
          ADD CONSTRAINT power_topology_edges_no_self_loop_check
          CHECK (source_uid <> target_uid);
      END IF;
    END $$;
    """)

    create_if_not_exists table(:power_billing_accounts, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:name, :text, null: false)
      add(:customer_name, :text, null: false)
      add(:scope_kind, :text, null: false, default: "rack")
      add(:scope_ref, :text, null: false)
      add(:target_device_uids, {:array, :text}, null: false, default: [])
      add(:commitment_kw, :decimal, precision: 12, scale: 3, null: false, default: 0)
      add(:kwh_rate, :decimal, precision: 14, scale: 6, null: false, default: 0)
      add(:demand_kw_rate, :decimal, precision: 14, scale: 6, null: false, default: 0)
      add(:currency, :text, null: false, default: "USD")
      add(:billing_day, :integer, null: false, default: 1)
      add(:recipient_emails, {:array, :text}, null: false, default: [])
      add(:auto_email_on_close, :boolean, null: false, default: false)
      add(:status, :text, null: false, default: "active")
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:power_billing_accounts, [:name],
        prefix: @prefix,
        name: :power_billing_accounts_name_idx
      )
    )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_accounts_scope_kind_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_accounts
          ADD CONSTRAINT power_billing_accounts_scope_kind_check
          CHECK (scope_kind IN ('rack', 'suite', 'cage', 'colocation_feed'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_accounts_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_accounts
          ADD CONSTRAINT power_billing_accounts_status_check
          CHECK (status IN ('active', 'suspended', 'archived'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_accounts_billing_day_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_accounts
          ADD CONSTRAINT power_billing_accounts_billing_day_check
          CHECK (billing_day >= 1 AND billing_day <= 28);
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_accounts_auto_email_recipients_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_accounts
          ADD CONSTRAINT power_billing_accounts_auto_email_recipients_check
          CHECK (NOT auto_email_on_close OR COALESCE(array_length(recipient_emails, 1), 0) > 0);
      END IF;
    END $$;
    """)

    create_if_not_exists table(:power_billing_periods, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))

      add(
        :power_billing_account_id,
        references(:power_billing_accounts, type: :uuid, on_delete: :restrict, prefix: @prefix),
        null: false
      )

      add(:period_start, :utc_datetime_usec, null: false)
      add(:period_end, :utc_datetime_usec, null: false)
      add(:status, :text, null: false, default: "open")
      add(:total_kwh, :decimal, precision: 18, scale: 4, null: false, default: 0)
      add(:peak_kw, :decimal, precision: 12, scale: 3, null: false, default: 0)
      add(:avg_kw, :decimal, precision: 12, scale: 3, null: false, default: 0)
      add(:commitment_kw, :decimal, precision: 12, scale: 3, null: false, default: 0)
      add(:overage_kw, :decimal, precision: 12, scale: 3, null: false, default: 0)
      add(:phase_imbalance_pct, :decimal, precision: 8, scale: 3, null: false, default: 0)
      add(:estimated_amount, :decimal, precision: 18, scale: 4, null: false, default: 0)
      add(:observed_bucket_count, :integer, null: false, default: 0)
      add(:expected_bucket_count, :integer, null: false, default: 0)
      add(:statement_artifact_ref, :text)
      add(:statement_sha256, :text)
      add(:closed_at, :utc_datetime_usec)
      add(:email_dispatched_at, :utc_datetime_usec)
      add(:auto_email_dispatched_at, :utc_datetime_usec)
      add(:metadata, :map, null: false, default: %{})
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:power_billing_periods, [:power_billing_account_id, :period_start, :period_end],
        prefix: @prefix,
        name: :power_billing_periods_account_window_idx
      )
    )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_periods_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_periods
          ADD CONSTRAINT power_billing_periods_status_check
          CHECK (status IN ('open', 'closed'));
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'power_billing_periods_window_check'
      ) THEN
        ALTER TABLE #{@prefix}.power_billing_periods
          ADD CONSTRAINT power_billing_periods_window_check
          CHECK (period_end > period_start);
      END IF;
    END $$;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.prevent_closed_power_billing_period_mutation()
    RETURNS trigger AS $$
    BEGIN
      IF TG_OP = 'DELETE' AND OLD.status = 'closed' THEN
        RAISE EXCEPTION 'closed power billing period % is immutable', OLD.id;
      END IF;

      IF TG_OP = 'UPDATE' AND OLD.status = 'closed' THEN
        IF NEW.id IS DISTINCT FROM OLD.id
          OR NEW.status IS DISTINCT FROM OLD.status
          OR NEW.power_billing_account_id IS DISTINCT FROM OLD.power_billing_account_id
          OR NEW.period_start IS DISTINCT FROM OLD.period_start
          OR NEW.period_end IS DISTINCT FROM OLD.period_end
          OR NEW.total_kwh IS DISTINCT FROM OLD.total_kwh
          OR NEW.peak_kw IS DISTINCT FROM OLD.peak_kw
          OR NEW.avg_kw IS DISTINCT FROM OLD.avg_kw
          OR NEW.commitment_kw IS DISTINCT FROM OLD.commitment_kw
          OR NEW.overage_kw IS DISTINCT FROM OLD.overage_kw
          OR NEW.phase_imbalance_pct IS DISTINCT FROM OLD.phase_imbalance_pct
          OR NEW.estimated_amount IS DISTINCT FROM OLD.estimated_amount
          OR NEW.observed_bucket_count IS DISTINCT FROM OLD.observed_bucket_count
          OR NEW.expected_bucket_count IS DISTINCT FROM OLD.expected_bucket_count
          OR NEW.statement_artifact_ref IS DISTINCT FROM OLD.statement_artifact_ref
          OR NEW.statement_sha256 IS DISTINCT FROM OLD.statement_sha256
          OR NEW.closed_at IS DISTINCT FROM OLD.closed_at
          OR NEW.metadata IS DISTINCT FROM OLD.metadata
          OR NEW.inserted_at IS DISTINCT FROM OLD.inserted_at
        THEN
          RAISE EXCEPTION 'closed power billing period % is immutable', OLD.id;
        END IF;
      END IF;

      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute(
      "DROP TRIGGER IF EXISTS power_billing_periods_immutable_trg ON #{@prefix}.power_billing_periods"
    )

    execute("""
    CREATE TRIGGER power_billing_periods_immutable_trg
      BEFORE UPDATE OR DELETE ON #{@prefix}.power_billing_periods
      FOR EACH ROW EXECUTE FUNCTION #{@prefix}.prevent_closed_power_billing_period_mutation();
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.prevent_statement_artifact_mutation()
    RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'statement artifact % is immutable', OLD.artifact_ref;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute(
      "DROP TRIGGER IF EXISTS statement_artifacts_immutable_trg ON #{@prefix}.statement_artifacts"
    )

    execute("""
    CREATE TRIGGER statement_artifacts_immutable_trg
      BEFORE UPDATE OR DELETE ON #{@prefix}.statement_artifacts
      FOR EACH ROW EXECUTE FUNCTION #{@prefix}.prevent_statement_artifact_mutation();
    """)
  end

  def down do
    execute(
      "DROP TRIGGER IF EXISTS statement_artifacts_immutable_trg ON #{@prefix}.statement_artifacts"
    )

    execute("DROP FUNCTION IF EXISTS #{@prefix}.prevent_statement_artifact_mutation()")

    execute(
      "DROP TRIGGER IF EXISTS power_billing_periods_immutable_trg ON #{@prefix}.power_billing_periods"
    )

    execute("DROP FUNCTION IF EXISTS #{@prefix}.prevent_closed_power_billing_period_mutation()")

    execute("DROP TRIGGER IF EXISTS billing_periods_immutable_trg ON #{@prefix}.billing_periods")
    execute("DROP FUNCTION IF EXISTS #{@prefix}.prevent_closed_billing_period_mutation()")

    drop_if_exists(table(:power_billing_periods, prefix: @prefix))
    drop_if_exists(table(:power_billing_accounts, prefix: @prefix))
    drop_if_exists(table(:power_topology_edges, prefix: @prefix))
    drop_if_exists(table(:backbone_capacity_groups, prefix: @prefix))
    drop_if_exists(table(:billing_periods, prefix: @prefix))
    drop_if_exists(table(:statement_artifacts, prefix: @prefix))
    drop_if_exists(table(:billing_port_members, prefix: @prefix))
    drop_if_exists(table(:billing_accounts, prefix: @prefix))
  end
end
