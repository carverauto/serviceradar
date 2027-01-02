defmodule ServiceRadar.NetworkConfig.Diagnostic do
  @moduledoc """
  Unified read-only Diagnostic supporting CLI `show ...` captures
  (`cli_chasm`), gNMI `Get` paths (`gnmi_get`), and mixed-fleet `dual`
  diagnostics sharing one typed variable schema.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @supported_execution_kinds ~w(cli_chasm gnmi_get dual)
  @supported_data_types ~w(CONFIG STATE OPERATIONAL ALL)
  @supported_encodings ~w(json_ietf)

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @run_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

  postgres do
    table "ncm_diagnostics"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :create, action: :create
    define :update, action: :update
    define :destroy, action: :destroy
    define :get_by_id, action: :by_id, args: [:id]
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [
        :name,
        :description,
        :execution_kind,
        :cli_template,
        :gnmi_origin,
        :gnmi_paths,
        :gnmi_data_type,
        :gnmi_encoding,
        :variables,
        :vendor_syntaxes,
        :timeout_seconds,
        :created_by_actor_id,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_diagnostic(changeset) end
    end

    update :update do
      require_atomic? false

      accept [
        :description,
        :execution_kind,
        :cli_template,
        :gnmi_origin,
        :gnmi_paths,
        :gnmi_data_type,
        :gnmi_encoding,
        :variables,
        :vendor_syntaxes,
        :timeout_seconds,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_diagnostic(changeset) end
    end
  end

  defp normalize_vendor_syntaxes(changeset) do
    case Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) do
      list when is_list(list) ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :vendor_syntaxes,
          ChasmCompiler.normalize_vendor_list(list)
        )

      _ ->
        changeset
    end
  end

  defp validate_diagnostic(changeset) do
    exec_kind = Ash.Changeset.get_attribute(changeset, :execution_kind) || "cli_chasm"
    cli_template = Ash.Changeset.get_attribute(changeset, :cli_template) || ""
    gnmi_origin = Ash.Changeset.get_attribute(changeset, :gnmi_origin) || "openconfig"
    gnmi_paths = Ash.Changeset.get_attribute(changeset, :gnmi_paths) || []
    data_type = Ash.Changeset.get_attribute(changeset, :gnmi_data_type) || "CONFIG"
    encoding = Ash.Changeset.get_attribute(changeset, :gnmi_encoding) || "json_ietf"
    vars = Ash.Changeset.get_attribute(changeset, :variables) || []
    syntaxes = Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) || []
    timeout = Ash.Changeset.get_attribute(changeset, :timeout_seconds)

    cond do
      exec_kind not in @supported_execution_kinds ->
        {:error, field: :execution_kind, message: "unsupported execution_kind '#{exec_kind}'"}

      data_type not in @supported_data_types ->
        {:error, field: :gnmi_data_type, message: "unsupported gnmi_data_type '#{data_type}'"}

      encoding not in @supported_encodings ->
        {:error, field: :gnmi_encoding, message: "unsupported gnmi_encoding '#{encoding}'"}

      not is_integer(timeout) or timeout < 1 ->
        {:error, field: :timeout_seconds, message: "timeout_seconds must be a positive integer"}

      true ->
        with :ok <- ChasmCompiler.validate_variable_definitions(vars),
             :ok <- validate_diag_cli(exec_kind, cli_template, vars, syntaxes),
             :ok <- validate_diag_gnmi(exec_kind, gnmi_origin, gnmi_paths, vars) do
          :ok
        else
          {:error, errs} when is_list(errs) ->
            {:error, field: :cli_template, message: Enum.join(errs, "; ")}
        end
    end
  end

  defp validate_diag_cli("gnmi_get", _tpl, _vars, _syntaxes), do: :ok

  defp validate_diag_cli(_kind, cli_template, vars, syntaxes) do
    ChasmCompiler.validate_diagnostic_template(cli_template, vars, syntaxes)
  end

  defp validate_diag_gnmi("cli_chasm", _origin, _paths, _vars), do: :ok

  defp validate_diag_gnmi(_kind, origin, paths, vars) do
    GnmiCompiler.validate_diagnostic_paths(origin, paths, vars)
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_id], @view_check)
    action_with_permission([:create, :update, :destroy], @run_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :description, :string, allow_nil?: true, public?: true
    attribute :execution_kind, :string, allow_nil?: false, default: "cli_chasm", public?: true

    attribute :cli_template, :string,
      allow_nil?: false,
      default: "",
      constraints: [allow_empty?: true, trim?: false],
      public?: true

    attribute :gnmi_origin, :string,
      allow_nil?: false,
      default: "openconfig",
      constraints: [allow_empty?: true, trim?: false],
      public?: true

    attribute :gnmi_paths, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :gnmi_data_type, :string, allow_nil?: false, default: "CONFIG", public?: true
    attribute :gnmi_encoding, :string, allow_nil?: false, default: "json_ietf", public?: true
    attribute :variables, {:array, :map}, allow_nil?: false, default: [], public?: true

    attribute :vendor_syntaxes, {:array, :string},
      allow_nil?: false,
      default: ["cisco_ios"],
      public?: true

    attribute :timeout_seconds, :integer, allow_nil?: false, default: 60, public?: true
    attribute :created_by_actor_id, :uuid, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_name, [:name]
  end
end
