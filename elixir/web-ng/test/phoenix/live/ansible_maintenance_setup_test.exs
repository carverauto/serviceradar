defmodule ServiceRadarWebNGWeb.AnsibleMaintenanceSetupTest do
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.Settings.AnsibleLive.MaintenanceSetup

  @moduletag :db_free

  test "rejects unknown or ambiguous selection without starting an AWX request" do
    sites = [%{playbook_id: "a", inventory_id: 1}, %{playbook_id: "b", inventory_id: 1}]
    socket = %Socket{assigns: %{__changed__: %{}, stage: :idle, scope: nil, sites: sites, token: make_ref()}}

    for ids <- [[], ["a", "b"], ["unknown"], ["a", "a"], "a"] do
      assert {:noreply, updated} = MaintenanceSetup.handle_event("review", %{"sites" => ids}, socket)
      assert updated.assigns.stage == :idle
      assert updated.assigns.error
    end

    assert {:noreply, ^socket} = MaintenanceSetup.handle_event("approve", %{"digest" => "fake"}, socket)
  end

  test "ignores late review and clears approval on verification failure" do
    token = make_ref()
    socket = %Socket{assigns: %{__changed__: %{}, stage: :preparing, token: token}}
    assert {:noreply, ^socket} = MaintenanceSetup.handle_async({:prepare, make_ref()}, {:ok, {:ok, %{}}}, socket)

    prepared = {:ok, {:ok, %{review_digest: "trusted", sites: []}}}
    assert {:noreply, review} = MaintenanceSetup.handle_async({:prepare, token}, prepared, socket)

    assert review.assigns.stage == :review

    assert {:noreply, failed} =
             MaintenanceSetup.handle_async({:save, token}, {:ok, {:error, :binding_review_changed}}, %{
               review
               | assigns: %{review.assigns | stage: :saving}
             })

    assert failed.assigns.stage == :idle
    assert failed.assigns.error
    refute failed.assigns.review
  end
end
