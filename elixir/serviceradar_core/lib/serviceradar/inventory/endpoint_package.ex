defmodule ServiceRadar.Inventory.EndpointPackage do
  @moduledoc """
  Normalized endpoint-side software package coordinate.

  Device membership stays in `EndpointInventoryPackage` current-state rows so
  package membership is a CNPG relation, not a topology graph edge.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "endpoint_packages"
    repo ServiceRadar.Repo
    schema "platform"
  end

  code_interface do
    define :get_by_coordinate_key, action: :by_coordinate_key, args: [:coordinate_key]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :coordinate_key,
        :purl_canonical,
        :primary_cpe,
        :cpes,
        :package_manager,
        :name,
        :version,
        :architecture,
        :ecosystem,
        :source_scope,
        :metadata,
        :purl,
        :supplier,
        :license,
        :source,
        :evidence,
        :component_metadata,
        :origin_evidence_version,
        :origin_deb_maintainer,
        :origin_deb_origin,
        :origin_apt_source,
        :origin_apt_origin,
        :origin_apt_label,
        :origin_rpm_vendor,
        :origin_rpm_packager,
        :origin_signing_key_id,
        :origin_signing_key_fingerprint,
        :origin_apk_repository_tag
      ]
    end

    read :by_coordinate_key do
      argument :coordinate_key, :string, allow_nil?: false
      get? true
      filter expr(coordinate_key == ^arg(:coordinate_key))
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_viewer_plus()
    operator_action_type(:create)
    admin_action_type(:destroy)
  end

  attributes do
    uuid_primary_key :id

    attribute :ordinal, :integer do
      description "Number that package sets refer to. Assigned once and never reused."
      allow_nil? false
      generated? true
      writable? false
      public? true
    end

    attribute :coordinate_key, :string do
      allow_nil? false
      public? true
    end

    attribute :purl_canonical, :string do
      public? true
    end

    attribute :primary_cpe, :string do
      public? true
    end

    attribute :cpes, {:array, :string} do
      allow_nil? false
      default []
      public? true
    end

    attribute :package_manager, :string do
      allow_nil? false
      public? true
    end

    attribute :name, :string do
      allow_nil? false
      public? true
    end

    attribute :version, :string do
      public? true
    end

    attribute :architecture, :string do
      public? true
    end

    attribute :ecosystem, :string do
      public? true
    end

    attribute :source_scope, :string do
      allow_nil? false
      default "host"
      public? true
    end

    attribute :metadata, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :purl, :string do
      public? true
    end

    attribute :supplier, :string do
      public? true
    end

    attribute :license, :string do
      public? true
    end

    attribute :source, :string do
      public? true
    end

    attribute :evidence, :map do
      description "What the scanner reported about the package. Empty until it was described."
      public? true
    end

    attribute :component_metadata, :map do
      public? true
    end

    attribute :origin_evidence_version, :integer do
      description "Version of the origin evidence the scanner collected. Nil when none was collected."
      public? true
    end

    attribute :origin_deb_maintainer, :string do
      public? true
    end

    attribute :origin_deb_origin, :string do
      public? true
    end

    attribute :origin_apt_source, :string do
      public? true
    end

    attribute :origin_apt_origin, :string do
      public? true
    end

    attribute :origin_apt_label, :string do
      public? true
    end

    attribute :origin_rpm_vendor, :string do
      public? true
    end

    attribute :origin_rpm_packager, :string do
      public? true
    end

    attribute :origin_signing_key_id, :string do
      public? true
    end

    attribute :origin_signing_key_fingerprint, :string do
      public? true
    end

    attribute :origin_apk_repository_tag, :string do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    has_many :device_package_rows, ServiceRadar.Inventory.EndpointInventoryPackage do
      source_attribute :id
      destination_attribute :endpoint_package_ref
      public? true
    end
  end

  identities do
    identity :unique_coordinate_key, [:coordinate_key]
  end
end
