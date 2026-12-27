defmodule ServiceRadar.SNMP.Mibs.MibObject do
  @moduledoc """
  MIB OID node/object/notification detail record for browsing and search.
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMP.Mibs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "snmp.mibs.view"}
  @manage_check {ActorHasPermission, permission: "settings.snmp_mibs.manage"}

  postgres do
    table "snmp_mib_objects"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    check_constraints do
      check_constraint :kind, "snmp_mib_objects_valid_kind", message: "invalid MIB object kind"
    end
  end

  code_interface do
    define :create, action: :create
    define :children, action: :children, args: [:catalog_ids, :parent_oid, :limit]
    define :by_oid, action: :by_oid, args: [:catalog_ids, :oid]
    define :search, action: :search, args: [:catalog_ids, :query, :kind, :limit]
  end

  actions do
    defaults [:read]

    read :children do
      argument :catalog_ids, {:array, :uuid}, allow_nil?: false
      argument :parent_oid, :string, allow_nil?: true
      argument :limit, :integer, default: 200

      filter expr(
               catalog_id in ^arg(:catalog_ids) and
                 ((is_nil(^arg(:parent_oid)) and is_nil(parent_oid)) or
                    parent_oid == ^arg(:parent_oid))
             )

      prepare fn query, _context ->
        limit = Ash.Query.get_argument(query, :limit) || 200
        query |> Ash.Query.sort(oid: :asc) |> Ash.Query.limit(limit)
      end
    end

    read :by_oid do
      argument :catalog_ids, {:array, :uuid}, allow_nil?: false
      argument :oid, :string, allow_nil?: false
      filter expr(catalog_id in ^arg(:catalog_ids) and oid == ^arg(:oid))
    end

    read :search do
      argument :catalog_ids, {:array, :uuid}, allow_nil?: false
      argument :query, :string, allow_nil?: false
      argument :kind, :string, allow_nil?: true
      argument :limit, :integer, default: 50

      filter expr(
               catalog_id in ^arg(:catalog_ids) and
                 (contains(string_downcase(name), string_downcase(^arg(:query))) or
                    contains(oid, ^arg(:query)) or
                    contains(string_downcase(module_name), string_downcase(^arg(:query)))) and
                 (is_nil(^arg(:kind)) or kind == ^arg(:kind))
             )

      prepare fn query, _context ->
        limit = Ash.Query.get_argument(query, :limit) || 50
        query |> Ash.Query.sort(name: :asc, oid: :asc) |> Ash.Query.limit(limit)
      end
    end

    create :create do
      accept [
        :catalog_id,
        :oid,
        :parent_oid,
        :name,
        :module_name,
        :pack,
        :kind,
        :status,
        :access,
        :syntax,
        :index_names,
        :description,
        :reference,
        :severity,
        :display_hint,
        :units,
        :enumerations,
        :notification_objects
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

  validations do
    validate one_of(:kind, [
               "node",
               "scalar",
               "table",
               "row",
               "column",
               "notification",
               "enterprise"
             ])
  end

  attributes do
    uuid_primary_key :id

    attribute :oid, :string, allow_nil?: false, public?: true
    attribute :parent_oid, :string, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :module_name, :string, allow_nil?: false, default: "", public?: true
    attribute :pack, :string, allow_nil?: false, default: "", public?: true

    attribute :kind, :string do
      allow_nil? false
      default "node"
      public? true
    end

    attribute :status, :string, allow_nil?: false, default: "", public?: true
    attribute :access, :string, allow_nil?: false, default: "", public?: true
    attribute :syntax, :string, allow_nil?: false, default: "", public?: true
    attribute :index_names, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :description, :string, allow_nil?: false, default: "", public?: true
    attribute :reference, :string, allow_nil?: false, default: "", public?: true
    attribute :severity, :string, public?: true
    attribute :display_hint, :string, public?: true
    attribute :units, :string, public?: true
    attribute :enumerations, :map, allow_nil?: false, default: %{}, public?: true
    attribute :notification_objects, {:array, :map}, allow_nil?: false, default: [], public?: true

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
    identity :unique_catalog_oid, [:catalog_id, :oid]
  end
end
