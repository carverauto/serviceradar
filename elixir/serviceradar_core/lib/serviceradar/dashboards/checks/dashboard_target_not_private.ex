defmodule ServiceRadar.Dashboards.Checks.DashboardTargetNotPrivate do
  @moduledoc """
  Verifies that the authored dashboard a new child row belongs to is not private.

  Filter checks cannot constrain creates because there is no child row yet, so
  this check loads the target dashboard id from the changeset.
  """

  use Ash.Policy.SimpleCheck

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.AuthoredDashboard

  @impl true
  def describe(_opts), do: "target authored dashboard is not private"

  @impl true
  def match?(_actor, %{changeset: %Ash.Changeset{} = changeset}, _opts) do
    with dashboard_id when not is_nil(dashboard_id) <-
           Ash.Changeset.get_attribute(changeset, :dashboard_id),
         {:ok, %AuthoredDashboard{visibility: visibility}} <- load_dashboard(dashboard_id) do
      visibility != :private
    else
      _ -> false
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp load_dashboard(dashboard_id) do
    AuthoredDashboard
    |> Ash.Query.for_read(:by_id, %{id: dashboard_id})
    |> Ash.read_one(actor: SystemActor.system(:dashboard_authorization))
  end
end
