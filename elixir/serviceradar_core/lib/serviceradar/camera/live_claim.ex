defmodule ServiceRadar.Camera.LiveClaim do
  @moduledoc """
  One user's expiring claim on a live relay session.

  `holder` is `"open"` for the reservation made when the session is opened, and
  afterwards the id of the viewer socket playing it. Only
  `ServiceRadar.Camera.LiveBudget` reads or writes claims.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "camera_live_claims"
    schema "platform"
    repo ServiceRadar.Repo

    references do
      reference :relay_session, on_delete: :delete
    end

    custom_indexes do
      index [:viewer_id, :expires_at]
      index [:expires_at]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :claim do
      accept [:viewer_id, :relay_session_id, :holder, :expires_at]
      upsert? true
      upsert_identity :claim
      upsert_fields [:expires_at, :updated_at]
    end
  end

  policies do
    policy always() do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :viewer_id, :string, allow_nil?: false
    attribute :relay_session_id, :uuid, allow_nil?: false
    attribute :holder, :string, allow_nil?: false
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    timestamps()
  end

  relationships do
    belongs_to :relay_session, ServiceRadar.Camera.RelaySession do
      allow_nil? false
      define_attribute? false
    end
  end

  identities do
    identity :claim, [:relay_session_id, :viewer_id, :holder]
  end
end
