defmodule ServiceRadar.Accounting.BillingAccount do
  @moduledoc """
  Customer or transit 95th-percentile traffic billing account.
  """

  use Ash.Resource,
    domain: ServiceRadar.Accounting,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Accounting.Policies.ChangesAutoEmailConfig
  alias ServiceRadar.Accounting.Validations.AutoEmailRecipients
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "accounting.view"}
  @manage_check {ActorHasPermission, permission: "accounting.manage"}
  @send_check {ActorHasPermission, permission: "accounting.statements.send"}

  postgres do
    table "billing_accounts"
    repo ServiceRadar.Repo
    schema "platform"

    check_constraints do
      check_constraint :calculation_method,
        name: "billing_accounts_calculation_method_check",
        message: "must be one of max_in_out_5m, combined_5m, in_only_5m, or out_only_5m"

      check_constraint :status,
        name: "billing_accounts_status_check",
        message: "must be one of active, suspended, or archived"

      check_constraint :billing_day,
        name: "billing_accounts_billing_day_check",
        message: "must be between 1 and 28"

      check_constraint :commitment_bps,
        name: "billing_accounts_commitment_bps_check",
        message: "must be non-negative"

      check_constraint :recipient_emails,
        name: "billing_accounts_auto_email_recipients_check",
        message: "must include at least one valid email when auto_email_on_close is enabled"
    end
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      get_by [:id]
    end

    read :active do
      filter expr(status == "active")
    end

    create :create do
      accept [
        :name,
        :customer_name,
        :account_type,
        :calculation_method,
        :commitment_bps,
        :currency,
        :rate_per_mbps,
        :billing_day,
        :recipient_emails,
        :auto_email_on_close,
        :notes,
        :status,
        :metadata
      ]

      validate {AutoEmailRecipients, []}
    end

    update :update do
      accept [
        :name,
        :customer_name,
        :account_type,
        :calculation_method,
        :commitment_bps,
        :currency,
        :rate_per_mbps,
        :billing_day,
        :recipient_emails,
        :auto_email_on_close,
        :notes,
        :status,
        :metadata
      ]

      validate {AutoEmailRecipients, []}
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@view_check)
    action_type_with_permission([:create, :update, :destroy], @manage_check)

    policy [action_type([:create, :update]), {ChangesAutoEmailConfig, []}] do
      authorize_if @send_check
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :customer_name, :string, allow_nil?: false, public?: true
    attribute :account_type, :string, allow_nil?: false, default: "transit", public?: true

    attribute :calculation_method, :string do
      allow_nil? false
      default "max_in_out_5m"
      public? true
      constraints match: ~r/^(max_in_out_5m|combined_5m|in_only_5m|out_only_5m)$/
    end

    attribute :commitment_bps, :integer, allow_nil?: false, default: 0, public?: true
    attribute :currency, :string, allow_nil?: false, default: "USD", public?: true

    attribute :rate_per_mbps, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :billing_day, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1, max: 28
    end

    attribute :recipient_emails, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :auto_email_on_close, :boolean, allow_nil?: false, default: false, public?: true
    attribute :notes, :string, public?: true

    attribute :status, :string do
      allow_nil? false
      default "active"
      public? true
      constraints match: ~r/^(active|suspended|archived)$/
    end

    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    has_many :port_members, ServiceRadar.Accounting.BillingPortMember do
      destination_attribute :billing_account_id
    end

    has_many :periods, ServiceRadar.Accounting.BillingPeriod do
      destination_attribute :billing_account_id
    end
  end

  identities do
    identity :unique_name, [:name]
  end
end
