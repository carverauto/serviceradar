defmodule ServiceRadar.Accounting.BillingPeriod do
  @moduledoc """
  Traffic billing period snapshot.

  Once `status` transitions to `"closed"`, database triggers and Ash policies
  enforce immutability over billing metrics, bucket completeness counts, and
  persisted statement artifact metadata (`statement_artifact_ref`,
  `statement_sha256`).
  """

  use Ash.Resource,
    domain: ServiceRadar.Accounting,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "accounting.view"}
  @manage_check {ActorHasPermission, permission: "accounting.manage"}
  @send_check {ActorHasPermission, permission: "accounting.statements.send"}

  postgres do
    table "billing_periods"
    repo ServiceRadar.Repo
    schema "platform"

    check_constraints do
      check_constraint :status,
        name: "billing_periods_status_check",
        message: "must be open or closed"

      check_constraint :period_end,
        name: "billing_periods_window_check",
        message: "period_end must be after period_start"

      check_constraint :calculation_method,
        name: "billing_periods_calculation_method_check",
        message: "must be one of max_in_out_5m, combined_5m, in_only_5m, or out_only_5m"
    end
  end

  actions do
    defaults [:read]

    read :by_id do
      get_by [:id]
    end

    read :by_account do
      argument :billing_account_id, :uuid, allow_nil?: false
      filter expr(billing_account_id == ^arg(:billing_account_id))
      prepare build(sort: [period_start: :desc])
    end

    create :create do
      accept [
        :billing_account_id,
        :period_start,
        :period_end,
        :status,
        :calculation_method,
        :commitment_bps,
        :p95_in_bps,
        :p95_out_bps,
        :p95_billable_bps,
        :avg_in_bps,
        :avg_out_bps,
        :max_in_bps,
        :max_out_bps,
        :total_in_bytes,
        :total_out_bytes,
        :overage_bps,
        :headroom_bps,
        :estimated_amount,
        :observed_bucket_count,
        :expected_bucket_count,
        :incomplete_bucket_count,
        :statement_artifact_ref,
        :statement_sha256,
        :closed_at,
        :metadata
      ]
    end

    update :record_email_dispatch do
      accept [:email_dispatched_at, :auto_email_dispatched_at]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@view_check)
    action_type_with_permission([:create], @manage_check)
    action_with_permission([:record_email_dispatch], @send_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :billing_account_id, :uuid, allow_nil?: false, public?: true
    attribute :period_start, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :period_end, :utc_datetime_usec, allow_nil?: false, public?: true

    attribute :status, :string do
      allow_nil? false
      default "open"
      public? true
      constraints match: ~r/^(open|closed)$/
    end

    attribute :calculation_method, :string do
      allow_nil? false
      public? true
      constraints match: ~r/^(max_in_out_5m|combined_5m|in_only_5m|out_only_5m)$/
    end

    attribute :commitment_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :p95_in_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :p95_out_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :p95_billable_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :avg_in_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :avg_out_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :max_in_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :max_out_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :total_in_bytes, :integer, allow_nil?: false, default: 0, public?: true
    attribute :total_out_bytes, :integer, allow_nil?: false, default: 0, public?: true
    attribute :overage_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :headroom_bps, :integer, allow_nil?: false, default: 0, public?: true

    attribute :estimated_amount, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :observed_bucket_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :expected_bucket_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :incomplete_bucket_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :statement_artifact_ref, :string, public?: true
    attribute :statement_sha256, :string, public?: true
    attribute :closed_at, :utc_datetime_usec, public?: true
    attribute :email_dispatched_at, :utc_datetime_usec, public?: true
    attribute :auto_email_dispatched_at, :utc_datetime_usec, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :billing_account, ServiceRadar.Accounting.BillingAccount do
      source_attribute :billing_account_id
      define_attribute? false
    end
  end

  identities do
    identity :unique_account_window, [:billing_account_id, :period_start, :period_end]
  end
end
