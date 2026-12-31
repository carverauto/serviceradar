defmodule ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission do
  @moduledoc """
  Ash policy check enforcing kind-specific NCM permissions on `NcmExecution`
  and `Script`:
  - `:backup` / `:diagnostic` -> `ncm.diagnostics.run`
  - `:script` -> `ncm.scripts.execute` (plus `ncm.configs.restore` when
    `rollback_on_failure` is enabled)
  - `:restore` -> `ncm.configs.restore`
  """

  use Ash.Policy.SimpleCheck

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.NetworkConfig.Script

  @impl true
  def describe(_opts), do: "actor holds the NCM permission required for this execution kind"

  @impl true
  def match?(nil, _context, _opts), do: false
  def match?(%{role: :system}, _context, _opts), do: true

  def match?(actor, %{changeset: %Ash.Changeset{resource: Script} = changeset}, _opts) do
    if RBAC.has_permission?(actor, "ncm.scripts.execute") do
      rollback? = Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true
      not rollback? or RBAC.has_permission?(actor, "ncm.configs.restore")
    else
      false
    end
  end

  def match?(actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    kind = Ash.Changeset.get_attribute(changeset, :kind)

    case permission_for_kind(kind) do
      nil ->
        false

      perm ->
        if RBAC.has_permission?(actor, perm) do
          rollback? =
            kind == :script and
              Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true

          not rollback? or RBAC.has_permission?(actor, "ncm.configs.restore")
        else
          false
        end
    end
  end

  def match?(_actor, _context, _opts), do: false

  @spec permission_for_kind(atom() | String.t() | nil) :: String.t() | nil
  def permission_for_kind(kind) when kind in [:backup, "backup", :diagnostic, "diagnostic"],
    do: "ncm.diagnostics.run"

  def permission_for_kind(kind) when kind in [:script, "script"], do: "ncm.scripts.execute"
  def permission_for_kind(kind) when kind in [:restore, "restore"], do: "ncm.configs.restore"
  def permission_for_kind(_), do: nil
end
