defmodule ServiceRadar.Edge.CollectorDeploymentStatus do
  @moduledoc """
  Installation state calculation for collector packages.

  Attested Kubernetes and Docker Compose collectors enroll directly via
  `CollectorAttestation` without creating a `ComponentOperation`, so an
  installed, unblocked package reports `"installed"` even when no operation
  row exists. Revoked packages and blocked components still resolve to
  `"revoked"`, and edge-host push deployments follow
  `ServiceRadar.Edge.ManagedDeploymentStatus`.
  """
  use Ash.Resource.Calculation

  @impl true
  def expression(_opts, _context) do
    expr(
      cond do
        type(status, :string) == "revoked" ->
          type(status, :string)

        is_nil(managed_component.component_id) ->
          type(status, :string)

        managed_component.blocked ->
          "revoked"

        deployment_mode in [:kubernetes, :docker_compose] and status == :installed ->
          "installed"

        exists(managed_component.installed_operations, true) ->
          "installed"

        is_nil(managed_component.current_operation.id) ->
          "pending"

        managed_component.current_operation.generation != managed_component.generation ->
          "pending"

        managed_component.current_operation.status == :failed ->
          "failed"

        true ->
          "installing"
      end
    )
  end
end
