defmodule ServiceRadarWebNG.Dashboards.UserAccess do
  @moduledoc """
  Adds user grants to authored dashboards and audits them.

  `ServiceRadar.Dashboards.Changes.SharePrivateDashboard` makes a private target
  shared in the grant's own transaction; the audit event reports whether it did.
  """

  alias ServiceRadar.Dashboards.DashboardAccessGrant
  alias ServiceRadar.Events.AuditWriter

  # A lost audit record is logged and counted by AuditWriter and must not undo
  # the committed grant, so its result is not returned.
  @spec grant(term(), map(), keyword()) :: {:ok, DashboardAccessGrant.t()} | {:error, term()}
  def grant(scope, attrs, opts \\ []) when is_map(attrs) do
    audit_writer = Keyword.get(opts, :audit_writer, &AuditWriter.write/1)
    changeset = Ash.Changeset.for_create(DashboardAccessGrant, :create, attrs)

    with {:ok, grant} <- create(changeset, scope) do
      _ = audit_writer.(audit_opts(scope, grant))
      {:ok, grant}
    end
  end

  defp create(changeset, nil), do: Ash.create(changeset)
  defp create(changeset, scope), do: Ash.create(changeset, scope: scope)

  defp audit_opts(scope, grant) do
    [
      action: :grant_user_access,
      resource_type: "dashboard_user_access",
      resource_id: grant.dashboard_id,
      actor: scope && Map.get(scope, :user),
      details: %{
        source: :authored,
        user_id: grant.subject_user_id,
        access: grant.access,
        visibility_changed: Ash.Resource.get_metadata(grant, :visibility_changed?) == true
      }
    ]
  end
end
