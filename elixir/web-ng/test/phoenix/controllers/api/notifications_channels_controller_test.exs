defmodule ServiceRadarWebNGWeb.Api.NotificationsChannelsControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadar.Notifications.NotificationChannel
  alias ServiceRadar.Notifications.NotificationDelivery
  alias ServiceRadar.Notifications.NotificationProvider
  alias ServiceRadar.Notifications.RateLimiter
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.NotificationsFixtures
  alias ServiceRadarWebNGWeb.NotificationsApiTestHelpers, as: ApiHelpers
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Access

  @moduletag :web_ng_shared_fixture_db

  setup do
    NotificationsFixtures.seed_providers()
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    operator = AccountsFixtures.user_fixture(%{role: :operator})
    helpdesk = AccountsFixtures.user_fixture(%{role: :helpdesk})

    {_admin_rec, admin_write_key} = ApiHelpers.api_key_for(admin, "write")
    {_read_rec, admin_read_key} = ApiHelpers.api_key_for(admin, "read")
    {_op_rec, op_write_key} = ApiHelpers.api_key_for(operator, "write")
    {_hd_rec, helpdesk_write_key} = ApiHelpers.api_key_for(helpdesk, "write")

    %{
      admin: admin,
      admin_write_key: admin_write_key,
      admin_read_key: admin_read_key,
      op_write_key: op_write_key,
      helpdesk_write_key: helpdesk_write_key
    }
  end

  describe "authentication and RBAC enforcement" do
    test "rejects unauthenticated requests and static API keys with 401", %{conn: conn} do
      assert conn |> get(~p"/api/admin/notifications/channels") |> response(401)

      original = Application.get_env(:serviceradar_web_ng, :api_auth)
      static_key = "static-test-key-" <> Ash.UUID.generate()
      Application.put_env(:serviceradar_web_ng, :api_auth, api_keys: [static_key])

      on_exit(fn ->
        if original == nil do
          Application.delete_env(:serviceradar_web_ng, :api_auth)
        else
          Application.put_env(:serviceradar_web_ng, :api_auth, original)
        end
      end)

      assert conn
             |> ApiHelpers.key_conn(static_key)
             |> get(~p"/api/admin/notifications/channels")
             |> response(401)
    end

    test "enforces token read scope and Access RBAC permissions on channels", %{
      conn: conn,
      admin_read_key: admin_read_key,
      op_write_key: op_write_key,
      helpdesk_write_key: helpdesk_write_key
    } do
      assert conn
             |> ApiHelpers.key_conn(admin_read_key)
             |> get(~p"/api/admin/notifications/channels")
             |> response(200)

      denied_read_scope =
        conn
        |> ApiHelpers.key_conn(admin_read_key)
        |> post(~p"/api/admin/notifications/channels", %{"name" => "Denied"})

      assert json_response(denied_read_scope, 403)["error"] == "insufficient_scope"

      assert conn
             |> ApiHelpers.key_conn(helpdesk_write_key)
             |> get(~p"/api/admin/notifications/channels")
             |> response(403)

      assert conn
             |> ApiHelpers.key_conn(op_write_key)
             |> post(~p"/api/admin/notifications/channels", %{"name" => "OpDenied"})
             |> response(403)

      assert Access.channels_manage() == "notifications.channels.manage"
    end
  end

  describe "channels CRUD and lifecycle" do
    test "creates, lists, shows, and scrubs secret material from responses", %{
      conn: conn,
      admin_write_key: key
    } do
      pagerduty = NotificationsFixtures.provider_fixture("pagerduty")

      create_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "PagerDuty Primary",
          "provider_id" => pagerduty.id,
          "config" => %{},
          "secrets" => %{"routing_key" => "plaintext-pd-routing-secret"},
          "secret_refs" => %{"undeclared_token" => "plaintext-undeclared-secret"}
        })

      created = json_response(create_resp, 201)["data"]
      channel_id = created["id"]
      assert created["name"] == "PagerDuty Primary"
      assert "routing_key" in created["configured_secret_fields"]
      refute inspect(created) =~ "plaintext-pd-routing-secret"
      refute inspect(created) =~ "plaintext-undeclared-secret"
      refute "undeclared_token" in created["configured_secret_fields"]

      list_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/channels")
        |> json_response(200)

      assert Enum.any?(list_resp["data"], &(&1["id"] == channel_id))

      show_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/channels/#{channel_id}")
        |> json_response(200)

      assert show_resp["data"]["id"] == channel_id
      refute inspect(show_resp) =~ "plaintext-undeclared-secret"

      for path <- [~p"/api/admin/notifications/channels", ~p"/api/admin/notifications/channels/test-send"] do
        body =
          conn
          |> ApiHelpers.key_conn(key)
          |> post(path, %{
            "name" => "PagerDuty Inline",
            "provider_id" => pagerduty.id,
            "config" => %{"routing_key" => "plaintext-inline-secret"}
          })
          |> json_response(400)

        assert body["message"] =~ "config.routing_key"
        refute inspect(body) =~ "plaintext-inline-secret"
      end
    end

    test "refuses credential headers and mistyped config values, and redacts stored credential headers", %{
      conn: conn,
      admin_write_key: key
    } do
      webhook = NotificationsFixtures.provider_fixture("webhook")

      header_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "Header Leak #{System.unique_integer([:positive])}",
          "provider_id" => webhook.id,
          "config" => %{
            "url" => "https://hooks.example.com/notify",
            "headers" => %{"Authorization" => "Bearer header-leak-value"}
          }
        })

      assert json_response(header_resp, 400)["error"] == "invalid_request"
      refute inspect(json_response(header_resp, 400)) =~ "header-leak-value"

      shape_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "Bad Shape #{System.unique_integer([:positive])}",
          "provider_id" => webhook.id,
          "config" => %{"url" => %{"nested" => "object"}}
        })

      assert json_response(shape_resp, 400)["error"] == "invalid_request"

      email = NotificationsFixtures.provider_fixture("email")
      bcc_name = "Bcc Shape #{System.unique_integer([:positive])}"
      bcc_config = %{"to" => ["oncall@example.com"], "bcc" => %{"audit" => "audit@example.com"}}

      bcc_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => bcc_name,
          "provider_id" => email.id,
          "config" => bcc_config
        })

      assert json_response(bcc_resp, 400)["message"] =~ "config.bcc"

      null_item_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => bcc_name,
          "provider_id" => email.id,
          "config" => %{"to" => ["oncall@example.com", nil]}
        })

      assert json_response(null_item_resp, 400)["message"] =~ "config.to[1]"

      listed =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/channels")
        |> json_response(200)

      refute Enum.any?(listed["data"], &(&1["name"] == bcc_name))

      assert conn
             |> ApiHelpers.key_conn(key)
             |> post(~p"/api/admin/notifications/channels/test-send", %{
               "provider_id" => email.id,
               "config" => bcc_config
             })
             |> json_response(400)
             |> Map.fetch!("message") =~ "config.bcc"

      undeclared_config = %{"to" => ["oncall@example.com"], "relay" => "smtp.example.com"}

      for {method, path} <- [
            {:post, ~p"/api/admin/notifications/channels"},
            {:post, ~p"/api/admin/notifications/channels/test-send"}
          ] do
        body =
          conn
          |> ApiHelpers.key_conn(key)
          |> dispatch(@endpoint, method, path, %{
            "name" => bcc_name,
            "provider_id" => email.id,
            "config" => undeclared_config
          })
          |> json_response(400)

        assert body["message"] =~ "config.relay"
      end

      refute Enum.any?(
               conn
               |> ApiHelpers.key_conn(key)
               |> get(~p"/api/admin/notifications/channels")
               |> json_response(200)
               |> Map.fetch!("data"),
               &(&1["name"] == bcc_name)
             )

      stored =
        NotificationsFixtures.channel_fixture(%{
          provider: webhook,
          config: %{
            "url" => "https://hooks.example.com/notify/stored",
            "headers" => %{"X-Api-Key" => "stored-header-secret", "X-Team" => "ops"}
          }
        })

      shown =
        conn
        |> ApiHelpers.key_conn(key)
        |> get(~p"/api/admin/notifications/channels/#{stored.id}")
        |> json_response(200)

      assert shown["data"]["config"]["headers"] == %{"X-Team" => "ops"}
      refute inspect(shown) =~ "stored-header-secret"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> patch(~p"/api/admin/notifications/channels/#{stored.id}", %{
               "config" => %{"url" => "https://hooks.example.com/notify/stored", "verb" => "DELETE"}
             })
             |> json_response(400)
             |> Map.fetch!("message") =~ "config.verb"
    end

    test "updates, toggles enabled state, and deletes channels", %{
      conn: conn,
      admin_write_key: key
    } do
      channel = NotificationsFixtures.channel_fixture()

      disabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{channel.id}/disable", %{})
        |> json_response(200)

      assert disabled["data"]["enabled"] == false

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{channel.id}/enable", %{})
        |> json_response(200)

      assert enabled["data"]["enabled"] == true

      updated =
        conn
        |> ApiHelpers.key_conn(key)
        |> patch(~p"/api/admin/notifications/channels/#{channel.id}", %{
          "description" => "Updated escalation webhook"
        })
        |> json_response(200)

      assert updated["data"]["description"] == "Updated escalation webhook"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> delete(~p"/api/admin/notifications/channels/#{channel.id}")
             |> response(204)

      assert conn
             |> ApiHelpers.key_conn(key)
             |> get(~p"/api/admin/notifications/channels/#{channel.id}")
             |> response(404)
    end
  end

  describe "channel test-send SSRF and zero-write guarantees" do
    test "unsaved test-send refuses loopback/HTTP URLs, scrubs secrets, and writes zero DB rows",
         %{conn: conn, admin_write_key: key, op_write_key: op_write_key} do
      webhook = NotificationsFixtures.provider_fixture("webhook")
      channels_before = length(NotificationsFixtures.read_all(NotificationChannel))
      deliveries_before = length(NotificationsFixtures.read_all(NotificationDelivery))

      assert conn
             |> ApiHelpers.key_conn(op_write_key)
             |> post(~p"/api/admin/notifications/channels/test-send", %{
               "provider_id" => webhook.id,
               "config" => %{"url" => "https://hooks.example.com/notify"}
             })
             |> response(403)

      resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/test-send", %{
          "provider_id" => webhook.id,
          "config" => %{"url" => "http://127.0.0.1:8080/hook?token=inline"},
          "secrets" => %{"token" => "ultra-secret-bearer"}
        })

      body = json_response(resp, 422)
      assert body["error"] == "outbound_url_refused"
      refute inspect(body) =~ "ultra-secret-bearer"
      assert length(NotificationsFixtures.read_all(NotificationChannel)) == channels_before
      assert length(NotificationsFixtures.read_all(NotificationDelivery)) == deliveries_before

      invalid_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/test-send", %{
          "provider_id" => webhook.id,
          "config" => %{}
        })

      assert json_response(invalid_resp, 422)["error"] == "invalid_configuration"

      keyed_resp =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/test-send", %{
          "provider_key" => "webhook",
          "config" => %{"url" => "https://hooks.example.com/notify"}
        })

      assert json_response(keyed_resp, 400)["error"] == "invalid_request"
    end

    test "saved test-send records an auditable test delivery dispatched through the saved channel", %{
      conn: conn,
      admin_write_key: key,
      op_write_key: op_write_key
    } do
      channel =
        NotificationsFixtures.channel_fixture(%{
          config: %{"url" => "https://127.0.0.1/internal"}
        })

      deliveries_before = length(NotificationsFixtures.read_all(NotificationDelivery))

      assert conn
             |> ApiHelpers.key_conn(op_write_key)
             |> post(~p"/api/admin/notifications/channels/#{channel.id}/test-send", %{})
             |> response(403)

      assert length(NotificationsFixtures.read_all(NotificationDelivery)) == deliveries_before

      body =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{channel.id}/test-send", %{
          "config" => %{"url" => "https://hooks.example.com/override"},
          "secrets" => %{"token" => "saved-secret-token"}
        })
        |> json_response(200)

      assert body["outcome"] == %{"result" => "failed"}
      assert body["data"]["is_test"] == true
      assert body["data"]["channel_id"] == channel.id
      assert body["data"]["state"] == "failed"
      refute inspect(body) =~ "saved-secret-token"

      recorded =
        NotificationDelivery
        |> NotificationsFixtures.read_all()
        |> Enum.filter(&(&1.channel_id == channel.id))

      assert [%{is_test: true, state: :failed, id: id}] = recorded
      assert id == body["data"]["id"]

      provider = Enum.find(NotificationsFixtures.read_all(NotificationProvider), &(&1.id == channel.provider_id))
      assert is_integer(provider.definition_version)
      assert body["data"]["provider_version"] == provider.definition_version
      assert body["data"]["payload_format"] in Enum.map(provider.payload_formats, &to_string/1)
    end

    test "repeated saved test-sends to a disabled channel are each recorded as suppressed", %{
      conn: conn,
      admin_write_key: key
    } do
      channel = NotificationsFixtures.channel_fixture(%{enabled: false})
      summary_before = suppression_summary(conn, key)

      bodies =
        for _attempt <- 1..2 do
          conn
          |> ApiHelpers.key_conn(key)
          |> post(~p"/api/admin/notifications/channels/#{channel.id}/test-send", %{})
          |> json_response(200)
        end

      assert Enum.map(bodies, & &1["outcome"]) == [%{"result" => "suppressed"}, %{"result" => "suppressed"}]
      assert Enum.all?(bodies, &(&1["data"]["suppression_reason"] == "channel_disabled"))

      recorded =
        NotificationDelivery
        |> NotificationsFixtures.read_all()
        |> Enum.filter(&(&1.channel_id == channel.id))

      assert length(recorded) == 2
      assert Enum.all?(recorded, &(&1.is_test and &1.state == :suppressed))
      assert MapSet.new(recorded, & &1.id) == MapSet.new(bodies, & &1["data"]["id"])

      for body <- bodies do
        assert conn
               |> ApiHelpers.key_conn(key)
               |> get(~p"/api/admin/notifications/deliveries/#{body["data"]["id"]}")
               |> json_response(200)
               |> get_in(["data", "is_test"]) == true
      end

      assert suppression_summary(conn, key) == summary_before
    end

    test "saved test-send answers 429 when the channel's rate limit is spent and cancels the unsent delivery", %{
      conn: conn,
      admin_write_key: key
    } do
      channel = NotificationsFixtures.channel_fixture(%{rate_limit_per_minute: 1})
      now = DateTime.utc_now()

      for instant <- [now, DateTime.add(now, 60, :second)] do
        assert :ok = RateLimiter.check_and_consume(channel.id, 1, instant)
      end

      body =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{channel.id}/test-send", %{})
        |> json_response(429)

      assert body["error"] == "rate_limited"
      assert {:ok, retry_at, 0} = DateTime.from_iso8601(body["retry_at"])
      assert DateTime.after?(retry_at, now)
      assert body["data"]["state"] == "cancelled"
      assert body["data"]["error_class"] == "rate_limited"

      assert [%{is_test: true, state: :cancelled, next_attempt_at: nil}] =
               NotificationDelivery
               |> NotificationsFixtures.read_all()
               |> Enum.filter(&(&1.channel_id == channel.id))
    end
  end

  describe "channel destination and secret validation" do
    test "refuses private destinations on create, update, and enable", %{conn: conn, admin_write_key: key} do
      webhook = NotificationsFixtures.provider_fixture("webhook")
      channels_before = length(NotificationsFixtures.read_all(NotificationChannel))

      created =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "Loopback hook",
          "provider_id" => webhook.id,
          "config" => %{"url" => "https://127.0.0.1/hook"}
        })

      assert json_response(created, 422)["error"] == "outbound_url_refused"
      assert length(NotificationsFixtures.read_all(NotificationChannel)) == channels_before

      channel = NotificationsFixtures.channel_fixture()

      patched =
        conn
        |> ApiHelpers.key_conn(key)
        |> patch(~p"/api/admin/notifications/channels/#{channel.id}", %{
          "config" => %{"url" => "https://10.0.0.5/hook"}
        })

      assert json_response(patched, 422)["error"] == "outbound_url_refused"

      disabled =
        NotificationsFixtures.channel_fixture(%{
          enabled: false,
          config: %{"url" => "https://127.0.0.1/hook"}
        })

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{disabled.id}/enable", %{})

      assert json_response(enabled, 422)["error"] == "outbound_url_refused"

      assert conn
             |> ApiHelpers.key_conn(key)
             |> get(~p"/api/admin/notifications/channels/#{disabled.id}")
             |> json_response(200)
             |> get_in(["data", "enabled"]) == false
    end

    test "refuses configurations the transport would always reject, on create and enable", %{
      conn: conn,
      admin_write_key: key
    } do
      webhook = NotificationsFixtures.provider_fixture("webhook")
      channels_before = length(NotificationsFixtures.read_all(NotificationChannel))

      for config <- [
            %{"url" => "https://hooks.example.com/structure", "auth_mode" => "header"},
            %{"url" => "https://hooks.example.com/structure", "auth_mode" => "basic"},
            %{"url" => "https://hooks.example.com/structure", "auth_mode" => "bearer"},
            %{"url" => "https://hooks.example.com/structure", "auth_mode" => "basic", "username" => "relay"}
          ] do
        resp =
          conn
          |> ApiHelpers.key_conn(key)
          |> post(~p"/api/admin/notifications/channels", %{
            "name" => "Unusable webhook",
            "provider_id" => webhook.id,
            "config" => config
          })

        assert json_response(resp, 422)["error"] == "invalid_configuration"
      end

      email = NotificationsFixtures.provider_fixture("email")

      bad_recipient =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "Unusable email",
          "provider_id" => email.id,
          "config" => %{"to" => ["not-an-address"]}
        })

      assert json_response(bad_recipient, 422)["error"] == "invalid_configuration"
      assert length(NotificationsFixtures.read_all(NotificationChannel)) == channels_before

      stored =
        NotificationsFixtures.channel_fixture(%{
          provider: webhook,
          enabled: false,
          config: %{"url" => "https://hooks.example.com/structure", "auth_mode" => "header"}
        })

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{stored.id}/enable", %{})

      assert json_response(enabled, 422)["error"] == "invalid_configuration"
    end

    test "refuses private webhook URLs carried in secret fields, supplied or retained", %{
      conn: conn,
      admin_write_key: key
    } do
      discord = NotificationsFixtures.provider_fixture("discord")
      channels_before = length(NotificationsFixtures.read_all(NotificationChannel))

      created =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", %{
          "name" => "Private Discord hook",
          "provider_id" => discord.id,
          "config" => %{},
          "secrets" => %{"webhook_url" => "https://10.20.30.40/api/webhooks/1/synthetic"}
        })

      assert json_response(created, 422)["error"] == "outbound_url_refused"
      refute inspect(json_response(created, 422)) =~ "synthetic"
      assert length(NotificationsFixtures.read_all(NotificationChannel)) == channels_before

      retained =
        NotificationsFixtures.channel_fixture(%{
          provider: discord,
          enabled: false,
          config: %{},
          secret_refs: %{"webhook_url" => "https://127.0.0.1/api/webhooks/2/synthetic"}
        })

      renamed =
        conn
        |> ApiHelpers.key_conn(key)
        |> patch(~p"/api/admin/notifications/channels/#{retained.id}", %{"description" => "renamed"})

      assert json_response(renamed, 422)["error"] == "outbound_url_refused"

      enabled =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels/#{retained.id}/enable", %{})

      assert json_response(enabled, 422)["error"] == "outbound_url_refused"

      assert %{enabled: false, description: nil} =
               NotificationChannel
               |> NotificationsFixtures.read_all()
               |> Enum.find(&(&1.id == retained.id))
    end

    test "rejects non-string secret values and LiveView credential selector keys", %{
      conn: conn,
      admin_write_key: key
    } do
      webhook = NotificationsFixtures.provider_fixture("webhook")

      base = %{
        "name" => "Typed secret hook",
        "provider_id" => webhook.id,
        "config" => %{"url" => "https://hooks.example.com/typed"}
      }

      nested =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(~p"/api/admin/notifications/channels", Map.put(base, "secrets", %{"token" => %{"x" => 1}}))

      assert json_response(nested, 400)["error"] == "invalid_request"

      selector =
        conn
        |> ApiHelpers.key_conn(key)
        |> post(
          ~p"/api/admin/notifications/channels",
          put_in(base, ["config", "token__credential"], Ecto.UUID.generate())
        )

      assert json_response(selector, 400)["error"] == "invalid_request"
    end
  end

  defp suppression_summary(conn, key) do
    conn
    |> ApiHelpers.key_conn(key)
    |> get(~p"/api/admin/notifications/deliveries")
    |> json_response(200)
    |> Map.fetch!("suppression_summary")
  end
end
