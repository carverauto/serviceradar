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
    rollback? = Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true
    actor_has_all_permissions?(actor, required_permissions(:script, rollback?))
  end

  def match?(actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    kind = Ash.Changeset.get_attribute(changeset, :kind)
    rollback? = Ash.Changeset.get_attribute(changeset, :rollback_on_failure) == true
    actor_has_all_permissions?(actor, required_permissions(kind, rollback?))
  end

  def match?(_actor, _context, _opts), do: false

  @spec required_permissions(atom() | String.t() | nil, boolean()) :: [String.t()] | nil
  def required_permissions(kind, rollback_on_failure \\ false)

  def required_permissions(kind, true) when kind in [:script, "script"],
    do: ["ncm.scripts.execute", "ncm.configs.restore"]

  def required_permissions(kind, _rollback) do
    case permission_for_kind(kind) do
      nil -> nil
      perm -> [perm]
    end
  end

  defp actor_has_all_permissions?(_actor, nil), do: false

  defp actor_has_all_permissions?(actor, perms) when is_list(perms) do
    Enum.all?(perms, &RBAC.has_permission?(actor, &1))
  end

  @spec permission_for_kind(atom() | String.t() | nil) :: String.t() | nil
  def permission_for_kind(kind) when kind in [:backup, "backup", :diagnostic, "diagnostic"],
    do: "ncm.diagnostics.run"

  def permission_for_kind(kind) when kind in [:script, "script"], do: "ncm.scripts.execute"
  def permission_for_kind(kind) when kind in [:restore, "restore"], do: "ncm.configs.restore"
  def permission_for_kind(_), do: nil
end
