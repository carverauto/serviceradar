defmodule ServiceRadarWebNGWeb.DeviceLive.BulkActionsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.BulkActions

  @moduletag :db_free

  defp render_actions(permissions, overrides \\ []) do
    assigns =
      Keyword.merge(
        [
          selected_count: 1,
          select_all_matching: false,
          total_matching_count: nil,
          srql: %{},
          current_scope: %Scope{user: %{id: "user-1"}, permissions: MapSet.new(permissions)},
          effective_count: 1,
          ansible_ineligible_count: 0,
          northbound_device_actions_loading: false,
          run_action_disabled?: false,
          run_action_title: "Run action for selected devices"
        ],
        overrides
      )

    render_component(&BulkActions.render/1, assigns)
  end

  test "Ansible launch permission exposes only the canonical playbook launch" do
    html = render_actions(["ansible.runs.launch"])

    assert html =~ "Run playbook"
    assert html =~ ~s(phx-click="launch_ansible_for_selection")
    refute html =~ "Run Action"
    refute html =~ ~s(phx-click="run_action_for_selection")
  end

  test "Run playbook is enabled when selected devices are AWX-managed and disabled otherwise" do
    enabled_button =
      ["ansible.runs.launch"]
      |> render_actions(ansible_ineligible_count: 0)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button[phx-click='launch_ansible_for_selection']")

    assert LazyHTML.attribute(enabled_button, "disabled") == []
    assert LazyHTML.attribute(enabled_button, "title") == ["Launch a reviewed playbook for selected devices"]

    disabled_button =
      ["ansible.runs.launch"]
      |> render_actions(selected_count: 2, effective_count: 2, ansible_ineligible_count: 1)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button[phx-click='launch_ansible_for_selection']")

    assert LazyHTML.attribute(disabled_button, "disabled") == [""]

    assert LazyHTML.attribute(disabled_button, "title") == [
             "Only devices discovered or imported from AWX / Ansible can run playbooks " <>
               "(1 selected not AWX-managed)"
           ]
  end

  test "northbound launch permission exposes only the provider-neutral action" do
    html = render_actions(["northbound.actions.launch"])

    assert html =~ "Run Action"
    assert html =~ ~s(phx-click="run_action_for_selection")
    refute html =~ "Run playbook"
    refute html =~ ~s(phx-click="launch_ansible_for_selection")
  end
end
