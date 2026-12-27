defmodule ServiceRadar.Webhooks.Receipt do
  @moduledoc "Sanitized operational receipt. The event payload lives only in the Events pipeline."
  use Ash.Resource,
    domain: ServiceRadar.Integrations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "webhook_receipts"
    schema "platform"
    repo ServiceRadar.Repo
    migrate? false
  end

  actions do
    defaults [:read]
  end

  policies do
    policy action_type(:read) do
      authorize_if {ServiceRadar.Policies.Checks.ActorHasPermission,
                    permission: "settings.webhooks.deliveries.view"}
    end
  end

  attributes do
    attribute :endpoint_id, :uuid, primary_key?: true, allow_nil?: false
    attribute :delivery_id, :uuid, primary_key?: true, allow_nil?: false
    attribute :event_type, :string, allow_nil?: false
    attribute :result, :string, allow_nil?: false
    attribute :received_at, :utc_datetime_usec, allow_nil?: false
  end
end
