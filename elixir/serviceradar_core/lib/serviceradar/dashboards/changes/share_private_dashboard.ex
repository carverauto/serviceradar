defmodule ServiceRadar.Dashboards.Changes.SharePrivateDashboard do
  @moduledoc """
  Makes a private authored dashboard shared when a user grant is added to it.

  A grant on a private dashboard confers nothing, so the grant and the
  visibility change commit together. The dashboard row is locked first, which
  serializes the grant with an owner switching visibility. The visibility change
  runs as the granting actor, so the actor's own authority and history apply.

  Group grants go through `ServiceRadarWebNG.Dashboards.GroupAccess`, which
  does the same.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.AuthoredDashboard

  @boundary_context %{dashboard_group_access_boundary_owned: true}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &share_target/1)
  end

  defp share_target(changeset) do
    case lock_dashboard(Ash.Changeset.get_attribute(changeset, :dashboard_id)) do
      {:ok, %{visibility: :private} = dashboard} -> share(changeset, dashboard)
      {:ok, _dashboard} -> changeset
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp lock_dashboard(dashboard_id) do
    AuthoredDashboard
    |> Ash.Query.for_read(:by_id, %{id: dashboard_id})
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: SystemActor.system(:dashboard_authorization))
  end

  # The actor is read here, not from the change context: callers may pass it to
  # `Ash.create/2`, after the changeset was built.
  defp share(%{context: %{private: private}} = changeset, dashboard) do
    dashboard
    |> Ash.Changeset.for_update(:set_shared_for_local_group_access, %{},
      context: @boundary_context
    )
    |> Ash.update(
      actor: private[:actor],
      authorize?: private[:authorize?] != false,
      return_notifications?: true
    )
    |> case do
      {:ok, _dashboard, notifications} ->
        {changeset, %{notifications: notifications}}

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end
end
