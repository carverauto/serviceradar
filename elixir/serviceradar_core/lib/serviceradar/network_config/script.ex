defmodule ServiceRadar.NetworkConfig.Script do
  @moduledoc """
  Unified parameterized Command Script supporting Chasm CLI templates
  (`cli_chasm`), atomic gNMI/YANG `SetRequest` operations (`gnmi_set`), and
  mixed-fleet `dual` scripts sharing one typed variable schema.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.NetworkConfig.GnmiCompiler
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @supported_execution_kinds ~w(cli_chasm gnmi_set dual)

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @execute_check {ActorHasPermission, permission: "ncm.scripts.execute"}

  postgres do
    table "ncm_scripts"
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
        :gnmi_operations,
        :variables,
        :vendor_syntaxes,
        :pre_backup,
        :post_backup,
        :approval_required,
        :rollback_on_failure,
        :timeout_seconds,
        :created_by_actor_id,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_script(changeset) end
    end

    update :update do
      require_atomic? false

      accept [
        :description,
        :execution_kind,
        :cli_template,
        :gnmi_operations,
        :variables,
        :vendor_syntaxes,
        :pre_backup,
        :post_backup,
        :approval_required,
        :rollback_on_failure,
        :timeout_seconds,
        :metadata
      ]

      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_script(changeset) end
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

  defp validate_script(changeset) do
    exec_kind = Ash.Changeset.get_attribute(changeset, :execution_kind) || "cli_chasm"
    cli_template = Ash.Changeset.get_attribute(changeset, :cli_template) || ""
    gnmi_ops = Ash.Changeset.get_attribute(changeset, :gnmi_operations) || []
    vars = Ash.Changeset.get_attribute(changeset, :variables) || []
    syntaxes = Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) || []
    pre_backup = Ash.Changeset.get_attribute(changeset, :pre_backup)
    rollback? = Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true
    timeout = Ash.Changeset.get_attribute(changeset, :timeout_seconds)

    with true <-
           exec_kind in @supported_execution_kinds ||
             {:error, ["unsupported execution_kind '#{exec_kind}'"]},
         :ok <- ChasmCompiler.validate_variable_definitions(vars),
         :ok <- validate_cli_part(exec_kind, cli_template, vars),
         :ok <- validate_gnmi_part(exec_kind, gnmi_ops, vars) do
      validate_script_bounds(exec_kind, syntaxes, pre_backup, rollback?, timeout)
    else
      {:error, errs} when is_list(errs) ->
        {:error, field: :variables, message: Enum.join(errs, "; ")}

      {:error, msg} ->
        {:error, field: :execution_kind, message: to_string(msg)}
    end
  end

  defp validate_cli_part("gnmi_set", _tpl, _vars), do: :ok

  defp validate_cli_part(_kind, cli_template, vars) do
    if String.trim(cli_template) == "" do
      {:error, ["cli_template is required for cli_chasm and dual scripts"]}
    else
      ChasmCompiler.validate_template_references(cli_template, vars)
    end
  end

  defp validate_gnmi_part("cli_chasm", _ops, _vars), do: :ok

  defp validate_gnmi_part(_kind, gnmi_ops, vars) do
    GnmiCompiler.validate_operations(gnmi_ops, vars)
  end

  defp validate_script_bounds(exec_kind, syntaxes, pre_backup, rollback?, timeout) do
    cond do
      not is_integer(timeout) or timeout < 1 ->
        {:error, field: :timeout_seconds, message: "timeout_seconds must be a positive integer"}

      exec_kind != "gnmi_set" and syntaxes == [] ->
        {:error, field: :vendor_syntaxes, message: "at least one vendor_syntax is required"}

      exec_kind != "gnmi_set" and
          Enum.any?(syntaxes, &(not ChasmCompiler.supported_vendor?(&1))) ->
        bad = Enum.find(syntaxes, &(not ChasmCompiler.supported_vendor?(&1)))
        {:error, field: :vendor_syntaxes, message: "unsupported vendor_syntax '#{bad}'"}

      rollback? and pre_backup != true ->
        {:error,
         field: :rollback_on_failure,
         message: "rollback_on_failure requires pre_backup to be enabled"}

      rollback? and exec_kind == "cli_chasm" and
          Enum.any?(syntaxes, &(ChasmCompiler.validate_restore_vendor(&1) != :ok)) ->
        bad_rb = Enum.find(syntaxes, &(ChasmCompiler.validate_restore_vendor(&1) != :ok))

        {:error,
         field: :rollback_on_failure,
         message: "rollback_on_failure is not supported for vendor_syntax '#{bad_rb}'"}

      true ->
        :ok
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_id], @view_check)
    action_with_permission([:destroy], @execute_check)

    policy action([:create, :update]) do
      authorize_if ExecutionKindPermission
    end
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

    attribute :gnmi_operations, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :variables, {:array, :map}, allow_nil?: false, default: [], public?: true

    attribute :vendor_syntaxes, {:array, :string},
      allow_nil?: false,
      default: ["cisco_ios"],
      public?: true

    attribute :pre_backup, :boolean, allow_nil?: false, default: true, public?: true
    attribute :post_backup, :boolean, allow_nil?: false, default: true, public?: true
    attribute :approval_required, :boolean, allow_nil?: false, default: true, public?: true
    attribute :rollback_on_failure, :boolean, allow_nil?: false, default: false, public?: true
    attribute :timeout_seconds, :integer, allow_nil?: false, default: 90, public?: true
    attribute :created_by_actor_id, :uuid, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_name, [:name]
  end
end
