defmodule ServiceRadarWebNG.ScanPolicyHelpers do
  @moduledoc "A restricted ad-hoc scan policy, and a user it applies to, for database tests."

  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Scans.ScanPolicySettings
  alias ServiceRadar.Scans.ScanRun
  alias ServiceRadarWebNG.AshTestHelpers

  require Ash.Query

  @doc "Stores the scan policy that restricts ad-hoc scans to inventory."
  def restrict_scans_to_inventory! do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: AshTestHelpers.system_actor())
  end

  @doc """
  A viewer whose role profile adds the right to run scans and `extra_permissions`,
  and who may not read the scan policy.
  """
  def scan_viewer_fixture(extra_permissions \\ []) do
    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "scan-viewer-#{System.unique_integer([:positive])}",
          permissions: ["devices.view", "scans.read", "scans.execute"] ++ extra_permissions
        },
        actor: AshTestHelpers.system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    User.update_role_profile!(AshTestHelpers.viewer_user_fixture(), %{role_profile_id: profile.id},
      actor: AshTestHelpers.system_actor()
    )
  end

  @doc "Every scan run stored for the agent."
  def scan_runs(agent_id), do: ScanRun.by_agent!(agent_id, actor: AshTestHelpers.system_actor())

  @doc "The target list of every ad-hoc scan command recorded for the agent."
  def scan_command_targets(agent_id) do
    AgentCommand
    |> Ash.Query.filter(agent_id == ^agent_id and command_type == "scan.run_adhoc")
    |> Ash.read!(actor: AshTestHelpers.system_actor())
    |> Enum.map(& &1.payload["targets"])
  end
end
