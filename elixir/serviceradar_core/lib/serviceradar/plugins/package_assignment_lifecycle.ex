defmodule ServiceRadar.Plugins.PackageAssignmentLifecycle do
  @moduledoc """
  Maintains assignment state when plugin packages leave service.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage

  require Ash.Query

  @doc """
  Revokes `package` and disables every enabled assignment of it, or does
  neither.

  The revocation is authorized with `opts`, the caller's own Ash options, which
  must include `:actor`; that actor is recorded as `disabled_by`. The
  assignments, policy-owned ones included, are then disabled as the system,
  because only the system may change a policy-owned assignment. Each records the
  reason `package_revoked`. They go through `:retract`, so stored
  params that no longer validate cannot block a revocation.
  """
  @spec revoke(PluginPackage.t(), map(), keyword()) ::
          {:ok, PluginPackage.t()} | {:error, term()}
  def revoke(%PluginPackage{} = package, attrs, opts) do
    NotificationQueue.transact([PluginPackage, PluginAssignment], fn ->
      with {:ok, revoked} <-
             package |> Ash.Changeset.for_update(:revoke, attrs) |> Ash.update(opts),
           :ok <- disable_assignments(revoked, actor_id(Keyword.fetch!(opts, :actor))) do
        revoked
      end
    end)
  end

  # `FOR UPDATE` re-checks the filter on a row that changed while it waited, so
  # an assignment a reconcile has just moved to another package is left alone.
  defp disable_assignments(%PluginPackage{id: package_id}, disabled_by) do
    actor = SystemActor.system(:plugin_package_assignment_disable)

    PluginAssignment
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(plugin_package_id == ^package_id and enabled == true)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock("FOR UPDATE")
    |> Ash.read(actor: actor)
    |> case do
      {:ok, assignments} -> retract_all(assignments, disabled_by, actor)
      {:error, error} -> {:error, error}
    end
  end

  defp retract_all(assignments, disabled_by, actor) do
    attrs = %{disabled_reason: :package_revoked, disabled_by: disabled_by}

    Enum.reduce_while(assignments, :ok, fn assignment, :ok ->
      assignment
      |> Ash.Changeset.for_update(:retract, attrs, actor: actor)
      |> Ash.update(actor: actor)
      |> case do
        {:ok, _retracted} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp actor_id(%{id: id}) when not is_nil(id), do: to_string(id)
  defp actor_id(_actor), do: nil
end
