defmodule ServiceRadar.NetworkConfig.Script do
  @moduledoc """
  OpenText NA-style parameterized CLI Command Script compiled into a vendor
  Chasm FSM with `mode: "C_SEQUENCE"`.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.Policies.Checks.ActorHasPermission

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
        :cli_template,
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
        :cli_template,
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
    cli_template = Ash.Changeset.get_attribute(changeset, :cli_template) || ""
    vars = Ash.Changeset.get_attribute(changeset, :variables) || []
    syntaxes = Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) || []
    pre_backup = Ash.Changeset.get_attribute(changeset, :pre_backup)
    rollback? = Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true
    timeout = Ash.Changeset.get_attribute(changeset, :timeout_seconds)

    with :ok <- ChasmCompiler.validate_variable_definitions(vars),
         :ok <- ChasmCompiler.validate_template_references(cli_template, vars) do
      cond do
        not is_integer(timeout) or timeout < 1 ->
          {:error, field: :timeout_seconds, message: "timeout_seconds must be a positive integer"}

        syntaxes == [] ->
          {:error, field: :vendor_syntaxes, message: "at least one vendor_syntax is required"}

        bad = Enum.find(syntaxes, &(not ChasmCompiler.supported_vendor?(&1))) ->
          {:error, field: :vendor_syntaxes, message: "unsupported vendor_syntax '#{bad}'"}

        rollback? and pre_backup != true ->
          {:error,
           field: :rollback_on_failure,
           message: "rollback_on_failure requires pre_backup to be enabled"}

        rollback? and
            Enum.any?(syntaxes, &(ChasmCompiler.validate_restore_vendor(&1) != :ok)) ->
          bad_rb = Enum.find(syntaxes, &(ChasmCompiler.validate_restore_vendor(&1) != :ok))

          {:error,
           field: :rollback_on_failure,
           message: "rollback_on_failure is not supported for vendor_syntax '#{bad_rb}'"}

        true ->
          :ok
      end
    else
      {:error, errs} -> {:error, field: :variables, message: Enum.join(errs, "; ")}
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
    attribute :cli_template, :string, allow_nil?: false, public?: true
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
