defmodule ServiceRadarWebNGWeb.Api.AlertBulkControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.ApiToken
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Notifications.NotificationAcknowledgement
  alias ServiceRadarWebNG.AlertActions

  @moduletag :web_ng_shared_fixture_db

  setup do
    a1 = trigger_alert!("Bulk alert one")
    a2 = trigger_alert!("Bulk alert two")
    %{a1: a1, a2: a2}
  end

  test "unauthenticated, static API keys, read-only keys, and viewers are rejected", %{a1: a1} do
    prev_api_auth = Application.get_env(:serviceradar_web_ng, :api_auth)
    Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: ["static-alert-key"])
    on_exit(fn -> restore_env(:api_auth, prev_api_auth) end)

    body = %{"alert_ids" => [a1.id]}

    assert json_response(post(build_conn(), ~p"/api/v1/alerts/bulk/acknowledge", body), 401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-alert-key")
           |> post(~p"/api/v1/alerts/bulk/acknowledge", body)
           |> json_response(401)

    operator = operator_user_fixture()
    {_rec, read_key} = api_key(operator, "read")

    assert build_conn()
           |> put_req_header("x-api-key", read_key)
           |> post(~p"/api/v1/alerts/bulk/acknowledge", body)
           |> json_response(403)
           |> Map.get("error") == "insufficient_scope"

    viewer = viewer_user_fixture()

    assert build_conn()
           |> log_in_api_user(viewer)
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/v1/alerts/bulk/acknowledge", body)
           |> json_response(403)
  end

  test "operator bulk snoozes, unsnoozes, and acknowledges alerts on /api/v1 with custom snooze and partial failures",
       %{a1: a1, a2: a2} do
    operator = operator_user_fixture()
    conn = build_conn() |> log_in_api_user(operator) |> put_req_header("content-type", "application/json")

    snoozed =
      conn
      |> post(~p"/api/v1/alerts/bulk/snooze", %{
        "alert_ids" => [a1.id, a2.id],
        "duration" => "custom",
        "custom_minutes" => "15",
        "note" => "Investigating"
      })
      |> json_response(200)

    assert Enum.sort(snoozed["succeeded"]) == Enum.sort([a1.id, a2.id])
    assert snoozed["failed"] == []
    assert %DateTime{} = stored(a1).snooze_until

    unsnoozed =
      conn
      |> post(~p"/api/v1/alerts/bulk/unsnooze", %{"alert_ids" => [a1.id, a2.id]})
      |> json_response(200)

    assert Enum.sort(unsnoozed["succeeded"]) == Enum.sort([a1.id, a2.id])
    assert stored(a1).snooze_until == nil

    missing_id = Ecto.UUID.generate()

    acked =
      conn
      |> post(~p"/api/v1/alerts/bulk/acknowledge", %{
        "alert_ids" => [a1.id, missing_id],
        "note" => "Bulk ack"
      })
      |> json_response(200)

    assert acked["succeeded"] == [a1.id]
    assert [%{"id" => ^missing_id, "reason" => _}] = acked["failed"]
    assert stored(a1).status == :acknowledged

    assert [%{action: :acknowledge, source: :api}, %{action: :snooze, source: :api}] =
             a1 |> acknowledgements() |> Enum.sort_by(& &1.action)

    # Matches OperatorActionsSpec integer custom_minutes schema
    int_snoozed =
      conn
      |> post(~p"/api/v1/alerts/bulk/snooze", %{
        "alert_ids" => [a2.id],
        "duration" => "custom",
        "custom_minutes" => 15
      })
      |> json_response(200)

    assert int_snoozed["succeeded"] == [a2.id]
    assert %DateTime{} = stored(a2).snooze_until
  end

  test "enforces bulk limit and rejects invalid durations" do
    operator = operator_user_fixture()
    conn = build_conn() |> log_in_api_user(operator) |> put_req_header("content-type", "application/json")

    too_many = Enum.map(1..(AlertActions.bulk_limit() + 1), fn _ -> Ecto.UUID.generate() end)

    assert conn
           |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"alert_ids" => too_many})
           |> json_response(400)
           |> Map.get("error") == "selection_too_large"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/snooze", %{"alert_ids" => [Ecto.UUID.generate()], "duration" => "99h"})
           |> json_response(400)
           |> Map.get("error") == "invalid_duration"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/snooze", %{
             "alert_ids" => [Ecto.UUID.generate()],
             "duration" => "custom",
             "custom_minutes" => 1
           })
           |> json_response(400)
           |> Map.get("error") == "invalid_duration"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/snooze", %{
             "alert_ids" => [Ecto.UUID.generate()],
             "duration" => "15m",
             "custom_minutes" => %{"x" => 1}
           })
           |> json_response(400)
           |> Map.get("error") == "invalid_duration"

    for {action, extra} <- [{"acknowledge", %{}}, {"snooze", %{"duration" => "15m"}}] do
      assert conn
             |> post(
               "/api/v1/alerts/bulk/#{action}",
               Map.merge(%{"alert_ids" => [Ecto.UUID.generate()], "note" => nil}, extra)
             )
             |> json_response(400)
             |> Map.get("error") == "invalid_note"
    end

    for {action, body} <- [
          {"acknowledge", %{"duration" => "15m"}},
          {"acknowledge", %{"custom_minutes" => 30}},
          {"unsnooze", %{"duration" => "15m"}},
          {"snooze", %{"duration" => "15m", "notes" => "typo"}}
        ] do
      assert conn
             |> post("/api/v1/alerts/bulk/#{action}", Map.put(body, "alert_ids", [Ecto.UUID.generate()]))
             |> json_response(400)
             |> Map.get("error") == "unknown_fields"
    end
  end

  test "rejects the undocumented ids alias, invalid UUIDs, unsnooze note, query params, non-JSON/non-object bodies, and non-string note",
       %{a1: a1} do
    operator = operator_user_fixture()
    base_conn = log_in_api_user(build_conn(), operator)
    conn = put_req_header(base_conn, "content-type", "application/json")

    assert conn
           |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"ids" => [a1.id]})
           |> json_response(400)
           |> Map.get("error") == "unknown_fields"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"note" => "no ids"})
           |> json_response(400)
           |> Map.get("error") == "invalid_alert_ids"

    compact_uuid = String.replace(a1.id, "-", "")

    for bad_ids <- [[compact_uuid], [" #{a1.id} "], ["{#{a1.id}}"], ["not-a-uuid"]] do
      assert conn
             |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"alert_ids" => bad_ids})
             |> json_response(400)
             |> Map.get("error") == "invalid_alert_ids"
    end

    # Snooze a dedicated alert first so AlertActions.unsnooze_state accepts it cleanly,
    # then verify uppercase 36-char UUIDs are canonicalized & deduplicated while missing UUIDs fail per-item.
    dedup_alert = trigger_alert!("Bulk alert dedup unsnooze")

    assert conn
           |> post(~p"/api/v1/alerts/bulk/snooze", %{
             "alert_ids" => [dedup_alert.id],
             "duration" => "15m"
           })
           |> json_response(200)
           |> Map.get("succeeded") == [dedup_alert.id]

    assert conn
           |> post(~p"/api/v1/alerts/bulk/unsnooze", %{"alert_ids" => [dedup_alert.id], "note" => "Ignored?"})
           |> json_response(400)
           |> Map.get("error") == "unknown_fields"

    missing_upper = String.upcase(Ecto.UUID.generate())

    deduped =
      conn
      |> post(~p"/api/v1/alerts/bulk/unsnooze", %{
        "alert_ids" => [String.upcase(dedup_alert.id), dedup_alert.id, missing_upper]
      })
      |> json_response(200)

    assert deduped["succeeded"] == [dedup_alert.id]
    assert [%{"id" => expected_missing, "reason" => _}] = deduped["failed"]
    assert expected_missing == String.downcase(missing_upper)
    assert stored(dedup_alert).snooze_until == nil

    # Non-JSON form / multipart bodies are rejected with 4xx before action handling
    for ct <- ["application/x-www-form-urlencoded", "multipart/form-data; boundary=xyz"] do
      resp =
        base_conn
        |> put_req_header("content-type", ct)
        |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"alert_ids" => [a1.id]})

      assert resp.status in 400..499
    end

    # Query params do not supply alert_ids; non-object JSON is rejected
    assert conn
           |> post("/api/v1/alerts/bulk/acknowledge?alert_ids[]=#{a1.id}", %{})
           |> json_response(400)
           |> Map.get("error") == "invalid_alert_ids"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/acknowledge", Jason.encode!([a1.id]))
           |> json_response(400)
           |> Map.get("error") == "invalid_request"

    assert conn
           |> post(~p"/api/v1/alerts/bulk/acknowledge", %{"alert_ids" => [a1.id], "note" => %{"x" => 1}})
           |> json_response(400)
           |> Map.get("error") == "invalid_note"

    assert acknowledgements(a1) == []
  end

  test "mobile scope reaches /api/mobile/v1/alerts/bulk/* ahead of /alerts/:id routes, accepts custom snooze, and checks live RBAC",
       %{a1: a1, a2: a2} do
    operator = operator_user_fixture()
    {_grant, tokens} = sign_in(operator, installation())

    snoozed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{tokens.access_token}")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mobile/v1/alerts/bulk/snooze", %{
        "alert_ids" => [a1.id],
        "duration" => "custom",
        "custom_minutes" => "15"
      })
      |> json_response(200)

    assert snoozed["succeeded"] == [a1.id]
    assert stored(a1).snooze_until

    snoozed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{tokens.access_token}")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mobile/v1/alerts/bulk/snooze", %{
        "alert_ids" => [a2.id],
        "duration" => "custom",
        "custom_minutes" => 30
      })
      |> json_response(200)

    assert snoozed["succeeded"] == [a2.id]

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{tokens.access_token}")
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/mobile/v1/alerts/bulk/unsnooze", %{"alert_ids" => [a1.id], "note" => "Not allowed"})
           |> json_response(400)
           |> Map.get("error") == "unknown_fields"

    unsnoozed =
      build_conn()
      |> put_req_header("authorization", "Bearer #{tokens.access_token}")
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/mobile/v1/alerts/bulk/unsnooze", %{"alert_ids" => [a1.id]})
      |> json_response(200)

    assert unsnoozed["succeeded"] == [a1.id]

    User.update_role!(operator, %{role: :viewer}, actor: system_actor())

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{tokens.access_token}")
           |> put_req_header("content-type", "application/json")
           |> post(~p"/api/mobile/v1/alerts/bulk/acknowledge", %{"alert_ids" => [a1.id]})
           |> json_response(403)
           |> Map.get("error") == "forbidden"
  end

  defp trigger_alert!(title) do
    Alert
    |> Ash.Changeset.for_create(
      :trigger,
      %{
        title: title,
        description: "Synthetic bulk alert fixture",
        severity: :warning,
        source_type: :device,
        source_id: "bulk-alert-#{System.unique_integer([:positive])}"
      },
      actor: system_actor()
    )
    |> Ash.create!(actor: system_actor())
  end

  defp stored(alert) do
    {:ok, found} = Alert.get_by_id(alert.id, actor: system_actor())
    found
  end

  defp acknowledgements(alert) do
    {:ok, rows} = NotificationAcknowledgement.list_for_alert(alert.id, actor: system_actor())
    rows
  end

  defp api_key(user, scope) do
    token =
      "sr_ab_#{System.unique_integer([:positive])}_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    record =
      ApiToken
      |> Ash.Changeset.for_create(:create, %{name: "Alert Key", user_id: user.id, scope: scope, token: token},
        actor: SystemActor.system(:alert_bulk_api_test)
      )
      |> Ash.create!(actor: SystemActor.system(:alert_bulk_api_test))

    {record, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
