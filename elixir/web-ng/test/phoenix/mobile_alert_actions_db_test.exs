defmodule ServiceRadarWebNGWeb.MobileAlertActionsDbTest do
  @moduledoc "The alert actions as a signed-in phone calls them."
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.NotificationAcknowledgement

  @moduletag :web_ng_shared_fixture_db

  setup do
    alert =
      Alert
      |> Ash.Changeset.for_create(
        :trigger,
        %{
          title: "Mobile alert action",
          description: "Regression fixture",
          severity: :critical,
          source_type: :device,
          source_id: "mobile-alert-actions-#{System.unique_integer([:positive])}"
        },
        actor: system_actor()
      )
      |> Ash.create!(actor: system_actor())

    %{alert: alert}
  end

  test "a user who may not change alerts on the web may not on the phone", %{alert: alert} do
    phone = phone(viewer_user_fixture())

    for {action, body} <- [
          {"acknowledge", %{}},
          {"snooze", %{"duration" => "1h"}},
          {"unsnooze", %{}},
          {"resolve", %{}}
        ] do
      assert %{"error" => "forbidden"} = phone |> act(alert.id, action, body) |> json_response(403)
      # The same answer for an alert that does not exist, so it says nothing about that.
      assert %{"error" => "forbidden"} = phone |> act(Ecto.UUID.generate(), action, body) |> json_response(403)
    end

    assert %{status: :pending, snooze_until: nil} = stored(alert)
    assert acknowledgements(alert) == []
  end

  test "a token issued before the user lost the permission does not keep it", %{alert: alert} do
    user = operator_user_fixture()
    phone = phone(user)
    User.update_role!(user, %{role: :viewer}, actor: system_actor())

    assert phone |> act(alert.id, "resolve") |> json_response(403)
    assert stored(alert).status == :pending
  end

  test "an acknowledgement is recorded once, for the user who was first", %{alert: alert} do
    first = operator_user_fixture()
    email = to_string(first.email)

    assert %{"applied" => true, "alert" => acknowledged} =
             first |> phone() |> act(alert.id, "acknowledge") |> json_response(200)

    assert %{"status" => "acknowledged", "acknowledged_by" => ^email} = acknowledged
    assert acknowledged["id"] == alert.id
    assert acknowledged["acknowledged_at"] =~ ~r/Z\z/

    second = operator_user_fixture() |> phone() |> act(alert.id, "acknowledge") |> json_response(200)
    assert second == %{"applied" => false, "alert" => acknowledged}

    assert [%{action: :acknowledge, source: :api} = audit] = acknowledgements(alert)
    assert audit.actor_user_id == first.id
  end

  test "a snooze can be taken back, and a resolved alert stays resolved", %{alert: alert} do
    phone = phone(operator_user_fixture())

    snoozed = phone |> act(alert.id, "snooze", %{"duration" => "4h"}) |> json_response(200)
    assert %{"applied" => true, "alert" => %{"status" => "pending", "snooze_until" => until}} = snoozed
    {:ok, until, 0} = DateTime.from_iso8601(until)
    assert_in_delta DateTime.diff(until, DateTime.utc_now()), 4 * 3600, 60

    assert %{"applied" => true, "alert" => %{"snooze_until" => nil}} =
             phone |> act(alert.id, "unsnooze") |> json_response(200)

    assert %{"applied" => false} = phone |> act(alert.id, "unsnooze") |> json_response(200)

    resolved = phone |> act(alert.id, "resolve") |> json_response(200)
    assert %{"applied" => true, "alert" => %{"status" => "resolved"} = after_resolve} = resolved

    for {action, body} <- [{"resolve", %{}}, {"acknowledge", %{}}, {"snooze", %{"duration" => "1h"}}] do
      assert phone |> act(alert.id, action, body) |> json_response(200) ==
               %{"applied" => false, "alert" => after_resolve}
    end
  end

  test "a snooze or unsnooze decided on an alert read before it changed writes nothing", %{alert: alert} do
    snooze = fn read, until ->
      read |> Ash.Changeset.for_update(:snooze, %{snooze_until: until}, actor: system_actor()) |> Ash.update()
    end

    unsnooze = fn read -> read |> Ash.Changeset.for_update(:unsnooze, %{}, actor: system_actor()) |> Ash.update() end

    {:ok, snoozed} = snooze.(alert, DateTime.shift(DateTime.utc_now(), hour: 1))
    acknowledged = Ash.Changeset.for_update(snoozed, :acknowledge, %{acknowledged_by: "user01"}, actor: system_actor())
    {:ok, _acknowledged} = Ash.update(acknowledged)

    # Both reads still say pending and snoozed.
    assert {:error, _stale} = snooze.(alert, DateTime.shift(DateTime.utc_now(), hour: 4))
    assert {:error, _stale} = unsnooze.(snoozed)
    assert %{status: :acknowledged, snooze_until: nil} = stored(alert)
  end

  test "an alert that does not exist is not found" do
    phone = phone(operator_user_fixture())

    for id <- [Ecto.UUID.generate(), "site01"] do
      assert %{"error" => "not_found"} = phone |> act(id, "acknowledge") |> json_response(404)
    end
  end

  defp phone(user) do
    {_grant, tokens} = sign_in(user, installation())
    tokens.access_token
  end

  defp act(token, id, action, body \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/mobile/v1/alerts/#{id}/#{action}", Jason.encode!(body))
  end

  defp stored(alert) do
    {:ok, alert} = Alert.get_by_id(alert.id, actor: system_actor())
    alert
  end

  defp acknowledgements(alert) do
    {:ok, rows} = NotificationAcknowledgement.list_for_alert(alert.id, actor: system_actor())
    rows
  end
end
