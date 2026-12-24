defmodule ServiceRadarWebNG.Plugins.PluginUpdatePoliciesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AssignmentOwner
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginTargetPolicy
  alias ServiceRadarWebNG.Plugins.PluginUpdatePolicies
  alias ServiceRadarWebNGWeb.Plugins.UpdatePolicyComponents

  @moduletag :db_free

  test "a credential rule's assignment follows the rule, whatever policy its row stores" do
    current = package("1.0.0")

    for policy_id <- [
          "network-credential-rule:rule-1:inventory",
          AssignmentOwner.consolidated_policy_id("example-check", "inventory")
        ] do
      assignment = assignment(current, source: :policy, policy_id: policy_id, update_policy: :pinned)

      view = view(assignment, [current, package("1.1.0")])
      assert %{owner: :credential_rule, update_policy: :track_latest_approved, notes: []} = view

      html = render(assignment, view)
      assert html =~ "automatic updates"
      assert html =~ "follows its credential rule"
      refute html =~ "pinned"
      refute html =~ "set_update_policy"
    end
  end

  test "a target policy decides for the assignments it owns" do
    current = package("1.0.0")

    policy = %PluginTargetPolicy{
      id: Ecto.UUID.generate(),
      name: "Example policy",
      update_policy: :track_latest_approved
    }

    assignment = assignment(current, source: :policy, policy_id: policy.id, update_policy: :pinned)
    policy_id = policy.id

    view = view(assignment, [current], [policy])
    assert %{owner: {:target_policy, ^policy_id}, update_policy: :track_latest_approved} = view

    html = render(assignment, view)
    assert html =~ "set by policy Example policy"
    assert html =~ ~s(phx-value-owner="target_policy")
    assert html =~ ~s(phx-value-id="#{policy_id}")
    assert html =~ ~s(phx-value-policy="pinned")
  end

  test "an assignment whose policy is gone claims no update policy" do
    current = package("1.0.0")
    assignment = assignment(current, source: :policy, policy_id: Ecto.UUID.generate(), update_policy: :pinned)

    view = view(assignment, [current])
    assert %{owner: :unknown, update_policy: nil, notes: []} = view
    refute render(assignment, view) =~ "pinned"
  end

  test "a pinned assignment says which version it is not updating to" do
    current = package("1.0.0")
    assignment = assignment(current, update_policy: :pinned)

    assert view(assignment, [current, package("1.1.0"), package("1.2.0-rc.1")]).notes ==
             ["Not updating to 1.1.0: this version is pinned."]

    assert view(assignment, [current]).notes == []
  end

  test "a tracking assignment says that a newer version waits for approval" do
    current = package("1.0.0")
    assignment = assignment(current)
    widened = %{"auto_approval" => %{"reason" => "grant_widened"}}

    for {metadata, note} <- [
          {widened, "Version 1.1.0 is waiting for approval of new permissions."},
          {%{}, "Version 1.1.0 is waiting for approval."}
        ] do
      staged = package("1.1.0", status: :staged, source_metadata: metadata)
      assert view(assignment, [current, staged]).notes == [note]
    end

    old_staged = package("0.9.0", status: :staged)
    assert view(assignment, [current, old_staged]).notes == []
  end

  test "a tracking assignment says why its last update was rolled back" do
    current = package("1.0.0")
    candidate = package("1.1.0")
    assignment = assignment(current)

    rollout = %AddonRollout{
      source_type: :assignment,
      source_id: assignment.id,
      candidate_plugin_package_id: candidate.id,
      state: :rolled_back,
      blocked_reason: "candidate_reported_unhealthy"
    }

    note = ["The last update, to 1.1.0, was rolled back: candidate reported unhealthy."]
    assert view(assignment, [current, candidate], [], [rollout]).notes == note

    # A newer version is eligible again, and a running rollout has not failed.
    assert view(assignment, [current, candidate, package("1.2.0")], [], [rollout]).notes == []
    assert view(assignment, [current, candidate], [], [%{rollout | state: :running}]).notes == []
  end

  test "the control is offered only to someone who can manage assignments" do
    current = package("1.0.0")
    assignment = assignment(current, update_policy: :pinned)
    view = view(assignment, [current])

    assert render(assignment, view) =~ "Enable auto-update"
    refute render(assignment, view, false) =~ "set_update_policy"
  end

  defp view(assignment, packages, policies \\ [], rollouts \\ []) do
    [assignment]
    |> PluginUpdatePolicies.describe(packages, policies, rollouts)
    |> Map.fetch!(assignment.id)
  end

  defp render(assignment, view, can_manage \\ true) do
    render_component(&UpdatePolicyComponents.update_policy_status/1, assignment_id: assignment.id, view: view) <>
      render_component(&UpdatePolicyComponents.update_policy_button/1,
        assignment_id: assignment.id,
        view: view,
        can_manage: can_manage
      )
  end

  defp package(version, attrs \\ []) do
    struct!(
      %PluginPackage{
        id: Ecto.UUID.generate(),
        plugin_id: "example-check",
        version: version,
        status: :approved,
        source_metadata: %{}
      },
      attrs
    )
  end

  defp assignment(package, attrs \\ []) do
    struct!(
      %PluginAssignment{
        id: Ecto.UUID.generate(),
        plugin_id: package.plugin_id,
        plugin_package_id: package.id,
        source: :manual,
        update_policy: :track_latest_approved
      },
      attrs
    )
  end
end
