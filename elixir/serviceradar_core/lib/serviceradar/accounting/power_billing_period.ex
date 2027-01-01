defmodule ServiceRadar.Accounting.PowerBillingPeriod do
  @moduledoc """
  Immutable-on-close datacenter power billing period snapshot recording total
  kWh, peak kW demand, phase imbalance percentage, and persisted statement PDF
  metadata.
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
    table "power_billing_periods"
    repo ServiceRadar.Repo
    schema "platform"

    check_constraints do
      check_constraint :status,
        name: "power_billing_periods_status_check",
        message: "must be open or closed"

      check_constraint :period_end,
        name: "power_billing_periods_window_check",
        message: "period_end must be after period_start"
    end
  end

  actions do
    defaults [:read]

    read :by_id do
      get_by [:id]
    end

    read :by_account do
      argument :power_billing_account_id, :uuid, allow_nil?: false
      filter expr(power_billing_account_id == ^arg(:power_billing_account_id))
      prepare build(sort: [period_start: :desc])
    end

    create :create do
      accept [
        :power_billing_account_id,
        :period_start,
        :period_end,
        :status,
        :total_kwh,
        :peak_kw,
        :avg_kw,
        :commitment_kw,
        :overage_kw,
        :phase_imbalance_pct,
        :estimated_amount,
        :observed_bucket_count,
        :expected_bucket_count,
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

    attribute :power_billing_account_id, :uuid, allow_nil?: false, public?: true
    attribute :period_start, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :period_end, :utc_datetime_usec, allow_nil?: false, public?: true

    attribute :status, :string do
      allow_nil? false
      default "open"
      public? true
      constraints match: ~r/^(open|closed)$/
    end

    attribute :total_kwh, :decimal, allow_nil?: false, default: Decimal.new("0"), public?: true
    attribute :peak_kw, :decimal, allow_nil?: false, default: Decimal.new("0"), public?: true
    attribute :avg_kw, :decimal, allow_nil?: false, default: Decimal.new("0"), public?: true

    attribute :commitment_kw, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :overage_kw, :decimal, allow_nil?: false, default: Decimal.new("0"), public?: true

    attribute :phase_imbalance_pct, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :estimated_amount, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :observed_bucket_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :expected_bucket_count, :integer, allow_nil?: false, default: 0, public?: true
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
    belongs_to :power_billing_account, ServiceRadar.Accounting.PowerBillingAccount do
      source_attribute :power_billing_account_id
      define_attribute? false
    end
  end

  identities do
    identity :unique_power_account_window, [:power_billing_account_id, :period_start, :period_end]
  end
end
