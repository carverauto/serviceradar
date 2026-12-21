defmodule ServiceRadar.Identity.DeviceGroupGrantPolicy do
  @moduledoc """
  Transaction boundary for device group grant lifecycle mutations.

  Each mutation reconstructs the caller's authority (`settings.rbac.manage`)
  from persistence, runs in its own transaction, and after commit invalidates
  the cached authorization context of every member of the affected user group
  and records an audit event (`ServiceRadar.Identity.PrivilegeMutationEffects`).
  Revoking a grant therefore applies on the member's next request, not after
  the cache TTL.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.PrivilegeMutationEffects
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadar.Repo

  @permission "settings.rbac.manage"
  @boundary_context %{privilege_boundary_owned: true}

  @spec create(map(), map(), keyword()) :: {:ok, DeviceGroupGrant.t()} | {:error, term()}
  def create(scope, attrs, opts \\ [])

  def create(scope, attrs, opts) when is_map(attrs) and is_list(opts) do
    boundary(scope, opts, fn actor -> create_in_transaction(actor, attrs) end)
  end

  def create(_scope, _attrs, _opts), do: {:error, :invalid_attributes}

  @spec update(map(), String.t(), map(), keyword()) ::
          {:ok, DeviceGroupGrant.t()} | {:error, term()}
  def update(scope, grant_id, attrs, opts \\ [])

  def update(scope, grant_id, attrs, opts)
      when is_binary(grant_id) and is_map(attrs) and is_list(opts) do
    boundary(scope, opts, fn actor -> update_in_transaction(actor, grant_id, attrs) end)
  end

  def update(_scope, _grant_id, _attrs, _opts), do: {:error, :invalid_attributes}

  @spec delete(map(), String.t(), keyword()) :: {:ok, DeviceGroupGrant.t()} | {:error, term()}
  def delete(scope, grant_id, opts \\ [])

  def delete(scope, grant_id, opts) when is_binary(grant_id) and is_list(opts) do
    boundary(scope, opts, fn actor -> delete_in_transaction(actor, grant_id) end)
  end

  def delete(_scope, _grant_id, _opts), do: {:error, :invalid_attributes}

  defp boundary(scope, opts, tx_fun) do
    if Repo.in_transaction?() do
      {:error, :outer_transaction_not_supported}
    else
      PrivilegeMutationEffects.run(scope, @permission, tx_fun, opts)
    end
  end

  defp create_in_transaction(actor, attrs) do
    attrs = Map.take(attrs, [:user_group_id, :device_group_id, :permissions, :metadata])

    with {:ok, grant} <-
           DeviceGroupGrant
           |> Ash.Changeset.for_create(:create, attrs, actor: actor, context: @boundary_context)
           |> Ash.create(actor: actor),
         {:ok, user_ids} <- member_ids(grant.user_group_id) do
      {:ok, grant, user_ids, audit_opts(:create, grant, actor, %{})}
    end
  end

  defp update_in_transaction(actor, grant_id, attrs) do
    attrs = Map.take(attrs, [:permissions, :metadata])

    with {:ok, grant} <- locked_grant(actor, grant_id),
         {:ok, updated} <-
           grant
           |> Ash.Changeset.for_update(:update, attrs, actor: actor, context: @boundary_context)
           |> Ash.update(actor: actor),
         {:ok, user_ids} <- member_ids(grant.user_group_id) do
      details = %{from_permissions: grant.permissions, to_permissions: updated.permissions}
      {:ok, updated, user_ids, audit_opts(:update, updated, actor, details)}
    end
  end

  defp delete_in_transaction(actor, grant_id) do
    with {:ok, grant} <- locked_grant(actor, grant_id),
         {:ok, user_ids} <- member_ids(grant.user_group_id),
         :ok <-
           grant
           |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor, context: @boundary_context)
           |> Ash.destroy(actor: actor) do
      {:ok, grant, user_ids, audit_opts(:delete, grant, actor, %{})}
    end
  end

  defp locked_grant(actor, grant_id) do
    DeviceGroupGrant
    |> Ash.Query.for_read(:by_id, %{id: grant_id}, actor: actor)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, nil} -> {:error, :device_group_grant_not_found}
      result -> result
    end
  end

  # Whose cached context to invalidate is an effect of the mutation the caller is
  # already authorized for, not a read the caller makes, so it runs as the system.
  defp member_ids(user_group_id) do
    actor = SystemActor.system(:device_group_grant_policy)

    UserGroupMembership
    |> Ash.Query.for_read(:for_group_privilege_boundary, %{group_id: user_group_id}, actor: actor)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, memberships} -> {:ok, Enum.map(memberships, & &1.user_id)}
      {:error, _reason} = error -> error
    end
  end

  defp audit_opts(action, grant, actor, details) do
    [
      action: action,
      resource_type: "device_group_grant",
      resource_id: grant.id,
      resource_name: "#{grant.user_group_id} -> #{grant.device_group_id}",
      actor: actor,
      details:
        Map.merge(
          %{
            user_group_id: grant.user_group_id,
            device_group_id: grant.device_group_id,
            permissions: grant.permissions
          },
          details
        )
    ]
  end
end
