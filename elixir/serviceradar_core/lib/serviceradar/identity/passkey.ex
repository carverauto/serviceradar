defmodule ServiceRadar.Identity.Passkey do
  @moduledoc """
  The public part of a discoverable credential and its last verified state.
  The browser owns the private key. Only WebAuthn verification creates or
  advances a credential. People manage only their own labels and removals.
  """

  use Ash.Resource,
    domain: ServiceRadar.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @auth_manage {ActorHasPermission, permission: Constants.auth_manage_permission()}
  @verification_fields [
    :rp_id,
    :credential_id,
    :user_handle,
    :credential_public_key_cbor,
    :algorithm,
    :sign_count,
    :backup_eligible,
    :backup_state,
    :uv_initialized
  ]

  postgres do
    table "passkeys"
    schema "platform"
    repo ServiceRadar.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :register do
      accept [:user_id, :label | @verification_fields]
    end

    update :verified do
      accept [:sign_count, :backup_state]
      change atomic_update(:last_used_at, expr(now()))
    end

    update :rename do
      accept [:label]
    end

    destroy :clear do
      description "Clear credentials when a user loses their authenticators"
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :rename, :destroy]) do
      authorize_if expr(user_id == ^actor(:id))
    end

    policy action(:clear) do
      authorize_if @auth_manage
    end

    policy action([:register, :verified]) do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :user_id, :uuid, allow_nil?: false
    attribute :label, :string, allow_nil?: false, public?: true, constraints: [max_length: 80]
    attribute :rp_id, :string, allow_nil?: false
    attribute :credential_id, :binary, allow_nil?: false, sensitive?: true
    attribute :user_handle, :binary, allow_nil?: false, sensitive?: true
    attribute :credential_public_key_cbor, :binary, allow_nil?: false, sensitive?: true
    attribute :algorithm, :integer, allow_nil?: false
    attribute :sign_count, :integer, allow_nil?: false
    attribute :backup_eligible, :boolean, allow_nil?: false
    attribute :backup_state, :boolean, allow_nil?: false
    attribute :uv_initialized, :boolean, allow_nil?: false
    attribute :last_used_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user, ServiceRadar.Identity.User do
      allow_nil? false
      define_attribute? false
    end
  end

  identities do
    identity :credential_id, [:credential_id]
  end

  def verification_fields, do: @verification_fields
end
