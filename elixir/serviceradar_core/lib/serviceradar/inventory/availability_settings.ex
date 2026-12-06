defmodule ServiceRadar.Inventory.AvailabilitySettings do
  @moduledoc """
  Deployment-level settings for merged device availability (`platform.availability_settings`).

  Exposes `transition_events`, which gates whether the merged availability resolver
  emits `device.unavailable` and `device.available` internal events for alerting and
  notification routing.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "availability_settings"
    repo ServiceRadar.Repo
    schema "platform"
  end

  code_interface do
    define :get_settings, action: :get_singleton
    define :update_settings, action: :update
  end

  actions do
    defaults [:read]

    read :get_singleton do
      description "Get the singleton deployment availability settings"
      get? true
      filter expr(singleton == true)
    end

    update :update do
      description "Update deployment availability settings"
      accept [:transition_events]
      change set_attribute(:updated_at, &DateTime.utc_now/0)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_operator_plus()
    operator_action([:update])
  end

  attributes do
    attribute :singleton, :boolean do
      allow_nil? false
      default true
      primary_key? true
      public? false
    end

    attribute :transition_events, :boolean do
      allow_nil? false
      default false
      public? true

      description "Whether device availability transitions emit device.unavailable / device.available events"
    end

    attribute :updated_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end
  end
end
