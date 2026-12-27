defmodule ServiceRadar.SNMP.Mibs.MibModule do
  @moduledoc """
  Module metadata imported from a compiled MIB detail file.
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMP.Mibs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "snmp.mibs.view"}
  @manage_check {ActorHasPermission, permission: "settings.snmp_mibs.manage"}

  postgres do
    table "snmp_mib_modules"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :create, action: :create
    define :by_catalog, action: :by_catalog, args: [:catalog_id]
    define :search, action: :search, args: [:catalog_ids, :query, :limit]
  end

  actions do
    defaults [:read]

    read :by_catalog do
      argument :catalog_id, :uuid, allow_nil?: false
      filter expr(catalog_id == ^arg(:catalog_id))
      prepare build(sort: [name: :asc, pack: :asc])
    end

    read :search do
      argument :catalog_ids, {:array, :uuid}, allow_nil?: false
      argument :query, :string, allow_nil?: false
      argument :limit, :integer, default: 50

      filter expr(
               catalog_id in ^arg(:catalog_ids) and
                 contains(string_downcase(name), string_downcase(^arg(:query)))
             )

      prepare fn query, _context ->
        limit = Ash.Query.get_argument(query, :limit) || 50
        query |> Ash.Query.sort(name: :asc) |> Ash.Query.limit(limit)
      end
    end

    create :create do
      accept [
        :catalog_id,
        :pack,
        :name,
        :file,
        :file_sha256,
        :revision,
        :organization,
        :contact,
        :description,
        :imports
      ]
    end
  end

  policies do
    bypass always() do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action_type(:read) do
      authorize_if @view_check
    end

    policy action(:create) do
      authorize_if @manage_check
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :pack, :string, allow_nil?: false, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :file, :string, allow_nil?: false, default: "", public?: true
    attribute :file_sha256, :string, allow_nil?: false, default: "", public?: true
    attribute :revision, :string, allow_nil?: false, default: "", public?: true
    attribute :organization, :string, allow_nil?: false, default: "", public?: true
    attribute :contact, :string, allow_nil?: false, default: "", public?: true
    attribute :description, :string, allow_nil?: false, default: "", public?: true
    attribute :imports, {:array, :string}, allow_nil?: false, default: [], public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :catalog, ServiceRadar.SNMP.Mibs.MibCatalog do
      allow_nil? false
      attribute_writable? true
    end
  end

  identities do
    identity :unique_catalog_pack_name, [:catalog_id, :pack, :name]
  end
end
