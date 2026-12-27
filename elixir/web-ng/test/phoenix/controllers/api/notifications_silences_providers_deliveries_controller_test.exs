defmodule ServiceRadarWebNGWeb.Api.NotificationsSilencesProvidersDeliveriesControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Notifications.Declarative.Definition
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationDeliveryMember
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.NotificationsFixtures
  alias ServiceRadarWebNGWeb.NotificationsApiTestHelpers, as: ApiHelpers
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.ProviderUpload

  @moduletag :web_ng_shared_fixture_db

  @declarative_v1 """
  schema_version: 1
  key: api_uploaded_pager
  display_name: API Uploaded Pager
  description: Declarative provider uploaded via Admin API.
  capabilities: [send, test]
  payload_formats: [markdown, plain]
  routes: [control_plane]
  config_schema:
    type: object
    additionalProperties: false
    required: [webhook_url]
    properties:
      webhook_url:
        type: string
        title: Webhook URL
  request:
    method: POST
    url: "{{ config.webhook_url }}"
    headers:
      Content-Type: application/json
    body_format: json
    body:
      summary: "v1 {{ alert.title }}"
  success:
    status: [200, 202]
  failure:
    retryable_status: [429, "500-599"]
  """

  @declarative_v2 """
  schema_version: 1
  key: api_uploaded_pager
  display_name: API Uploaded Pager V2
  description: Updated declarative provider definition.
  capabilities: [send, test]
  payload_formats: [markdown, plain]
  routes: [control_plane]
  config_schema:
    type: object
    additionalProperties: false
    required: [webhook_url]
    properties:
      webhook_url:
        type: string
        title: Webhook URL
  request:
    method: POST
    url: "{{ config.webhook_url }}"
    headers:
      Content-Type: application/json
    body_format: json
    body:
      summary: "v2 {{ alert.title }}"
  success:
    status: [200, 202]
  failure:
    retryable_status: [429, "500-599"]
  """

  setup do
    NotificationsFixtures.seed_providers()
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    operator = AccountsFixtures.user_fixture(%{role: :operator})
    helpdesk = AccountsFixtures.user_fixture(%{role: :helpdesk})
    viewer = AccountsFixtures.user_fixture(%{role: :viewer})

    {_a_rec, admin_key} = ApiHelpers.api_key_for(admin, "write")
    {_o_rec, operator_key} = ApiHelpers.api_key_for(operator, "write")
    {_h_rec, helpdesk_key} = ApiHelpers.api_key_for(helpdesk, "write")
    {_v_rec, viewer_key} = ApiHelpers.api_key_for(viewer, "write")

    %{
      admin: admin,
      admin_key: admin_key,
      operator_key: operator_key,
      helpdesk_key: helpdesk_key,
      viewer_key: viewer_key
    }
  end

  describe "silences API" do
    test "creates with server-derived created_by_user_id, updates, cancels, and deletes silences", %{
      conn: conn,
      admin: admin,
      admin_key: key,
      operator_key: operator_key,
      helpdesk_key: helpdesk_key
    } do
      now = DateTime.utc_now()
      ends_at = DateTime.shift(now, hour: 2)

      assert conn
             |> ApiHelpers.key_conn(helpdesk_key)
             |> post(~p"/api/admin/notifications/silences", %{
               "name" => "Denied",
               "starts_at" => DateTime.to_iso8601(now),
               "ends_at" => DateTime.to_iso8601(ends_at)
             })
             |> response(403)

      operator_created =
        conn
        |> ApiHelpers.key_conn(operator_key)
        |> post(~p"/api/admin/notifications/silences", %{
          "name" => "Operator Window",
          "comment" => "Operator maintenance window",
          "starts_at" => DateTime.to_iso8601(now),
          "ends_at" => DateTime.to_iso8601(ends_at)
        })
        |> json_response(201)

      assert operator_created["data"]["name"] == "Operator Window"

      created =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/silences", %{
          "name" => "Scheduled Window",
          "comment" => "Planned switch upgrade",
          "created_by_user_id" => Ecto.UUID.generate(),
          "created_by" => "forged@example.com",
          "matchers" => %{"all" => [%{"field" => "alert.severity", "equals" => "warning"}]},
          "starts_at" => DateTime.to_iso8601(now),
          "ends_at" => DateTime.to_iso8601(ends_at)
        })
        |> json_response(201)

      silence_id = created["data"]["id"]
      assert created["data"]["created_by_user_id"] == admin.id
      assert created["data"]["created_by"] == to_string(admin.email)

      cancelled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/silences/#{silence_id}/cancel", %{})
        |> json_response(200)

      assert cancelled["data"]["state"] == "cancelled"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/silences/#{silence_id}")
             |> response(204)
    end
  end

  describe "providers and declarative versioning API" do
    test "enforces notifications.providers.manage, creates then replaces an uploaded provider", %{
      conn: conn,
      admin_key: key,
      operator_key: operator_key
    } do
      assert conn
             |> ApiHelpers.key_conn(operator_key)
             |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v1})
             |> response(403)

      refute Enum.any?(
               NotificationsFixtures.read_all(NotificationProvider),
               &(&1.provider_key == "api_uploaded_pager")
             )

      v1 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v1})
        |> json_response(201)

      provider_id = v1["data"]["id"]
      assert v1["data"]["definition_version"] == 1

      v2 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v2})
        |> json_response(200)

      assert v2["data"]["id"] == provider_id
      assert v2["data"]["definition_version"] == 2
    end

    test "shows stored provider definitions only to callers holding notifications.providers.manage", %{
      conn: conn,
      admin_key: key,
      operator_key: operator_key
    } do
      provider_id =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v1})
        |> json_response(201)
        |> get_in(["data", "id"])

      operator_show =
        conn
        |> ApiHelpers.key_conn(operator_key)
        |> get(~p"/api/admin/notifications/providers/#{provider_id}")
        |> json_response(200)

      assert operator_show["data"]["id"] == provider_id
      refute Map.has_key?(operator_show["data"], "definition")

      operator_index =
        conn
        |> ApiHelpers.key_conn(operator_key)
        |> get(~p"/api/admin/notifications/providers")
        |> json_response(200)

      assert operator_index["data"] != []
      refute Enum.any?(operator_index["data"], &Map.has_key?(&1, "definition"))

      admin_show =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/providers/#{provider_id}")
        |> json_response(200)

      assert admin_show["data"]["definition"]["request"]["url"] == "{{ config.webhook_url }}"
    end

    test "lists provider version history, toggles status, and rolls back append-only", %{
      conn: conn,
      admin_key: key
    } do
      v1 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v1})
        |> json_response(201)

      provider_id = v1["data"]["id"]

      _v2 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v2})
        |> json_response(200)

      versions =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/providers/#{provider_id}/versions")
        |> json_response(200)

      assert Enum.map(versions["data"]["versions"], & &1["version"]) == [2, 1]

      rolled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/#{provider_id}/rollback", %{"version" => 1})
        |> json_response(200)

      assert rolled["data"]["definition_version"] == 3
      assert rolled["meta"]["rolled_back_from"] == 1

      assert conn
             |> ApiHelpers.key_conn(key)
             |> post(~p"/api/admin/notifications/providers/#{provider_id}/rollback", %{"version" => 3})
             |> response(404)

      assert conn
             |> ApiHelpers.key_conn(key)
             |> get(~p"/api/admin/notifications/providers/#{provider_id}")
             |> json_response(200)
             |> get_in(["data", "definition_version"]) == 3

      disabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/#{provider_id}/disable", %{})
        |> json_response(200)

      assert disabled["data"]["status"] == "disabled"

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/#{provider_id}/enable", %{})
        |> json_response(200)

      assert enabled["data"]["status"] == "active"
    end

    test "refuses to roll back to a historical definition targeting a literal loopback host", %{
      conn: conn,
      admin_key: key
    } do
      {:ok, unsafe} =
        @declarative_v1
        |> String.replace(~s(url: "{{ config.webhook_url }}"), ~s(url: "https://127.0.0.1/hook"))
        |> Definition.parse()

      provider =
        NotificationProvider
        |> Ash.Changeset.for_create(:create, ProviderUpload.create_attrs(unsafe),
          actor: SystemActor.system(:notifications_api_test)
        )
        |> Ash.create!()

      _v2 =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/upload", %{"document" => @declarative_v2})
        |> json_response(200)

      refused =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/providers/#{provider.id}/rollback", %{"version" => 1})
        |> json_response(422)

      assert refused["error"] == "invalid_definition"

      current =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/providers/#{provider.id}")
        |> json_response(200)

      assert current["data"]["definition_version"] == 2
    end
  end

  describe "deliveries log API" do
    test "enforces deliveries.view, filters list, and returns failover chain and members on show", %{
      conn: conn,
      helpdesk_key: helpdesk_key,
      viewer_key: viewer_key
    } do
      actor = SystemActor.system(:delivery_api_test)
      channel = NotificationsFixtures.channel_fixture()
      now = DateTime.utc_now()
      snapshot = %{"title" => "Link Down", "severity" => "critical"}

      alert_id = Ecto.UUID.generate()

      origin =
        NotificationDelivery
        |> Ash.Changeset.for_create(
          :record_dispatch,
          %{
            alert_id: nil,
            alert_snapshot: snapshot,
            channel_id: channel.id,
            dedupe_key: "origin-#{Ash.UUID.generate()}",
            execution_route: :control_plane,
            queued_at: now
          },
          actor: actor
        )
        |> Ash.create!()

      successor =
        NotificationDelivery
        |> Ash.Changeset.for_create(
          :record_dispatch,
          %{
            alert_id: nil,
            alert_snapshot: snapshot,
            channel_id: channel.id,
            originating_delivery_id: origin.id,
            dedupe_key: "failover-#{Ash.UUID.generate()}",
            execution_route: :control_plane,
            queued_at: now
          },
          actor: actor
        )
        |> Ash.create!()

      _member =
        NotificationDeliveryMember
        |> Ash.Changeset.for_create(
          :attach,
          %{
            delivery_id: successor.id,
            alert_id: alert_id,
            source_due_at: now,
            alert_snapshot: snapshot
          },
          actor: actor
        )
        |> Ash.create!()

      assert conn
             |> ApiHelpers.key_conn(viewer_key)
             |> get(~p"/api/admin/notifications/deliveries")
             |> response(403)

      listed =
        conn
        |> ApiHelpers.key_conn(helpdesk_key)
        |> get(~p"/api/admin/notifications/deliveries?state=pending&limit=10")
        |> json_response(200)

      assert listed["limit"] == 10
      assert Enum.any?(listed["data"], &(&1["id"] == successor.id))

      for query <- ["alert_id=not-a-uuid", "state=delivered", "window=2h", "is_test=yes", "provider_version=0"] do
        assert conn
               |> ApiHelpers.key_conn(helpdesk_key)
               |> get("/api/admin/notifications/deliveries?" <> query)
               |> json_response(400)
               |> Map.fetch!("error") == "invalid_request"
      end

      detail =
        conn
        |> ApiHelpers.key_conn(helpdesk_key)
        |> get(~p"/api/admin/notifications/deliveries/#{successor.id}")
        |> json_response(200)

      assert detail["failover_chain"]["origin"]["id"] == origin.id
      assert Enum.map(detail["members"], & &1["alert_id"]) == [alert_id]
      assert [%{"outcome" => %{"state" => "pending", "attempt_count" => 0}}] = detail["members"]
    end
  end
end
