defmodule ServiceRadar.NetworkConfig.Profile do
  @moduledoc """
  SRQL-targeted NCM backup schedule profile managed centrally and dispatched
  over SSH/Telnet (Chasm) or gNMI/OpenConfig (`auto` prefers gNMI when verified
  capabilities and unified CNPG credentials exist, falling back to SSH).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Oban.Cron.Expression
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @supported_transports ~w(ssh telnet gnmi auto)
  @supported_gnmi_encodings ~w(json_ietf)
  @supported_gnmi_tls_modes ~w(mtls tls)
  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @manage_check {ActorHasPermission, permission: "ncm.scripts.execute"}

  postgres do
    table "network_config_profiles"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :create, action: :create
    define :update, action: :update
    define :destroy, action: :destroy
    define :get_by_id, action: :by_id, args: [:id]
    define :list_enabled, action: :enabled
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :enabled do
      filter expr(enabled == true)
    end

    create :create do
      accept [
        :name,
        :description,
        :enabled,
        :target_query,
        :vendor_syntax,
        :config_kinds,
        :capture_implicit_defaults,
        :schedule_cron,
        :transport,
        :port,
        :addon_agent_id,
        :addon_instance,
        :timeout_seconds,
        :credential_rule_id,
        :gnmi_encoding,
        :gnmi_origin,
        :gnmi_paths,
        :gnmi_tls_mode,
        :gnmi_port,
        :gnmi_server_name,
        :gnmi_write_enabled,
        :supersede_external_ncm,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntax(changeset) end
      change fn changeset, _ctx -> normalize_config_kinds(changeset) end
      change fn changeset, _ctx -> default_transport_port_on_create(changeset) end
      validate fn changeset, _ctx -> validate_profile(changeset) end
    end

    update :update do
      require_atomic? false

      accept [
        :description,
        :enabled,
        :target_query,
        :vendor_syntax,
        :config_kinds,
        :capture_implicit_defaults,
        :schedule_cron,
        :transport,
        :port,
        :addon_agent_id,
        :addon_instance,
        :timeout_seconds,
        :credential_rule_id,
        :last_run_at,
        :gnmi_encoding,
        :gnmi_origin,
        :gnmi_paths,
        :gnmi_tls_mode,
        :gnmi_port,
        :gnmi_server_name,
        :gnmi_write_enabled,
        :supersede_external_ncm,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntax(changeset) end
      change fn changeset, _ctx -> normalize_config_kinds(changeset) end
      change fn changeset, _ctx -> default_transport_port_on_update(changeset) end
      validate fn changeset, _ctx -> validate_profile(changeset) end
    end
  end

  defp normalize_vendor_syntax(changeset) do
    case Ash.Changeset.get_attribute(changeset, :vendor_syntax) do
      v when is_binary(v) ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :vendor_syntax,
          ChasmCompiler.normalize_vendor(v)
        )

      _ ->
        changeset
    end
  end

  defp normalize_config_kinds(changeset) do
    case Ash.Changeset.get_attribute(changeset, :config_kinds) do
      list when is_list(list) ->
        normalized =
          list
          |> Enum.map(fn
            k when is_binary(k) -> k |> String.trim() |> String.downcase()
            other -> other
          end)
          |> Enum.uniq()

        Ash.Changeset.force_change_attribute(changeset, :config_kinds, normalized)

      _ ->
        changeset
    end
  end

  defp validate_profile(changeset) do
    transport = Ash.Changeset.get_attribute(changeset, :transport)
    vendor = Ash.Changeset.get_attribute(changeset, :vendor_syntax)
    kinds = Ash.Changeset.get_attribute(changeset, :config_kinds) || []
    port = Ash.Changeset.get_attribute(changeset, :port)
    cron = Ash.Changeset.get_attribute(changeset, :schedule_cron)
    timeout = Ash.Changeset.get_attribute(changeset, :timeout_seconds)
    gnmi_encoding = Ash.Changeset.get_attribute(changeset, :gnmi_encoding) || "json_ietf"
    gnmi_origin = Ash.Changeset.get_attribute(changeset, :gnmi_origin) || "openconfig"
    gnmi_tls_mode = Ash.Changeset.get_attribute(changeset, :gnmi_tls_mode) || "mtls"
    gnmi_port = Ash.Changeset.get_attribute(changeset, :gnmi_port)
    gnmi_paths = Ash.Changeset.get_attribute(changeset, :gnmi_paths) || ["/"]
    gnmi_server_name = Ash.Changeset.get_attribute(changeset, :gnmi_server_name)

    cond do
      transport not in @supported_transports ->
        {:error, field: :transport, message: "unsupported transport '#{transport}'"}

      gnmi_encoding not in @supported_gnmi_encodings ->
        {:error, field: :gnmi_encoding, message: "unsupported gnmi_encoding '#{gnmi_encoding}'"}

      GnmiPath.validate_origin(gnmi_origin) != :ok ->
        {:error, field: :gnmi_origin, message: "invalid gnmi_origin '#{gnmi_origin}'"}

      gnmi_tls_mode not in @supported_gnmi_tls_modes ->
        {:error, field: :gnmi_tls_mode, message: "unsupported gnmi_tls_mode '#{gnmi_tls_mode}'"}

      not is_nil(gnmi_port) and (not is_integer(gnmi_port) or gnmi_port < 1 or gnmi_port > 65_535) ->
        {:error, field: :gnmi_port, message: "gnmi_port must be between 1 and 65535"}

      not is_nil(gnmi_server_name) and
          (not is_binary(gnmi_server_name) or
             String.contains?(gnmi_server_name, ["\n", "\r", "\0"])) ->
        {:error, field: :gnmi_server_name, message: "invalid gnmi_server_name"}

      not is_list(gnmi_paths) or gnmi_paths == [] or
          Enum.any?(gnmi_paths, &(GnmiPath.validate_path_syntax(&1) != :ok)) ->
        {:error,
         field: :gnmi_paths, message: "gnmi_paths must be a non-empty list of valid gNMI paths"}

      not is_integer(port) or port < 1 or port > 65_535 ->
        {:error, field: :port, message: "port must be between 1 and 65535"}

      not is_integer(timeout) or timeout < 1 ->
        {:error, field: :timeout_seconds, message: "timeout_seconds must be a positive integer"}

      not is_binary(cron) or match?({:error, _}, Expression.parse(cron)) ->
        {:error, field: :schedule_cron, message: "invalid schedule_cron expression"}

      transport != "gnmi" and not ChasmCompiler.supported_vendor?(vendor) ->
        {:error, field: :vendor_syntax, message: "unsupported vendor_syntax '#{vendor}'"}

      kinds == [] or Enum.any?(kinds, &(&1 not in ["running", "startup"])) ->
        {:error,
         field: :config_kinds, message: "config_kinds must contain only 'running' or 'startup'"}

      transport == "gnmi" and "startup" in kinds ->
        {:error,
         field: :config_kinds,
         message: "startup config_kind is not supported for transport 'gnmi'"}

      transport in ["ssh", "telnet"] and "startup" in kinds and
          not ChasmCompiler.supports_startup_config?(vendor) ->
        {:error,
         field: :config_kinds,
         message: "startup config_kind is not supported for vendor_syntax '#{vendor}'"}

      true ->
        :ok
    end
  end

  defp default_transport_port_on_create(changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :port) do
      changeset
    else
      case Ash.Changeset.get_attribute(changeset, :transport) do
        "telnet" -> Ash.Changeset.force_change_attribute(changeset, :port, 23)
        _ -> changeset
      end
    end
  end

  defp default_transport_port_on_update(changeset) do
    if Ash.Changeset.changing_attribute?(changeset, :transport) and
         not Ash.Changeset.changing_attribute?(changeset, :port) do
      old_transport = changeset.data.transport
      old_port = changeset.data.port
      new_transport = Ash.Changeset.get_attribute(changeset, :transport)

      cond do
        new_transport == "telnet" and old_transport != "telnet" and old_port == 22 ->
          Ash.Changeset.force_change_attribute(changeset, :port, 23)

        new_transport != "telnet" and old_transport == "telnet" and old_port == 23 ->
          Ash.Changeset.force_change_attribute(changeset, :port, 22)

        true ->
          changeset
      end
    else
      changeset
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_id, :enabled], @view_check)
    action_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :description, :string, allow_nil?: true, public?: true
    attribute :enabled, :boolean, allow_nil?: false, default: true, public?: true
    attribute :target_query, :string, allow_nil?: false, public?: true
    attribute :vendor_syntax, :string, allow_nil?: false, default: "cisco_ios", public?: true

    attribute :config_kinds, {:array, :string},
      allow_nil?: false,
      default: ["running"],
      public?: true

    attribute :capture_implicit_defaults, :boolean,
      allow_nil?: false,
      default: false,
      public?: true

    attribute :schedule_cron, :string, allow_nil?: false, default: "0 */6 * * *", public?: true
    attribute :transport, :string, allow_nil?: false, default: "ssh", public?: true
    attribute :port, :integer, allow_nil?: false, default: 22, public?: true
    attribute :addon_agent_id, :string, allow_nil?: true, public?: true
    attribute :addon_instance, :string, allow_nil?: true, public?: true
    attribute :timeout_seconds, :integer, allow_nil?: false, default: 60, public?: true
    attribute :credential_rule_id, :uuid, allow_nil?: true, public?: true
    attribute :gnmi_encoding, :string, allow_nil?: false, default: "json_ietf", public?: true

    attribute :gnmi_origin, :string,
      allow_nil?: false,
      default: "openconfig",
      constraints: [allow_empty?: true, trim?: false],
      public?: true

    attribute :gnmi_paths, {:array, :string}, allow_nil?: false, default: ["/"], public?: true
    attribute :gnmi_tls_mode, :string, allow_nil?: false, default: "mtls", public?: true
    attribute :gnmi_port, :integer, allow_nil?: true, public?: true
    attribute :gnmi_server_name, :string, allow_nil?: true, public?: true
    attribute :gnmi_write_enabled, :boolean, allow_nil?: false, default: false, public?: true
    attribute :supersede_external_ncm, :boolean, allow_nil?: false, default: true, public?: true
    attribute :last_run_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_name, [:name]
  end
end
