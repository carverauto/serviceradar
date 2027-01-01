defmodule ServiceRadar.Edge.CollectorInstance do
  @moduledoc """
  Per-replica runtime identity for an enrolled logical collector.

  A single Kubernetes Deployment or Compose service maps to one `CollectorPackage`
  and `ManagedComponent`, while each pod or container holds its own
  `CollectorInstance` record and unique PKIX certificate fingerprint so
  operators can observe replica presence and revoke a single instance without
  disrupting siblings.
  """
  use Ash.Resource,
    domain: ServiceRadar.Edge,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @manage_check {ActorHasPermission, permission: "settings.edge.manage"}

  postgres do
    table "collector_instances"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :collector_package, on_delete: :restrict
      reference :component, on_delete: :restrict
    end

    custom_indexes do
      index [:component_id, :status]
      index [:current_certificate_fingerprint]
    end
  end

  actions do
    defaults [:read]

    create :enroll do
      description "Register or re-bind a collector instance during attested enrollment"

      accept [
        :collector_package_id,
        :component_id,
        :instance_id,
        :workload_name,
        :namespace,
        :node_name,
        :pod_ip,
        :host_ip,
        :image_digest,
        :generation,
        :current_certificate_fingerprint,
        :certificate_expires_at,
        :last_enrolled_at
      ]

      change set_attribute(:status, :enrolling)
    end

    update :record_enrollment do
      description "Update certificate and metadata for an existing non-revoked instance"
      require_atomic? false

      accept [
        :workload_name,
        :namespace,
        :node_name,
        :pod_ip,
        :host_ip,
        :image_digest,
        :generation,
        :current_certificate_fingerprint,
        :certificate_expires_at,
        :last_enrolled_at
      ]

      validate attribute_does_not_equal(:status, :revoked)
      change set_attribute(:status, :enrolling)
    end

    update :record_renewal do
      description "Record a renewed certificate fingerprint for an active instance"
      require_atomic? false

      accept [
        :workload_name,
        :node_name,
        :pod_ip,
        :host_ip,
        :image_digest,
        :generation,
        :current_certificate_fingerprint,
        :certificate_expires_at,
        :last_renewed_at
      ]

      validate attribute_does_not_equal(:status, :revoked)
    end

    update :mark_connected do
      description "Record broker-observed connectivity from NATS CONNZ"
      accept [:last_seen_at]
      validate attribute_in(:status, [:enrolling, :connected, :stale])
      change set_attribute(:status, :connected)
    end

    update :mark_stale do
      description "Mark a previously connected instance stale after missed CONNZ scans"
      accept []
      validate attribute_equals(:status, :connected)
      change set_attribute(:status, :stale)
    end

    update :revoke do
      description "Revoke a single collector instance"
      accept []
      argument :reason, :string, allow_nil?: true

      change set_attribute(:status, :revoked)
      change set_attribute(:revoked_at, &DateTime.utc_now/0)
      change set_attribute(:revoke_reason, arg(:reason))
    end

    update :terminate do
      description "Mark a collector instance terminated"
      accept []
      validate attribute_does_not_equal(:status, :revoked)
      change set_attribute(:status, :terminated)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_type_with_permission([:read, :create, :update], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :instance_id, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
      description "Unique runtime instance identifier (e.g. Kubernetes pod UID or container ID)"
    end

    attribute :workload_name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
      description "Pod name, container name, or hostname"
    end

    attribute :namespace, :string do
      allow_nil? true
      public? true
    end

    attribute :node_name, :string do
      allow_nil? true
      public? true
    end

    attribute :pod_ip, :string do
      allow_nil? true
      public? true
    end

    attribute :host_ip, :string do
      allow_nil? true
      public? true
    end

    attribute :image_digest, :string do
      allow_nil? true
      public? true
    end

    attribute :generation, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
    end

    attribute :current_certificate_fingerprint, :string do
      allow_nil? true
      public? true
      constraints match: ~r/\A[0-9a-f]{64}\z/
    end

    attribute :certificate_expires_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :status, :atom do
      allow_nil? false
      default :enrolling
      public? true
      constraints one_of: [:enrolling, :connected, :stale, :revoked, :terminated]
    end

    attribute :last_enrolled_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :last_renewed_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :last_seen_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :revoked_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :revoke_reason, :string, allow_nil?: true, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :collector_package, ServiceRadar.Edge.CollectorPackage do
      source_attribute :collector_package_id
      destination_attribute :id
      allow_nil? false
      public? true
    end

    belongs_to :component, ServiceRadar.Edge.ManagedComponent do
      source_attribute :component_id
      destination_attribute :component_id
      attribute_type :string
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_package_instance, [:collector_package_id, :instance_id]
  end
end
