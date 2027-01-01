defmodule ServiceRadar.Accounting.PowerBillingAccount do
  @moduledoc """
  Datacenter kWh energy and peak kW demand billing account scoped to a rack,
  suite, cage, or colocation power feed.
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
    table "power_billing_accounts"
    repo ServiceRadar.Repo
    schema "platform"

    check_constraints do
      check_constraint :scope_kind,
        name: "power_billing_accounts_scope_kind_check",
        message: "must be one of rack, suite, cage, or colocation_feed"

      check_constraint :status,
        name: "power_billing_accounts_status_check",
        message: "must be one of active, suspended, or archived"

      check_constraint :billing_day,
        name: "power_billing_accounts_billing_day_check",
        message: "must be between 1 and 28"

      check_constraint :recipient_emails,
        name: "power_billing_accounts_auto_email_recipients_check",
        message: "must include at least one valid email when auto_email_on_close is enabled"
    end
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      get_by [:id]
    end

    create :create do
      accept [
        :name,
        :customer_name,
        :scope_kind,
        :scope_ref,
        :target_device_uids,
        :commitment_kw,
        :kwh_rate,
        :demand_kw_rate,
        :currency,
        :billing_day,
        :recipient_emails,
        :auto_email_on_close,
        :status,
        :metadata
      ]

      validate {AutoEmailRecipients, []}
    end

    update :update do
      accept [
        :name,
        :customer_name,
        :scope_kind,
        :scope_ref,
        :target_device_uids,
        :commitment_kw,
        :kwh_rate,
        :demand_kw_rate,
        :currency,
        :billing_day,
        :recipient_emails,
        :auto_email_on_close,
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

    attribute :scope_kind, :string do
      allow_nil? false
      default "rack"
      public? true
      constraints match: ~r/^(rack|suite|cage|colocation_feed)$/
    end

    attribute :scope_ref, :string, allow_nil?: false, public?: true

    attribute :target_device_uids, {:array, :string},
      allow_nil?: false,
      default: [],
      public?: true

    attribute :commitment_kw, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :kwh_rate, :decimal, allow_nil?: false, default: Decimal.new("0"), public?: true

    attribute :demand_kw_rate, :decimal,
      allow_nil?: false,
      default: Decimal.new("0"),
      public?: true

    attribute :currency, :string, allow_nil?: false, default: "USD", public?: true

    attribute :billing_day, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1, max: 28
    end

    attribute :recipient_emails, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :auto_email_on_close, :boolean, allow_nil?: false, default: false, public?: true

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
    has_many :periods, ServiceRadar.Accounting.PowerBillingPeriod do
      destination_attribute :power_billing_account_id
    end
  end

  identities do
    identity :unique_name, [:name]
  end
end
