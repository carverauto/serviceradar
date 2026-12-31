defmodule ServiceRadar.Security.RuntimeFeatureSettings do
  @moduledoc """
  Singleton CNPG-backed runtime feature toggle overrides (`key = "default"`).

  Every toggle column is a nullable boolean:
    * `nil` (`NULL` in PostgreSQL) inherits the deployment's Helm/env bootstrap
      default computed by `bootstrap_defaults/0`.
    * `true` or `false` is an explicit database override authoritative across
      all `core-elx` and `web-ng` replicas once committed.

  Infrastructure/entitlement availability gates (for example an unmounted SSH CA
  signer command or a missing `GeoLite2-City.mmdb` file) are resolved separately
  via `availability/1` so an operator toggle never claims an unprovisioned
  dependency is active.
  """

  use Ash.Resource,
    domain: ServiceRadar.Security,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    notifiers: [ServiceRadar.Security.RuntimeFeatureSettings.Notifier],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.RemoteAccessSSHCertificates
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @singleton_key "default"

  @mcp_keys [:mcp_enabled, :mcp_client_credentials_enabled]

  @remote_access_ssh_keys [
    :remote_access_ssh_enabled,
    :remote_access_browser_key_remember_enabled,
    :remote_access_ssh_ca_signer_enabled,
    :remote_access_ssh_host_key_skip_verify_enabled,
    :remote_access_target_host_override_enabled,
    :remote_access_target_port_override_enabled
  ]

  @remote_access_desktop_keys [
    :remote_access_desktop_rdp_enabled,
    :remote_access_app_enabled,
    :remote_access_tcp_enabled
  ]

  @remote_access_keys @remote_access_ssh_keys ++ @remote_access_desktop_keys

  @prefix_tags_keys [:prefix_tag_enrichment_enabled, :geo_tag_derivation_enabled]
  @geoip_keys [:geolite_city_enabled]
  @artifact_sync_keys [:native_addon_auto_sync, :first_party_plugin_auto_sync]

  @artifact_retention_keys [
    :object_store_retention_enabled,
    :object_store_retention_dry_run,
    :dashboard_package_retention_enabled
  ]

  @identity_policy_keys [
    :sightings_only_mode,
    :identity_promotion_enabled,
    :identity_fingerprinting_enabled,
    :topology_endpoint_identity_promotion_enabled
  ]

  @catalog_refresh_keys [:bumblebee_catalog_refresh_enabled]

  @all_keys @mcp_keys ++
              @remote_access_keys ++
              @prefix_tags_keys ++
              @geoip_keys ++
              @artifact_sync_keys ++
              @artifact_retention_keys ++
              @identity_policy_keys ++
              @catalog_refresh_keys

  @groups [
    :mcp,
    :remote_access,
    :prefix_tags,
    :geoip,
    :artifact_sync,
    :artifact_retention,
    :identity_policy,
    :catalog_refresh
  ]

  @group_actions %{
    mcp: :update_mcp,
    remote_access: :update_remote_access,
    prefix_tags: :update_prefix_tags,
    geoip: :update_geoip,
    artifact_sync: :update_artifact_sync,
    artifact_retention: :update_artifact_retention,
    identity_policy: :update_identity_policy,
    catalog_refresh: :update_catalog_refresh
  }

  @group_keys %{
    mcp: @mcp_keys,
    remote_access: @remote_access_keys,
    prefix_tags: @prefix_tags_keys,
    geoip: @geoip_keys,
    artifact_sync: @artifact_sync_keys,
    artifact_retention: @artifact_retention_keys,
    identity_policy: @identity_policy_keys,
    catalog_refresh: @catalog_refresh_keys
  }

  @group_permissions %{
    mcp: ["settings.mcp.manage"],
    remote_access: ["settings.remote_access_host_keys.manage", "settings.edge.manage"],
    prefix_tags: ["settings.prefix_tags.manage"],
    geoip: ["settings.netflow.manage"],
    artifact_sync: ["settings.plugins.manage"],
    artifact_retention: ["settings.data_retention.manage"],
    identity_policy: ["settings.networks.manage"],
    catalog_refresh: ["catalog.repositories.manage"]
  }

  @all_read_permissions @group_permissions
                        |> Map.values()
                        |> List.flatten()
                        |> Enum.uniq()

  @toggle_metadata %{
    mcp_enabled: %{
      group: :mcp,
      permission: "settings.mcp.manage",
      label: "MCP server",
      description: "Enable the /mcp endpoint and OAuth authorization metadata for MCP clients."
    },
    mcp_client_credentials_enabled: %{
      group: :mcp,
      permission: "settings.mcp.manage",
      label: "MCP client credentials",
      description: "Allow OAuth client-credentials grants with the mcp scope."
    },
    remote_access_ssh_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "SSH remote access",
      description: "Allow browser SSH console sessions routed through edge agents."
    },
    remote_access_desktop_rdp_enabled: %{
      group: :remote_access,
      permission: "settings.edge.manage",
      label: "RDP desktop access",
      description: "Allow remote desktop (RDP) sessions and target management."
    },
    remote_access_app_enabled: %{
      group: :remote_access,
      permission: "settings.edge.manage",
      label: "Application remote access",
      description: "Allow routed HTTP/web application remote-access sessions."
    },
    remote_access_tcp_enabled: %{
      group: :remote_access,
      permission: "settings.edge.manage",
      label: "TCP remote access",
      description: "Allow routed raw TCP tunnel sessions."
    },
    remote_access_browser_key_remember_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "Remember browser SSH keys",
      description: "Allow operators to remember ephemeral browser SSH keys locally."
    },
    remote_access_ssh_ca_signer_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "SSH CA certificate signer",
      description: "Sign short-lived SSH user certificates when a CA signer is mounted."
    },
    remote_access_ssh_host_key_skip_verify_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "Allow skip host-key verification",
      description: "Permit the skip_verify SSH host-key policy when opening sessions."
    },
    remote_access_target_host_override_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "Allow target host override",
      description: "Allow authorized operators to override target host on SSH sessions."
    },
    remote_access_target_port_override_enabled: %{
      group: :remote_access,
      permission: "settings.remote_access_host_keys.manage",
      label: "Allow target port override",
      description: "Allow authorized operators to override target port on SSH sessions."
    },
    prefix_tag_enrichment_enabled: %{
      group: :prefix_tags,
      permission: "settings.prefix_tags.manage",
      label: "Prefix tag enrichment",
      description: "Enrich ingested flows and records with prefix-tag LPM labels."
    },
    geo_tag_derivation_enabled: %{
      group: :prefix_tags,
      permission: "settings.prefix_tags.manage",
      label: "Geo tag derivation",
      description: "Derive geographic tags from enriched IP metadata."
    },
    geolite_city_enabled: %{
      group: :geoip,
      permission: "settings.netflow.manage",
      label: "GeoLite2 City enrichment",
      description: "Enrich flow geolocation with GeoLite2-City.mmdb when the file is mounted."
    },
    native_addon_auto_sync: %{
      group: :artifact_sync,
      permission: "settings.plugins.manage",
      label: "Native add-on auto-sync",
      description: "Periodically check and import signed native add-on releases."
    },
    first_party_plugin_auto_sync: %{
      group: :artifact_sync,
      permission: "settings.plugins.manage",
      label: "First-party plugin auto-sync",
      description: "Periodically check and import signed first-party plugin releases."
    },
    object_store_retention_enabled: %{
      group: :artifact_retention,
      permission: "settings.data_retention.manage",
      label: "Object store retention",
      description: "Enable scheduled cleanup of orphaned plugin/artifact objects."
    },
    object_store_retention_dry_run: %{
      group: :artifact_retention,
      permission: "settings.data_retention.manage",
      label: "Object store retention dry run",
      description: "Log retention candidates without deleting objects from JetStream."
    },
    dashboard_package_retention_enabled: %{
      group: :artifact_retention,
      permission: "settings.data_retention.manage",
      label: "Dashboard package retention",
      description: "Enable scheduled pruning of superseded dashboard packages."
    },
    sightings_only_mode: %{
      group: :identity_policy,
      permission: "settings.networks.manage",
      label: "Sightings-only mode",
      description: "Keep newly discovered endpoints as sightings without auto-promoting devices."
    },
    identity_promotion_enabled: %{
      group: :identity_policy,
      permission: "settings.networks.manage",
      label: "Identity auto-promotion",
      description: "Automatically promote eligible sightings into inventory devices."
    },
    identity_fingerprinting_enabled: %{
      group: :identity_policy,
      permission: "settings.networks.manage",
      label: "Identity fingerprinting",
      description: "Enable active/passive identity fingerprinting during reconciliation."
    },
    topology_endpoint_identity_promotion_enabled: %{
      group: :identity_policy,
      permission: "settings.networks.manage",
      label: "Topology endpoint identity promotion",
      description:
        "Promote FDB/UniFi-client topology neighbors into provisional MAC-keyed devices."
    },
    bumblebee_catalog_refresh_enabled: %{
      group: :catalog_refresh,
      permission: "catalog.repositories.manage",
      label: "Bumblebee catalog refresh",
      description: "Periodically refresh Bumblebee catalog metadata from configured sources."
    }
  }

  postgres do
    table "runtime_feature_settings"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  paper_trail do
    primary_key_type :uuid_v7
    table_name "runtime_feature_settings_versions"
    reference_source? false
    mixin {ServiceRadar.Security.PaperTrailMixin, :mixin_with_audit_actor, []}
    change_tracking_mode :changes_only
    store_action_name? true
    store_action_inputs? true
    create_version_on_destroy? false
    ignore_attributes [:inserted_at, :updated_at, :revision]
  end

  code_interface do
    define :get_singleton, action: :get_singleton
  end

  actions do
    defaults [:read]

    read :get_singleton do
      description "Read the singleton runtime feature settings row."
      get? true
      filter expr(key == ^@singleton_key)
    end

    create :create do
      description "Create the singleton runtime feature settings row with NULL overrides."
      accept []
      change set_attribute(:key, @singleton_key)
    end

    update :update_mcp do
      description "Update MCP runtime feature toggle overrides."
      accept @mcp_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_remote_access do
      description "Update Remote Access runtime feature toggle overrides."
      accept @remote_access_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_prefix_tags do
      description "Update prefix-tag and geo-tag enrichment runtime overrides."
      accept @prefix_tags_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_geoip do
      description "Update GeoLite2 City enrichment runtime override."
      accept @geoip_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_artifact_sync do
      description "Update native add-on and first-party plugin auto-sync overrides."
      accept @artifact_sync_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_artifact_retention do
      description "Update object store and dashboard package retention overrides."
      accept @artifact_retention_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_identity_policy do
      description "Update device identity reconciliation runtime policy overrides."
      accept @identity_policy_keys
      change atomic_update(:revision, expr(revision + 1))
    end

    update :update_catalog_refresh do
      description "Update Bumblebee catalog refresh runtime override."
      accept @catalog_refresh_keys
      change atomic_update(:revision, expr(revision + 1))
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      for permission <- @all_read_permissions do
        authorize_if {ActorHasPermission, permission: permission}
      end
    end

    action_with_permission(:update_mcp, {ActorHasPermission, permission: "settings.mcp.manage"})

    policy action(:update_remote_access) do
      authorize_if {ActorHasPermission, permission: "settings.remote_access_host_keys.manage"}
      authorize_if {ActorHasPermission, permission: "settings.edge.manage"}
    end

    action_with_permission(
      :update_prefix_tags,
      {ActorHasPermission, permission: "settings.prefix_tags.manage"}
    )

    action_with_permission(
      :update_geoip,
      {ActorHasPermission, permission: "settings.netflow.manage"}
    )

    action_with_permission(
      :update_artifact_sync,
      {ActorHasPermission, permission: "settings.plugins.manage"}
    )

    action_with_permission(
      :update_artifact_retention,
      {ActorHasPermission, permission: "settings.data_retention.manage"}
    )

    action_with_permission(
      :update_identity_policy,
      {ActorHasPermission, permission: "settings.networks.manage"}
    )

    action_with_permission(
      :update_catalog_refresh,
      {ActorHasPermission, permission: "catalog.repositories.manage"}
    )
  end

  attributes do
    attribute :key, :string do
      primary_key? true
      allow_nil? false
      writable? false
      default @singleton_key
      public? true
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true
    end

    for key <- @all_keys do
      attribute key, :boolean do
        allow_nil? true
        default nil
        public? true
      end
    end

    timestamps()
  end

  @doc "Singleton primary key value."
  @spec singleton_key() :: String.t()
  def singleton_key, do: @singleton_key

  @doc "All supported runtime toggle groups."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "Parses a group name string or atom against the fixed allow-list."
  @spec parse_group(atom() | String.t()) :: {:ok, atom()} | :error
  def parse_group(group) when group in @groups, do: {:ok, group}

  def parse_group(group) when is_binary(group) do
    case Enum.find(@groups, &(Atom.to_string(&1) == group)) do
      nil -> :error
      atom -> {:ok, atom}
    end
  end

  def parse_group(_other), do: :error

  @doc "All toggle attribute keys."
  @spec all_keys() :: [atom()]
  def all_keys, do: @all_keys

  @doc "Toggle attribute keys belonging to a group."
  @spec group_keys(atom()) :: [atom()]
  def group_keys(group), do: Map.get(@group_keys, group, [])

  @doc "Owning group for a toggle key."
  @spec group_for_key(atom()) :: atom() | nil
  def group_for_key(key) do
    case Map.get(@toggle_metadata, key) do
      %{group: group} -> group
      nil -> nil
    end
  end

  @doc "Metadata map (`:group`, `:permission`, `:label`, `:description`) for a toggle key."
  @spec metadata(atom()) :: map() | nil
  def metadata(key), do: Map.get(@toggle_metadata, key)

  @doc "Ash update action name for a group."
  @spec update_action_for_group(atom()) :: atom() | nil
  def update_action_for_group(group), do: Map.get(@group_actions, group)

  @doc "RBAC permissions that confer access to at least one toggle in `group`."
  @spec permissions_for_group(atom()) :: [String.t()]
  def permissions_for_group(group), do: Map.get(@group_permissions, group, [])

  @doc "Owning RBAC permission for a single toggle key."
  @spec permission_for_key(atom()) :: String.t() | nil
  def permission_for_key(key) do
    case Map.get(@toggle_metadata, key) do
      %{permission: permission} -> permission
      nil -> nil
    end
  end

  @doc "Returns true if `actor` may read or edit at least one toggle in `group`."
  @spec actor_can_access_group?(map() | struct() | nil, atom()) :: boolean()
  def actor_can_access_group?(nil, _group), do: false

  def actor_can_access_group?(actor, group) do
    Enum.any?(permissions_for_group(group), &RBAC.has_permission?(actor, &1))
  end

  @doc "Returns true if `actor` holds the owning permission for `key`."
  @spec actor_can_manage_key?(map() | struct() | nil, atom()) :: boolean()
  def actor_can_manage_key?(nil, _key), do: false

  def actor_can_manage_key?(actor, key) do
    case permission_for_key(key) do
      nil -> false
      permission -> RBAC.has_permission?(actor, permission)
    end
  end

  @doc """
  Computes the deployment's initial bootstrap defaults from existing Helm/env
  application configuration. Consulted only when the corresponding DB override
  column is `NULL` (or no singleton row exists yet).
  """
  @spec bootstrap_defaults() :: %{optional(atom()) => boolean()}
  def bootstrap_defaults do
    Map.new(@all_keys, fn key -> {key, bootstrap_default(key)} end)
  end

  @doc "Computes the bootstrap default for a single toggle key."
  @spec bootstrap_default(atom()) :: boolean()
  def bootstrap_default(:mcp_enabled) do
    Application.get_env(:serviceradar_web_ng, :mcp_enabled, false) == true
  end

  def bootstrap_default(:mcp_client_credentials_enabled) do
    Application.get_env(:serviceradar_web_ng, :mcp_client_credentials_enabled, true) != false
  end

  def bootstrap_default(:remote_access_ssh_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_ssh_enabled, false) == true
  end

  def bootstrap_default(:remote_access_desktop_rdp_enabled) do
    case Application.fetch_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled) do
      {:ok, value} ->
        value == true

      :error ->
        Application.get_env(:serviceradar_core, :remote_access_desktop_rdp_enabled, false) == true
    end
  end

  def bootstrap_default(:remote_access_app_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_app_enabled, false) == true
  end

  def bootstrap_default(:remote_access_tcp_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_tcp_enabled, false) == true
  end

  def bootstrap_default(:remote_access_browser_key_remember_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_browser_key_remember_enabled, false) ==
      true
  end

  def bootstrap_default(:remote_access_ssh_ca_signer_enabled) do
    case Application.get_env(:serviceradar_core, RemoteAccessSSHCertificates, []) do
      opts when is_list(opts) -> not is_nil(Keyword.get(opts, :signer))
      _ -> false
    end
  end

  def bootstrap_default(:remote_access_ssh_host_key_skip_verify_enabled) do
    Application.get_env(
      :serviceradar_web_ng,
      :remote_access_ssh_host_key_skip_verify_enabled,
      false
    ) == true
  end

  def bootstrap_default(:remote_access_target_host_override_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_target_host_override_enabled, false) ==
      true
  end

  def bootstrap_default(:remote_access_target_port_override_enabled) do
    Application.get_env(:serviceradar_web_ng, :remote_access_target_port_override_enabled, false) ==
      true
  end

  def bootstrap_default(:prefix_tag_enrichment_enabled) do
    Application.get_env(:serviceradar_core, :prefix_tag_enrichment_enabled, false) == true
  end

  def bootstrap_default(:geo_tag_derivation_enabled) do
    Application.get_env(:serviceradar_core, :geo_tag_derivation_enabled, false) == true
  end

  def bootstrap_default(:geolite_city_enabled) do
    case Application.get_env(:serviceradar_core, :geolite_databases, []) do
      dbs when is_list(dbs) -> Enum.any?(dbs, &geolite_city_entry?/1)
      _ -> false
    end
  end

  def bootstrap_default(:native_addon_auto_sync) do
    :serviceradar_web_ng
    |> Application.get_env(:native_addon_import, [])
    |> Keyword.get(:auto_sync_enabled, false)
    |> Kernel.==(true)
  end

  def bootstrap_default(:first_party_plugin_auto_sync) do
    :serviceradar_web_ng
    |> Application.get_env(:first_party_plugin_import, [])
    |> Keyword.get(:auto_sync_enabled, false)
    |> Kernel.==(true)
  end

  def bootstrap_default(:object_store_retention_enabled) do
    object_store_retention_env(:enabled?, false) == true
  end

  def bootstrap_default(:object_store_retention_dry_run) do
    object_store_retention_env(:dry_run?, true) != false
  end

  def bootstrap_default(:dashboard_package_retention_enabled) do
    :serviceradar_web_ng
    |> Application.get_env(:dashboard_package_retention, [])
    |> Keyword.get(:enabled?, false)
    |> Kernel.==(true)
  end

  def bootstrap_default(:sightings_only_mode) do
    Application.get_env(:serviceradar_core, :sightings_only_mode, false) == true
  end

  def bootstrap_default(:identity_promotion_enabled) do
    Application.get_env(:serviceradar_core, :identity_promotion_enabled, true) != false
  end

  def bootstrap_default(:identity_fingerprinting_enabled) do
    Application.get_env(:serviceradar_core, :identity_fingerprinting_enabled, false) == true
  end

  def bootstrap_default(:topology_endpoint_identity_promotion_enabled) do
    Application.get_env(:serviceradar_core, :topology_endpoint_identity_promotion_enabled, false) ==
      true
  end

  def bootstrap_default(:bumblebee_catalog_refresh_enabled) do
    Application.get_env(:serviceradar_core, :bumblebee_catalog_refresh_enabled, false) == true
  end

  @doc """
  Resolves deployment-level infrastructure/entitlement availability separately
  from operator toggles. Returns `%{available: boolean(), reason: String.t() | nil}`.
  """
  @spec availability(atom()) :: %{available: boolean(), reason: String.t() | nil}
  def availability(:remote_access_ssh_ca_signer_enabled) do
    certs_cfg = Application.get_env(:serviceradar_core, RemoteAccessSSHCertificates, [])
    signer = if is_list(certs_cfg), do: Keyword.get(certs_cfg, :signer)

    cond do
      is_nil(signer) ->
        unavailable(
          "SSH CA signer command and CA key mount are not configured on this deployment."
        )

      signer == ServiceRadar.Edge.RemoteAccessSSHCACommandSigner ->
        signer_cfg = Application.get_env(:serviceradar_core, signer, [])
        command = if is_list(signer_cfg), do: Keyword.get(signer_cfg, :command)

        if is_binary(command) and String.trim(command) != "" do
          available()
        else
          unavailable("SSH CA signer command is not configured on this deployment.")
        end

      true ->
        available()
    end
  end

  def availability(:geolite_city_enabled) do
    case geolite_city_source_path() do
      path when is_binary(path) ->
        if File.regular?(path) do
          available()
        else
          unavailable("GeoLite2-City.mmdb is not present at #{path}.")
        end

      nil ->
        unavailable("GeoLite2-City.mmdb database path is not configured on this deployment.")
    end
  end

  def availability(_key), do: available()

  @doc """
  Pure resolution helper implementing the precedence contract:
  explicit boolean `db_override` beats `bootstrap_default`, and `availability`
  always gates the effective enabled state.
  """
  @spec resolve(boolean() | nil, boolean(), %{available: boolean(), reason: String.t() | nil}) ::
          %{
            db_override: boolean() | nil,
            bootstrap_default: boolean(),
            source: String.t(),
            effective_enabled: boolean(),
            availability: %{available: boolean(), reason: String.t() | nil}
          }
  def resolve(db_override, bootstrap_default, availability) when is_boolean(bootstrap_default) do
    {configured, source} =
      if is_boolean(db_override) do
        {db_override, "database"}
      else
        {bootstrap_default, "bootstrap_default"}
      end

    %{
      db_override: if(is_boolean(db_override), do: db_override),
      bootstrap_default: bootstrap_default,
      source: source,
      effective_enabled: availability.available == true and configured == true,
      availability: availability
    }
  end

  @doc """
  Extracts a map of `%{toggle_key => boolean() | nil}` from a persisted record.
  """
  @spec overrides_from_record(struct() | map() | nil) :: %{optional(atom()) => boolean() | nil}
  def overrides_from_record(nil), do: %{}

  def overrides_from_record(record) when is_map(record) do
    Enum.reduce(@all_keys, %{}, fn key, acc ->
      case Map.get(record, key) do
        value when is_boolean(value) -> Map.put(acc, key, value)
        _ -> acc
      end
    end)
  end

  @doc """
  Fetches the singleton settings row, creating an empty row (all overrides `NULL`)
  when none exists yet. Uses a system actor only to seed the empty singleton row.
  """
  @spec get_or_create_singleton() :: {:ok, struct()} | {:error, term()}
  def get_or_create_singleton do
    actor = SystemActor.system(:runtime_feature_settings)

    case __MODULE__
         |> Ash.Query.for_read(:get_singleton, %{}, actor: actor)
         |> Ash.read_one(actor: actor) do
      {:ok, %__MODULE__{} = record} ->
        {:ok, record}

      {:ok, nil} ->
        case __MODULE__
             |> Ash.Changeset.for_create(:create, %{}, actor: actor)
             |> Ash.create(actor: actor) do
          {:ok, %__MODULE__{} = record} ->
            {:ok, record}

          {:error, _conflict} ->
            # Concurrent boot/save may have created the singleton row first.
            case __MODULE__
                 |> Ash.Query.for_read(:get_singleton, %{}, actor: actor)
                 |> Ash.read_one(actor: actor) do
              {:ok, %__MODULE__{} = record} -> {:ok, record}
              {:ok, nil} -> {:error, :singleton_missing}
              {:error, error} -> {:error, error}
            end
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Updates a single toggle group on behalf of `actor`, enforcing both the group
  Ash policy and per-key RBAC permissions (notably for `:remote_access`, which
  splits SSH policy keys from desktop/app/TCP keys).

  Accepts only boolean values or `nil` (resetting the key back to its bootstrap
  default). Unknown keys or non-boolean values return `{:error, {:invalid_toggle, ...}}`.
  """
  @spec update_group(atom(), map(), map() | struct() | nil, keyword()) ::
          {:ok, struct()} | {:error, term()}
  def update_group(group, raw_attrs, actor, opts \\ []) do
    with {:ok, action} <- fetch_group_action(group),
         {:ok, attrs} <- normalize_group_attrs(group, raw_attrs),
         :ok <- authorize_group_keys(actor, group, Map.keys(attrs)),
         {:ok, record} <- get_or_create_singleton() do
      changeset_opts = Keyword.merge([actor: actor], opts)

      record
      |> Ash.Changeset.for_update(action, attrs, changeset_opts)
      |> Ash.update(actor: actor)
    end
  end

  @doc false
  def fetch_group_action(group) do
    case update_action_for_group(group) do
      nil -> {:error, :unknown_group}
      action -> {:ok, action}
    end
  end

  @doc false
  def normalize_group_attrs(group, raw_attrs) when is_map(raw_attrs) do
    allowed_keys = group_keys(group)
    key_lookup = Map.new(allowed_keys, fn key -> {Atom.to_string(key), key} end)

    Enum.reduce_while(raw_attrs, {:ok, %{}}, fn {raw_key, raw_value}, {:ok, acc} ->
      key =
        cond do
          raw_key in allowed_keys -> raw_key
          is_binary(raw_key) -> Map.get(key_lookup, raw_key)
          true -> nil
        end

      cond do
        is_nil(key) ->
          {:halt, {:error, {:invalid_toggle_key, to_string(raw_key)}}}

        is_boolean(raw_value) or is_nil(raw_value) ->
          {:cont, {:ok, Map.put(acc, key, raw_value)}}

        true ->
          {:halt, {:error, {:invalid_toggle_value, Atom.to_string(key)}}}
      end
    end)
  end

  def normalize_group_attrs(_group, _raw_attrs), do: {:error, :invalid_payload}

  defp authorize_group_keys(actor, group, []) do
    if actor_can_access_group?(actor, group) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp authorize_group_keys(actor, _group, keys) do
    if Enum.all?(keys, &actor_can_manage_key?(actor, &1)) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp available, do: %{available: true, reason: nil}
  defp unavailable(reason), do: %{available: false, reason: reason}

  defp object_store_retention_env(key, default) do
    case Application.fetch_env(:serviceradar_core, :object_store_retention) do
      {:ok, cfg} when is_list(cfg) ->
        Keyword.get(cfg, key, default)

      _ ->
        :serviceradar_web_ng
        |> Application.get_env(:object_store_retention, [])
        |> Keyword.get(key, default)
    end
  end

  defp geolite_city_entry?(%{id: :geolite2_city}), do: true
  defp geolite_city_entry?(%{"id" => "geolite2_city"}), do: true
  defp geolite_city_entry?(entry) when is_map(entry), do: Map.get(entry, :id) == "geolite2_city"
  defp geolite_city_entry?(_other), do: false

  defp geolite_city_source_path do
    case Application.get_env(:serviceradar_core, :geolite_databases, []) do
      dbs when is_list(dbs) ->
        explicit =
          Enum.find_value(dbs, fn entry ->
            if geolite_city_entry?(entry), do: Map.get(entry, :source) || Map.get(entry, "source")
          end)

        explicit || inferred_geolite_city_source(dbs) || configured_geolite_dir_city_path()

      _ ->
        configured_geolite_dir_city_path()
    end
  end

  defp inferred_geolite_city_source(dbs) do
    Enum.find_value(dbs, fn
      entry when is_map(entry) ->
        case Map.get(entry, :source) || Map.get(entry, "source") do
          source when is_binary(source) and source != "" ->
            Path.join(Path.dirname(source), "GeoLite2-City.mmdb")

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  defp configured_geolite_dir_city_path do
    case Application.get_env(:serviceradar_core, :geolite_mmdb_dir) do
      dir when is_binary(dir) and dir != "" -> Path.join(dir, "GeoLite2-City.mmdb")
      _ -> nil
    end
  end
end
