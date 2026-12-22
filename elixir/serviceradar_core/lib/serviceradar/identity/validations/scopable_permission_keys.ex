defmodule ServiceRadar.Identity.Validations.ScopablePermissionKeys do
  @moduledoc """
  Validates a device group grant's permission keys.

  Every key must be known to the RBAC catalog (the same check as
  `ServiceRadar.Identity.Validations.PermissionKeys`, so an unknown key is
  reported the same way everywhere) and must be scopable: one of
  `ServiceRadar.Identity.RBAC.AuthorizationContext.scopable_permissions/0`. A
  grant must list at least one key.

  The table's check constraint enforces the same set, so a write that bypasses
  this validation still cannot store a non-scopable key.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.Validations.PermissionKeys

  @impl true
  def validate(changeset, opts, context) do
    with :ok <- PermissionKeys.validate(changeset, opts, context) do
      changeset
      |> permissions()
      |> check_scopable()
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp permissions(changeset) do
    Ash.Changeset.get_attribute(changeset, :permissions) ||
      Map.get(changeset.data, :permissions) || []
  end

  defp check_scopable([]),
    do: {:error, field: :permissions, message: "must list at least one permission"}

  defp check_scopable(permissions) do
    case Enum.reject(permissions, &AuthorizationContext.scopable?/1) do
      [] ->
        :ok

      keys ->
        {:error,
         field: :permissions,
         message:
           "not scopable to a device group: #{Enum.join(keys, ", ")} (allowed: " <>
             "#{Enum.join(AuthorizationContext.scopable_permissions(), ", ")})"}
    end
  end
end
