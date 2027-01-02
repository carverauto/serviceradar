defmodule ServiceRadar.Edge.CollectorPackage do
  @moduledoc """
  Collector-specific deployment package for edge collectors with NATS credentials.

  This resource manages deployment packages for collectors (flowgger, trapd,
  netflow, sflow, otel, falcosidekick) that include NATS credentials for event streaming.

  ## Collector Types

  - `:flowgger` - Syslog collector (RFC 5424, RFC 3164)
  - `:trapd` - SNMP trap collector (v1, v2c, v3)
  - `:netflow` - NetFlow/sFlow/IPFIX collector
  - `:sflow` - sFlow collector
  - `:otel` - OpenTelemetry collector (traces, metrics, logs)
  - `:falcosidekick` - Falco runtime security events via Falcosidekick

  ## Package Lifecycle

  1. Admin creates collector package (triggers credential provisioning)
  2. Oban worker provisions NATS credentials via datasvc
  3. Package becomes ready for download
  4. Collector downloads and installs package
  5. Package marked as installed on successful activation

  ## Package Contents

  - NATS credentials file (.creds)
  - Collector configuration (collector-specific)
  - mTLS certificates when the package has them (omitted from the bundle otherwise;
    Falcosidekick uses the cluster runtime-cert secret). Bundle layout:
    `ServiceRadarWebNG.Edge.CollectorBundleGenerator`
  - Installation instructions
  """

  use Ash.Resource,
    domain: ServiceRadar.Edge,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStateMachine, AshCloak]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Changes.AfterAction
  alias ServiceRadar.Edge.NatsCredential
  alias ServiceRadar.Edge.PubSub
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @manage_check {ActorHasPermission, permission: "settings.edge.manage"}

  @collector_types [
    :log_collector,
    :flowgger,
    :otel,
    :flow_collector,
    :netflow,
    :sflow,
    :trapd,
    :bmp,
    :gnmi,
    :k8s_inventory,
    :trivy_sidecar,
    :falcosidekick
  ]

  @package_fields [
    :collector_type,
    :site,
    :hostname,
    :config_overrides,
    :metadata,
    :edge_site_id,
    :deployment_mode,
    :attestation_mode,
    :workload_identity
  ]

  @attested_fields [
    :collector_type,
    :site,
    :hostname,
    :deployment_mode,
    :attestation_mode,
    :workload_identity,
    :config_overrides,
    :metadata,
    :edge_site_id
  ]

  postgres do
    table "collector_packages"
    repo ServiceRadar.Repo
    schema "platform"
    identity_wheres_to_sql unique_workload_identity: "workload_identity IS NOT NULL"
  end

  state_machine do
    initial_states [:pending]
    default_initial_state :pending
    state_attribute :status

    transitions do
      transition :provision, from: :pending, to: :provisioning
      transition :ready, from: :provisioning, to: :ready
      transition :fail, from: [:pending, :provisioning], to: :failed
      transition :download, from: :ready, to: :downloaded
      transition :install, from: :downloaded, to: :installed

      transition :revoke,
        from: [:pending, :provisioning, :ready, :downloaded, :installed],
        to: :revoked

      transition :reenroll, from: :revoked, to: :installed
    end
  end

  cloak do
    vault(ServiceRadar.Vault)
    attributes([:nats_creds_ciphertext, :tls_key_pem_ciphertext])
    # Not decrypted unless a query loads the attribute. AshCloak returns plaintext
    # on that load; do not pass the loaded value to Vault.decrypt/1.
    decrypt_by_default([])
  end

  actions do
    defaults [:read]

    read :active do
      description "Get active (non-revoked) packages"
      filter expr(status not in [:revoked, :failed])
    end

    read :ready_for_download do
      description "Get packages ready for download"
      filter expr(status == :ready)
    end

    read :by_collector_type do
      argument :collector_type, :atom, allow_nil?: false
      filter expr(collector_type == ^arg(:collector_type) and status not in [:revoked, :failed])
    end

    read :by_download_token do
      description "Find package by download token hash"
      argument :token_hash, :string, allow_nil?: false
      get? true
      filter expr(download_token_hash == ^arg(:token_hash) and status == :ready)
    end

    create :create do
      description "Create a new collector package (triggers async provisioning)"
      accept @package_fields

      argument :user_name, :string do
        allow_nil? true
        description "Optional custom user name for NATS credentials"
      end

      argument :token_hash, :string do
        allow_nil? true
        sensitive? true
        description "Pre-computed token hash (for enrollment token integration)"
      end

      argument :token_expires_at, :utc_datetime_usec do
        allow_nil? true
        description "Token expiration time"
      end

      change fn changeset, _context ->
        collector_type = Ash.Changeset.get_attribute(changeset, :collector_type)
        site = Ash.Changeset.get_attribute(changeset, :site) || "default"

        # Generate user name if not provided
        user_name =
          case Ash.Changeset.get_argument(changeset, :user_name) do
            nil ->
              random_suffix = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
              "#{collector_type}-#{site}-#{random_suffix}"

            name ->
              name
          end

        # Use provided token hash or generate new one
        {token_hash, token_expires_at} =
          case Ash.Changeset.get_argument(changeset, :token_hash) do
            nil ->
              # Generate new token (legacy behavior)
              token_bytes = :crypto.strong_rand_bytes(32)
              token_secret = Base.url_encode64(token_bytes, padding: false)
              hash = :sha256 |> :crypto.hash(token_secret) |> Base.encode16(case: :lower)
              expires = DateTime.shift(DateTime.utc_now(), week: 1)
              {hash, expires}

            provided_hash ->
              # Use provided token hash (from EnrollmentToken)
              expires =
                Ash.Changeset.get_argument(changeset, :token_expires_at) ||
                  DateTime.shift(DateTime.utc_now(), day: 1)

              {provided_hash, expires}
          end

        changeset
        |> Ash.Changeset.change_attribute(:user_name, user_name)
        |> Ash.Changeset.change_attribute(:download_token_hash, token_hash)
        |> Ash.Changeset.change_attribute(:download_token_expires_at, token_expires_at)
      end

      change fn changeset, _context ->
        # Enqueue provisioning job and broadcast after creation
        AfterAction.after_action_result(changeset, fn package ->
          # Broadcast creation event
          __MODULE__.broadcast_created(package)

          # Enqueue async provisioning
          ServiceRadar.Edge.Workers.ProvisionCollectorWorker.enqueue(package.id)
        end)
      end
    end

    create :create_attested do
      description "Create or bind an attested logical collector package without legacy provisioning"
      accept @attested_fields
      upsert? true
      upsert_identity :unique_workload_identity
      upsert_fields [:hostname, :metadata]

      argument :user_name, :string do
        allow_nil? true
        description "Optional custom user name for the logical collector"
      end

      change fn changeset, _context ->
        collector_type = Ash.Changeset.get_attribute(changeset, :collector_type)
        site = Ash.Changeset.get_attribute(changeset, :site) || "default"

        user_name =
          case Ash.Changeset.get_argument(changeset, :user_name) do
            name when is_binary(name) and name != "" ->
              name

            _ ->
              random_suffix = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
              "#{collector_type}-#{site}-#{random_suffix}"
          end

        changeset
        |> Ash.Changeset.change_attribute(:user_name, user_name)
        |> Ash.Changeset.change_attribute(:status, :installed)
        |> Ash.Changeset.change_attribute(:installed_at, DateTime.utc_now())
      end

      change fn changeset, _context ->
        AfterAction.after_action_result(changeset, fn package ->
          __MODULE__.broadcast_created(package)
        end)
      end
    end

    update :provision do
      description "Mark package as provisioning"
      accept []

      change transition_state(:provisioning)
    end

    update :ready do
      description "Mark package as ready after successful provisioning"
      # Non-atomic: encrypts credentials and broadcasts events
      require_atomic? false
      accept []

      argument :nats_credential_id, :uuid, allow_nil?: false
      argument :nats_creds_content, :string, allow_nil?: false, sensitive?: true
      # TLS material is optional. The collector worker records NATS creds only;
      # bundle downloads that need a key supply these arguments themselves.
      argument :tls_cert_pem, :string, allow_nil?: true, sensitive?: true
      argument :tls_key_pem, :string, allow_nil?: true, sensitive?: true
      argument :ca_chain_pem, :string, allow_nil?: true, sensitive?: true

      change transition_state(:ready)

      change fn changeset, _context ->
        old_status = Ash.Changeset.get_data(changeset, :status)
        creds_content = Ash.Changeset.get_argument(changeset, :nats_creds_content)
        tls_key_pem = Ash.Changeset.get_argument(changeset, :tls_key_pem)

        changeset
        |> Ash.Changeset.change_attribute(
          :nats_credential_id,
          Ash.Changeset.get_argument(changeset, :nats_credential_id)
        )
        |> put_present_attribute(
          :tls_cert_pem,
          Ash.Changeset.get_argument(changeset, :tls_cert_pem)
        )
        |> put_present_attribute(
          :ca_chain_pem,
          Ash.Changeset.get_argument(changeset, :ca_chain_pem)
        )
        |> AshCloak.encrypt_and_set(:nats_creds_ciphertext, creds_content)
        |> encrypt_present(:tls_key_pem_ciphertext, tls_key_pem)
        |> AfterAction.after_action(fn package ->
          __MODULE__.broadcast_status_changed(package, old_status, :ready)
        end)
      end
    end

    update :fail do
      description "Mark package as failed"
      # Non-atomic: broadcasts events via after_action
      require_atomic? false
      accept []

      argument :error_message, :string

      change transition_state(:failed)

      change fn changeset, _context ->
        old_status = Ash.Changeset.get_data(changeset, :status)

        changeset
        |> Ash.Changeset.change_attribute(
          :error_message,
          Ash.Changeset.get_argument(changeset, :error_message)
        )
        |> AfterAction.after_action(fn package ->
          __MODULE__.broadcast_status_changed(package, old_status, :failed)
        end)
      end
    end

    update :download do
      description "Mark package as downloaded"
      # Non-atomic: uses function to set multiple attributes
      require_atomic? false
      accept []

      argument :downloaded_by_ip, :string

      change transition_state(:downloaded)

      change fn changeset, _context ->
        changeset
        |> Ash.Changeset.change_attribute(:downloaded_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(
          :downloaded_by_ip,
          Ash.Changeset.get_argument(changeset, :downloaded_by_ip)
        )
      end
    end

    update :install do
      description "Mark package as installed"
      accept []

      change transition_state(:installed)
      change set_attribute(:installed_at, &DateTime.utc_now/0)
    end

    update :revoke do
      description "Revoke a package (also revokes associated NATS credential)"
      # Non-atomic: revokes NATS credential and broadcasts events
      require_atomic? false
      accept []

      argument :reason, :string

      change transition_state(:revoked)

      change fn changeset, _context ->
        old_status = Ash.Changeset.get_data(changeset, :status)

        changeset
        |> Ash.Changeset.change_attribute(:revoked_at, DateTime.utc_now())
        |> Ash.Changeset.change_attribute(
          :revoke_reason,
          Ash.Changeset.get_argument(changeset, :reason)
        )
        |> AfterAction.after_action(fn package ->
          revoke_associated_nats_credential(package)
          __MODULE__.broadcast_status_changed(package, old_status, :revoked)
        end)
      end
    end

    update :reenroll do
      description "Re-enable a revoked collector package for a new issuance generation"
      require_atomic? false
      accept []

      change transition_state(:installed)

      change fn changeset, _context ->
        old_status = Ash.Changeset.get_data(changeset, :status)

        changeset
        |> Ash.Changeset.change_attribute(:revoked_at, nil)
        |> Ash.Changeset.change_attribute(:revoke_reason, nil)
        |> Ash.Changeset.change_attribute(:installed_at, DateTime.utc_now())
        |> AfterAction.after_action(fn package ->
          __MODULE__.broadcast_status_changed(package, old_status, :installed)
        end)
      end
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type([:read, :create]) do
      authorize_if is_admin()
      authorize_if @manage_check
    end

    policy action([:revoke, :reenroll]) do
      authorize_if is_admin()
      authorize_if @manage_check
    end
  end

  changes do
  end

  attributes do
    uuid_primary_key :id

    attribute :collector_type, :atom do
      allow_nil? false
      public? true
      constraints one_of: @collector_types
      description "Type of collector"
    end

    attribute :deployment_mode, :atom do
      allow_nil? false
      default :edge_host
      public? true
      constraints one_of: [:kubernetes, :docker_compose, :edge_host, :edge_leaf]
      description "Runtime deployment mode of the collector"
    end

    attribute :attestation_mode, :atom do
      allow_nil? false
      default :enrollment_token
      public? true
      constraints one_of: [:kubernetes_sa, :bootstrap_token, :host_agent, :enrollment_token]
      description "Attestation mode used to enroll the collector"
    end

    attribute :workload_identity, :string do
      allow_nil? true
      public? true

      description "Deterministic logical identity for attested collectors (e.g. k8s:<ns>:<sa>:<type>)"
    end

    attribute :user_name, :string do
      allow_nil? false
      public? true
      description "NATS user name for credentials"
    end

    attribute :site, :string do
      allow_nil? true
      default "default"
      public? true
      description "Site/location identifier"
    end

    attribute :hostname, :string do
      allow_nil? true
      public? true
      description "Target hostname for installation"
    end

    attribute :status, :atom do
      allow_nil? false
      default :pending
      public? true

      constraints one_of: [
                    :pending,
                    :provisioning,
                    :ready,
                    :downloaded,
                    :installed,
                    :revoked,
                    :failed
                  ]

      description "Package status"
    end

    attribute :nats_credential_id, :uuid do
      allow_nil? true
      public? false
      description "Associated NATS credential"
    end

    attribute :download_token_hash, :string do
      allow_nil? true
      public? false
      description "SHA256 hash of download token"
    end

    attribute :download_token_expires_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When download token expires"
    end

    attribute :downloaded_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When package was downloaded"
    end

    attribute :downloaded_by_ip, :string do
      allow_nil? true
      public? false
      description "IP that downloaded the package"
    end

    attribute :installed_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When package was installed"
    end

    attribute :revoked_at, :utc_datetime_usec do
      allow_nil? true
      public? false
      description "When package was revoked"
    end

    attribute :revoke_reason, :string do
      allow_nil? true
      public? false
      description "Reason for revocation"
    end

    attribute :error_message, :string do
      allow_nil? true
      public? false
      description "Error message if provisioning failed"
    end

    attribute :nats_creds_ciphertext, :binary do
      allow_nil? true
      public? false
      sensitive? true
      description "Encrypted NATS user credentials (.creds file content)"
    end

    attribute :tls_cert_pem, :string do
      allow_nil? true
      public? false
      description "PEM-encoded TLS certificate for mTLS authentication"
    end

    attribute :tls_key_pem_ciphertext, :binary do
      allow_nil? true
      public? false
      sensitive? true
      description "Encrypted PEM-encoded TLS private key"
    end

    attribute :ca_chain_pem, :string do
      allow_nil? true
      public? false
      description "PEM-encoded CA certificate chain (deployment CA + root CA)"
    end

    attribute :config_overrides, :map do
      allow_nil? true
      default %{}
      public? false
      description "Collector-specific configuration overrides"
    end

    attribute :metadata, :map do
      allow_nil? true
      default %{}
      public? true
      description "Collector placement and runtime metadata"
    end

    attribute :edge_site_id, :uuid do
      allow_nil? true
      public? true
      description "Optional edge site for local NATS connection"
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    has_one :managed_component, ServiceRadar.Edge.ManagedComponent do
      source_attribute :id
      destination_attribute :collector_id
    end

    has_many :instances, ServiceRadar.Edge.CollectorInstance do
      source_attribute :id
      destination_attribute :collector_package_id
    end

    belongs_to :nats_credential, NatsCredential do
      source_attribute :nats_credential_id
      allow_nil? true
    end

    belongs_to :edge_site, ServiceRadar.Edge.EdgeSite do
      source_attribute :edge_site_id
      allow_nil? true
    end
  end

  calculations do
    calculate :deployment_status, :string, ServiceRadar.Edge.CollectorDeploymentStatus

    calculate :is_downloadable?,
              :boolean,
              expr(
                status == :ready and
                  download_token_expires_at > ^DateTime.utc_now()
              )
  end

  identities do
    identity :unique_user_name, [:user_name]

    identity :unique_workload_identity, [:workload_identity],
      where: expr(not is_nil(workload_identity))
  end

  # PubSub broadcast helpers - delegates to ServiceRadar.Edge.PubSub

  @doc false
  def broadcast_created(package) do
    PubSub.broadcast_package_created(package)
  end

  @doc false
  def broadcast_status_changed(package, old_status, new_status) do
    PubSub.broadcast_package_status_changed(package, old_status, new_status)
  end

  defp put_present_attribute(changeset, _attribute, nil), do: changeset

  defp put_present_attribute(changeset, attribute, value) do
    Ash.Changeset.change_attribute(changeset, attribute, value)
  end

  defp encrypt_present(changeset, _attribute, nil), do: changeset

  defp encrypt_present(changeset, attribute, value) do
    AshCloak.encrypt_and_set(changeset, attribute, value)
  end

  defp revoke_associated_nats_credential(%{nats_credential_id: nil}), do: :ok

  defp revoke_associated_nats_credential(package) do
    actor = SystemActor.system(:collector_package)

    case Ash.get(NatsCredential, package.nats_credential_id, actor: actor) do
      {:ok, credential} when not is_nil(credential) ->
        credential
        |> Ash.Changeset.for_update(:revoke, %{reason: "Package revoked"})
        |> Ash.update(actor: actor)

      _ ->
        :ok
    end

    :ok
  end
end
