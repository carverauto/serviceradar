defmodule ServiceRadar.NetworkConfig.Diagnostic do
  @moduledoc """
  Parameterized read-only CLI Diagnostic (`show ...` capture) compiled into a
  vendor Chasm FSM.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.Policies.Checks.ActorHasPermission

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
        :cli_template,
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
        :cli_template,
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
    cli_template = Ash.Changeset.get_attribute(changeset, :cli_template) || ""
    vars = Ash.Changeset.get_attribute(changeset, :variables) || []
    syntaxes = Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) || []
    timeout = Ash.Changeset.get_attribute(changeset, :timeout_seconds)

    if not is_integer(timeout) or timeout < 1 do
      {:error, field: :timeout_seconds, message: "timeout_seconds must be a positive integer"}
    else
      case ChasmCompiler.validate_diagnostic_template(cli_template, vars, syntaxes) do
        :ok -> :ok
        {:error, errs} -> {:error, field: :cli_template, message: Enum.join(errs, "; ")}
      end
    end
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
    attribute :cli_template, :string, allow_nil?: false, public?: true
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
