defmodule ServiceRadar.Monitoring.AlertTest do
  @moduledoc """
  Tests for Alert resource and state machine transitions.

  Verifies:
  - Alert creation and triggering
  - State machine transitions (pending -> acknowledged -> resolved)
  - Escalation flow (pending -> escalated)
  - Suppression and reopening
  - Policy enforcement for each action
  """
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias Ash.Error.Forbidden
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadarWebNG.AccountsFixtures

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  describe "alert creation" do
    test "can trigger an alert with required fields" do
      actor = system_actor()
      # Note: Create policy authorization is tested separately
      # Here we test the action functionality
      result =
        Alert
        |> Ash.Changeset.for_create(
          :trigger,
          %{
            title: "High CPU Usage",
            severity: :warning,
            source_type: :device
          },
          actor: actor
        )
        |> Ash.create()

      assert {:ok, alert} = result
      assert alert.title == "High CPU Usage"
      assert alert.severity == :warning
      assert alert.status == :pending
      assert alert.triggered_at
    end

    test "creates alert with default pending status" do
      alert = alert_fixture()

      assert alert.status == :pending
    end

    test "sets triggered_at timestamp on creation" do
      alert = alert_fixture()

      # Verify triggered_at is set and is recent (within last minute)
      assert alert.triggered_at
      assert DateTime.diff(DateTime.utc_now(), alert.triggered_at, :second) < 60
    end

    test "supports all severity levels" do
      for severity <- [:info, :warning, :critical, :emergency] do
        alert = alert_fixture(%{severity: severity})
        assert alert.severity == severity
      end
    end

    test "suppresses alerts for inactive devices" do
      device = device_fixture(%{is_active: false})

      result =
        Alert
        |> Ash.Changeset.for_create(
          :trigger,
          %{
            title: "Inactive device CPU",
            severity: :warning,
            source_type: :device,
            device_uid: device.uid
          },
          actor: system_actor()
        )
        |> Ash.create()

      assert {:error, %Ash.Error.Invalid{} = error} = result
      assert Exception.message(error) =~ "device is marked out of service"
    end
  end

  describe "acknowledge transition" do
    setup do
      alert = alert_fixture()
      {:ok, alert: alert}
    end

    test "operator can acknowledge pending alert", %{alert: alert} do
      actor = operator_actor()

      result =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "operator@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:ok, updated} = result
      assert updated.status == :acknowledged
      assert updated.acknowledged_by == "operator@example.com"
      assert updated.acknowledged_at
    end

    test "admin can acknowledge pending alert", %{alert: alert} do
      actor = admin_actor()

      {:ok, updated} =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "admin@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert updated.status == :acknowledged
    end

    test "viewer cannot acknowledge alert", %{alert: alert} do
      actor = viewer_actor()

      result =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "viewer@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, %Forbidden{}} = result
    end

    test "cannot acknowledge already acknowledged alert", %{alert: alert} do
      actor = operator_actor()

      # First acknowledge
      {:ok, acknowledged} =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "first@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      # Try to acknowledge again
      result =
        acknowledged
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "second@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, _} = result
    end
  end

  describe "resolve transition" do
    setup do
      alert = alert_fixture()
      {:ok, alert: alert}
    end

    test "can resolve from pending state", %{alert: alert} do
      actor = operator_actor()

      {:ok, resolved} =
        alert
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "operator@example.com",
            resolution_note: "Issue fixed"
          },
          actor: actor
        )
        |> Ash.update()

      assert resolved.status == :resolved
      assert resolved.resolved_by == "operator@example.com"
      assert resolved.resolution_note == "Issue fixed"
      assert resolved.resolved_at
    end

    test "can resolve from acknowledged state", %{alert: alert} do
      actor = operator_actor()

      # First acknowledge
      {:ok, acknowledged} =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "operator@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      # Then resolve
      {:ok, resolved} =
        acknowledged
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "operator@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert resolved.status == :resolved
    end

    test "can resolve from escalated state", %{alert: alert} do
      actor = admin_actor()

      # First escalate
      {:ok, escalated} =
        alert
        |> Ash.Changeset.for_update(
          :escalate,
          %{
            reason: "No response"
          },
          actor: actor
        )
        |> Ash.update()

      # Then resolve
      {:ok, resolved} =
        escalated
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "admin@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert resolved.status == :resolved
    end

    test "cannot resolve already resolved alert", %{alert: alert} do
      actor = operator_actor()

      # First resolve
      {:ok, resolved} =
        alert
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "operator@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      # Try to resolve again
      result =
        resolved
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "another@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, _} = result
    end
  end

  describe "escalate transition" do
    setup do
      alert = alert_fixture()
      {:ok, alert: alert}
    end

    test "admin can escalate pending alert", %{alert: alert} do
      actor = admin_actor()

      {:ok, escalated} =
        alert
        |> Ash.Changeset.for_update(
          :escalate,
          %{
            reason: "No response after 30 minutes"
          },
          actor: actor
        )
        |> Ash.update()

      assert escalated.status == :escalated
      assert escalated.escalation_reason == "No response after 30 minutes"
      assert escalated.escalated_at
      assert escalated.escalation_level == 1
    end

    test "escalation increments escalation_level" do
      # Create an alert with existing escalation level
      actor = admin_actor()

      alert = alert_fixture()

      # First escalation
      {:ok, first} =
        alert
        |> Ash.Changeset.for_update(:escalate, %{reason: "First escalation"}, actor: actor)
        |> Ash.update()

      assert first.escalation_level == 1

      # Resolve, then reopen, then escalate again
      {:ok, resolved} =
        first
        |> Ash.Changeset.for_update(:resolve, %{resolved_by: "admin"}, actor: actor)
        |> Ash.update()

      {:ok, reopened} =
        resolved
        |> Ash.Changeset.for_update(:reopen, %{reason: "Still broken"}, actor: actor)
        |> Ash.update()

      {:ok, second} =
        reopened
        |> Ash.Changeset.for_update(:escalate, %{reason: "Second escalation"}, actor: actor)
        |> Ash.update()

      assert second.escalation_level == 2
    end

    test "operator cannot escalate alerts (admin only)", %{alert: alert} do
      actor = operator_actor()

      result =
        alert
        |> Ash.Changeset.for_update(
          :escalate,
          %{
            reason: "Should fail"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, %Forbidden{}} = result
    end

    test "can escalate from acknowledged state", %{alert: alert} do
      operator = operator_actor()
      admin = admin_actor()

      # First acknowledge as operator
      {:ok, acknowledged} =
        alert
        |> Ash.Changeset.for_update(
          :acknowledge,
          %{
            acknowledged_by: "operator@example.com"
          },
          actor: operator
        )
        |> Ash.update()

      # Then escalate as admin
      {:ok, escalated} =
        acknowledged
        |> Ash.Changeset.for_update(
          :escalate,
          %{
            reason: "Needs attention"
          },
          actor: admin
        )
        |> Ash.update()

      assert escalated.status == :escalated
    end
  end

  describe "suppress transition" do
    setup do
      alert = alert_fixture()
      {:ok, alert: alert}
    end

    test "admin can suppress pending alert", %{alert: alert} do
      actor = admin_actor()
      suppress_until = DateTime.shift(DateTime.utc_now(), hour: 1)

      {:ok, suppressed} =
        alert
        |> Ash.Changeset.for_update(
          :suppress,
          %{
            until: suppress_until
          },
          actor: actor
        )
        |> Ash.update()

      assert suppressed.status == :suppressed
      assert suppressed.suppressed_until
    end

    test "operator cannot suppress alerts", %{alert: alert} do
      actor = operator_actor()
      suppress_until = DateTime.shift(DateTime.utc_now(), hour: 1)

      result =
        alert
        |> Ash.Changeset.for_update(
          :suppress,
          %{
            until: suppress_until
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, %Forbidden{}} = result
    end
  end

  describe "reopen transition" do
    setup do
      alert = alert_fixture()
      actor = admin_actor()

      # Resolve the alert first
      {:ok, resolved} =
        alert
        |> Ash.Changeset.for_update(
          :resolve,
          %{
            resolved_by: "admin@example.com"
          },
          actor: actor
        )
        |> Ash.update()

      {:ok, resolved_alert: resolved}
    end

    test "admin can reopen resolved alert", %{resolved_alert: alert} do
      actor = admin_actor()

      {:ok, reopened} =
        alert
        |> Ash.Changeset.for_update(
          :reopen,
          %{
            reason: "Issue recurring"
          },
          actor: actor
        )
        |> Ash.update()

      assert reopened.status == :pending
      assert reopened.resolved_at == nil
      assert reopened.resolved_by == nil
    end

    test "operator cannot reopen alerts", %{resolved_alert: alert} do
      actor = operator_actor()

      result =
        alert
        |> Ash.Changeset.for_update(
          :reopen,
          %{
            reason: "Should fail"
          },
          actor: actor
        )
        |> Ash.update()

      assert {:error, %Forbidden{}} = result
    end
  end

  describe "read actions" do
    setup do
      # Create alerts in different states
      pending = alert_fixture(%{title: "Pending Alert"})

      actor = admin_actor()

      {:ok, acknowledged} =
        %{title: "Acknowledged Alert"}
        |> alert_fixture()
        |> Ash.Changeset.for_update(:acknowledge, %{acknowledged_by: "test"}, actor: actor)
        |> Ash.update()

      {:ok, resolved} =
        %{title: "Resolved Alert"}
        |> alert_fixture()
        |> Ash.Changeset.for_update(:resolve, %{resolved_by: "test"}, actor: actor)
        |> Ash.update()

      {:ok, pending: pending, acknowledged: acknowledged, resolved: resolved}
    end

    test "active action returns non-resolved alerts", %{
      pending: pending,
      acknowledged: acknowledged,
      resolved: resolved
    } do
      actor = viewer_actor()

      {:ok, active} = Ash.read(Alert, action: :active, actor: actor)
      ids = Enum.map(active, & &1.id)

      assert pending.id in ids
      assert acknowledged.id in ids
      refute resolved.id in ids
    end

    test "pending action returns only pending alerts", %{
      pending: pending,
      acknowledged: acknowledged
    } do
      actor = viewer_actor()

      {:ok, page} = Ash.read(Alert, action: :pending, actor: actor)
      # The :pending action uses keyset pagination, so extract results
      pending_alerts = if is_struct(page, Ash.Page.Keyset), do: page.results, else: page
      ids = Enum.map(pending_alerts, & &1.id)

      assert pending.id in ids
      refute acknowledged.id in ids
    end
  end

  describe "read permission" do
    test "a helpdesk user reads an alert" do
      alert = alert_fixture()
      helpdesk = AccountsFixtures.user_fixture(%{role: :helpdesk})

      assert {:ok, %Alert{}} = read_alert(alert, helpdesk)
    end

    test "a viewer whose role profile lacks observability.alerts.view does not" do
      alert = alert_fixture()
      viewer = AccountsFixtures.user_fixture(%{role: :viewer})
      assert {:ok, %Alert{}} = read_alert(alert, viewer)

      assert {:ok, nil} = read_alert(alert, without_alerts_view(viewer))
    end

    defp read_alert(alert, actor) do
      Alert |> Ash.Query.filter(id == ^alert.id) |> Ash.read_one(actor: actor)
    end

    defp without_alerts_view(user) do
      permissions = user.role |> Catalog.permissions_for_role() |> MapSet.delete("observability.alerts.view")

      profile =
        RoleProfile
        |> Ash.Changeset.for_create(
          :create,
          %{name: "No alerts #{System.unique_integer([:positive])}", permissions: Enum.sort(permissions)},
          actor: system_actor(),
          context: %{privilege_boundary_owned: true}
        )
        |> Ash.create!()

      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: system_actor())
      |> Ash.update!()
    end
  end

  describe "calculations" do
    test "severity_color returns correct colors" do
      actor = viewer_actor()

      for {severity, expected_color} <- [
            {:emergency, "red"},
            {:critical, "red"},
            {:warning, "yellow"},
            {:info, "blue"}
          ] do
        alert = alert_fixture(%{severity: severity})

        {:ok, [loaded]} =
          Alert
          |> Ash.Query.filter(id == ^alert.id)
          |> Ash.Query.load(:severity_color)
          |> Ash.read(actor: actor)

        assert loaded.severity_color == expected_color
      end
    end

    test "is_actionable returns true for active states" do
      actor = admin_actor()
      alert = alert_fixture()

      {:ok, [pending]} =
        Alert
        |> Ash.Query.filter(id == ^alert.id)
        |> Ash.Query.load(:is_actionable)
        |> Ash.read(actor: actor)

      assert pending.is_actionable == true

      # Resolve and check again
      {:ok, resolved} =
        alert
        |> Ash.Changeset.for_update(:resolve, %{resolved_by: "test"}, actor: actor)
        |> Ash.update()

      {:ok, [loaded]} =
        Alert
        |> Ash.Query.filter(id == ^resolved.id)
        |> Ash.Query.load(:is_actionable)
        |> Ash.read(actor: actor)

      assert loaded.is_actionable == false
    end
  end
end
