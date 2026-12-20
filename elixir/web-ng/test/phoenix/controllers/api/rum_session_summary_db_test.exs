defmodule ServiceRadarWebNGWeb.Api.RumSessionSummaryDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ExUnit.CaptureLog

  alias Ash.Error.Forbidden
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Inventory.WebProperty
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  @empty_summary %{
    "session_started_at" => nil,
    "page_count" => 0,
    "device_type" => nil,
    "entry_referrer_origin" => nil,
    "pages" => []
  }

  setup do
    RateLimiter.clear(:oauth_client_credentials, "127.0.0.1")

    on_exit(fn ->
      RateLimiter.clear(:oauth_client_credentials, "127.0.0.1")
    end)

    :ok
  end

  test "bound client token summarizes its own property session, isolates other properties, and scrubs sensitive fields" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, site_a} = create_web_property("Site A #{unique}", "https://site-a-#{unique}.example.com", sys)
    {:ok, site_b} = create_web_property("Site B #{unique}", "https://site-b-#{unique}.example.com", sys)

    {:ok, client_a, secret_a} =
      Credentials.create_web_property_client(site_a.id, operator.id,
        name: "Assistant A #{unique}",
        actor: sys
      )

    token_a = exchange_bound_client_token!(client_a.id, secret_a)

    session_a = "#{Ecto.UUID.generate()}-s9x1aa"
    session_b = "#{Ecto.UUID.generate()}-s9x1bb"
    now = DateTime.truncate(DateTime.utc_now(), :second)
    t0 = DateTime.shift(now, minute: -5)
    t1 = DateTime.shift(now, second: -210)

    # Three duplicate beacons for first page view + one second view on Site A
    insert_rum_beacon!(site_a, session_a, t0, %{
      beacon_id: "b-doc-#{unique}",
      path: "/horizon",
      url: "https://site-a-#{unique}.example.com/horizon?secret_param=1",
      initiator: "document",
      device_type: "desktop",
      referrer: "https://search.example.com/find?q=supersecret",
      client_ip: "203.0.113.55",
      country: "US",
      region: "CA",
      city: "San Jose",
      asn: 64_512,
      as_org: "Test Transit",
      user_agent: "SyntheticBrowser/1.0",
      trace_id: "0123456789abcdef0123456789abcdef",
      lcp_ms: 980.5
    })

    insert_rum_beacon!(site_a, session_a, t0, %{
      beacon_id: "b-spa-#{unique}",
      path: "/horizon",
      initiator: "spa_hard",
      device_type: "desktop"
    })

    insert_rum_beacon!(site_a, session_a, t0, %{
      beacon_id: "b-unload-#{unique}",
      path: "/horizon",
      initiator: "unload",
      device_type: "desktop",
      inp_ms: 88.0
    })

    insert_rum_beacon!(site_a, session_a, t1, %{
      beacon_id: "b-edge-#{unique}",
      path: "/docs/edge-agent",
      initiator: "spa",
      device_type: "desktop",
      referrer: "https://site-a-#{unique}.example.com/horizon"
    })

    # Another property's session must never be visible to Site A's token
    insert_rum_beacon!(site_b, session_b, t0, %{
      beacon_id: "b-other-#{unique}",
      path: "/private-b",
      initiator: "document",
      device_type: "mobile"
    })

    log =
      capture_log([level: :info], fn ->
        summary =
          token_a
          |> bearer_json_conn()
          |> post("/api/v1/rum/session-summary", %{"session_id" => session_a})
          |> json_response(200)

        assert summary["page_count"] == 2
        assert summary["device_type"] == "desktop"
        assert summary["entry_referrer_origin"] == "https://search.example.com"
        assert summary["session_started_at"] == DateTime.to_iso8601(t0)

        assert summary["pages"] == [
                 %{"path" => "/horizon", "first_seen_at" => DateTime.to_iso8601(t0), "dwell_seconds" => 90},
                 %{"path" => "/docs/edge-agent", "first_seen_at" => DateTime.to_iso8601(t1), "dwell_seconds" => nil}
               ]

        encoded = Jason.encode!(summary)

        for forbidden <- [
              "203.0.113.55",
              "San Jose",
              "Test Transit",
              "SyntheticBrowser",
              "secret_param",
              "supersecret",
              "0123456789abcdef",
              "980.5",
              "88.0"
            ] do
          refute String.contains?(encoded, forbidden)
        end

        other_summary =
          token_a
          |> bearer_json_conn()
          |> post("/api/v1/rum/session-summary", %{"session_id" => session_b})
          |> json_response(200)

        assert other_summary == @empty_summary
      end)

    refute String.contains?(log, session_a)
    refute String.contains?(log, session_b)
  end

  test "summary covers only the last 24 hours and returns the first 50 page views" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Window #{unique}", "https://window-#{unique}.example.com", sys)

    {:ok, client, secret} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "Window #{unique}", actor: sys)

    token = exchange_bound_client_token!(client.id, secret)
    session_id = "#{Ecto.UUID.generate()}-s9x1ee"
    now = DateTime.truncate(DateTime.utc_now(), :second)
    first_seen_at = DateTime.shift(now, hour: -23)
    recent_start = DateTime.shift(now, hour: -1)

    insert_rum_beacon!(wp, session_id, DateTime.shift(now, hour: -25), %{
      beacon_id: "b-expired-#{unique}",
      path: "/expired"
    })

    insert_rum_beacon!(wp, session_id, first_seen_at, %{beacon_id: "b-1-#{unique}", path: "/page-1"})

    for i <- 2..55 do
      insert_rum_beacon!(wp, session_id, DateTime.shift(recent_start, second: i * 10), %{
        beacon_id: "b-#{i}-#{unique}",
        path: "/page-#{i}"
      })
    end

    summary =
      token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => session_id})
      |> json_response(200)

    assert summary["session_started_at"] == DateTime.to_iso8601(first_seen_at)
    assert summary["page_count"] == 50
    assert Enum.map(summary["pages"], & &1["path"]) == Enum.map(1..50, &"/page-#{&1}")

    assert hd(summary["pages"]) == %{
             "path" => "/page-1",
             "first_seen_at" => DateTime.to_iso8601(first_seen_at),
             "dwell_seconds" => 1800
           }

    assert List.last(summary["pages"]) == %{
             "path" => "/page-50",
             "first_seen_at" => recent_start |> DateTime.shift(second: 500) |> DateTime.to_iso8601(),
             "dwell_seconds" => nil
           }
  end

  test "bound client token is rejected on /mcp, /api/query, /api/srql/*, and every other API route" do
    prev_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, prev_mcp) end)

    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Confined #{unique}", "https://confined-#{unique}.example.com", sys)

    {:ok, bound_client, bound_secret} =
      Credentials.create_web_property_client(wp.id, admin.id,
        name: "Confined Assistant #{unique}",
        actor: sys
      )

    bound_token = exchange_bound_client_token!(bound_client.id, bound_secret)

    # Every non-session-summary route MUST reject the bound token with 401/403.
    denied_responses = [
      bound_token |> bearer_json_conn() |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}),
      bound_token |> bearer_json_conn() |> post("/api/query", %{"query" => "in:rum limit:1"}),
      bound_token |> bearer_json_conn() |> get("/api/srql/catalog"),
      bound_token |> bearer_json_conn() |> get("/api/devices"),
      bound_token |> bearer_json_conn() |> get("/api/admin/edge-packages"),
      bound_token |> bearer_json_conn() |> get("/api/v1/source-inventory"),
      bound_token
      |> bearer_json_conn()
      |> put_req_header("content-type", "application/vnd.api+json")
      |> get("/api/v2/event-rules"),
      bound_token |> bearer_json_conn() |> get("/api/docs/v1/admin/openapi.json"),
      bound_token |> bearer_json_conn() |> post("/api/edge-packages/#{Ecto.UUID.generate()}/bundle", %{}),
      bound_token |> bearer_json_conn() |> post("/api/admin/edge-packages/#{Ecto.UUID.generate()}/download", %{}),
      bound_token |> bearer_json_conn() |> post("/api/v1/cli/auth/device", %{}),
      bound_token |> bearer_json_conn() |> post("/api/security/csp-report", %{}),
      bound_token |> bearer_json_conn() |> post("/api/notifications/callbacks/slack", %{}),
      bound_token
      |> bearer_json_conn()
      |> put_req_header("accept", "text/html")
      |> get("/api/notifications/actions/unknown"),
      bound_token
      |> bearer_json_conn()
      |> post(
        "/api/v1/automation/callback-grants/#{Ecto.UUID.generate()}/actions/remote_access.ssh_ca.bundle.read",
        %{}
      )
    ]

    for resp <- denied_responses do
      assert resp.status in [401, 403],
             "expected 401/403 for #{resp.method} #{resp.request_path}, got #{resp.status}"
    end

    assert build_conn() |> get("/api/docs/v1/admin/openapi.json") |> json_response(200)

    # Coarse API tokens and user access tokens MUST be rejected by /api/v1/rum/session-summary.
    for scopes <- [["read"], ["write"], ["admin"], ["mcp"]] do
      {:ok, api_token, _claims} = Guardian.create_api_token(admin, scopes: scopes)

      resp =
        api_token
        |> bearer_json_conn()
        |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})

      assert resp.status == 401
    end

    {:ok, user_access_token, _claims} = Guardian.create_access_token(admin)

    user_resp =
      user_access_token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})

    assert user_resp.status == 401
  end

  test "rum.session_summary cannot be granted via unbound clients, settings.mcp.manage, or observability.metrics.view" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Scope Guard #{unique}", "https://guard-#{unique}.example.com", sys)

    # Personal/unbound client creation refuses rum.session_summary
    assert {:error, _} =
             Credentials.create_client(admin.id,
               name: "Unbound Invalid #{unique}",
               scopes: ["rum.session_summary"],
               actor: sys
             )

    # Unbound client cannot request rum.session_summary at /oauth/token
    {:ok, personal_client, personal_secret} =
      Credentials.create_client(admin.id,
        name: "Personal Read #{unique}",
        scopes: ["read", "mcp"],
        actor: sys
      )

    denied_unbound =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(personal_client.id),
        "client_secret" => personal_secret,
        "scope" => "rum.session_summary"
      })

    assert denied_unbound.status in [400, 403]

    # Bound client cannot request read or mcp at /oauth/token
    {:ok, bound_client, bound_secret} =
      Credentials.create_web_property_client(wp.id, admin.id,
        name: "Bound Only #{unique}",
        actor: sys
      )

    for malformed_scope <- [["read"], %{"read" => "true"}, 1],
        {client, secret} <- [{personal_client, personal_secret}, {bound_client, bound_secret}] do
      denied =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "client_credentials",
          "client_id" => to_string(client.id),
          "client_secret" => secret,
          "scope" => malformed_scope
        })

      assert json_response(denied, 400)["error"] == "invalid_scope"
    end

    for bad_scope <- ["read", "mcp", "read rum.session_summary"] do
      denied =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "client_credentials",
          "client_id" => to_string(bound_client.id),
          "client_secret" => bound_secret,
          "scope" => bad_scope
        })

      assert json_response(denied, 400)["error"] == "invalid_scope"
    end

    # A user holding settings.mcp.manage and observability.metrics.view (without
    # settings.networks.manage) is forbidden from minting a bound client.
    limited_actor = %{
      id: admin.id,
      role: :viewer,
      email: admin.email,
      permissions:
        MapSet.new([
          "settings.mcp.manage",
          "observability.metrics.view",
          "settings.api_credentials.manage",
          "devices.view"
        ])
    }

    assert {:error, %Forbidden{}} =
             Credentials.create_web_property_client(wp.id, admin.id,
               name: "Unauthorized Bound #{unique}",
               actor: limited_actor
             )
  end

  test "unknown and malformed session IDs return identical 200 empty summaries" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Anti Enum #{unique}", "https://antienum-#{unique}.example.com", sys)

    {:ok, client, secret} =
      Credentials.create_web_property_client(wp.id, operator.id,
        name: "Anti Enum Client #{unique}",
        actor: sys
      )

    token = exchange_bound_client_token!(client.id, secret)

    stored_session = "#{Ecto.UUID.generate()}-s9x1cc"
    sentinel = "00000000-0000-0000-0000-000000000000-0"
    seen_at = DateTime.shift(DateTime.utc_now(), minute: -5)

    for session_id <- [stored_session, sentinel] do
      insert_rum_beacon!(wp, session_id, seen_at, %{beacon_id: "b-#{session_id}", path: "/stored"})
    end

    unknown_resp =
      token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-z9y8x7"})

    assert unknown_resp.status == 200
    assert Jason.decode!(unknown_resp.resp_body) == @empty_summary

    for malformed <- [
          "bad-session",
          "",
          nil,
          12_345,
          "#{Ecto.UUID.generate()}-abc host:other.example.com",
          stored_session <> "\n",
          sentinel
        ] do
      resp =
        token
        |> bearer_json_conn()
        |> post("/api/v1/rum/session-summary", %{"session_id" => malformed})

      assert resp.status == 200
      assert resp.resp_body == unknown_resp.resp_body
    end
  end

  test "connection types the collector stores as device_type are not reported as a device" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Device #{unique}", "https://device-#{unique}.example.com", sys)

    {:ok, client, secret} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "Device #{unique}", actor: sys)

    token = exchange_bound_client_token!(client.id, secret)
    session_id = "#{Ecto.UUID.generate()}-s9x1dd"

    insert_rum_beacon!(wp, session_id, DateTime.shift(DateTime.utc_now(), minute: -5), %{
      beacon_id: "b-etype-#{unique}",
      path: "/pricing",
      device_type: "4g"
    })

    summary =
      token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => session_id})
      |> json_response(200)

    assert summary["page_count"] == 1
    assert summary["device_type"] == nil
  end

  test "the database confines rum.session_summary to bound clients and bound clients to rum.session_summary" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Constraint #{unique}", "https://constraint-#{unique}.example.com", sys)

    {:ok, bound, _secret} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "Bound #{unique}", actor: sys)

    {:ok, unbound, _secret} =
      Credentials.create_client(operator.id, name: "Unbound #{unique}", scopes: ["read"], actor: sys)

    assert {:ok, %{num_rows: 1}} = set_scopes(bound, ["rum.session_summary"])
    assert {:ok, %{num_rows: 1}} = set_scopes(unbound, ["read", "mcp"])

    for {client, scopes} <- [
          {bound, ["read"]},
          {bound, ["rum.session_summary", "read"]},
          {bound, []},
          {unbound, ["rum.session_summary"]},
          {unbound, ["read", "rum.session_summary"]}
        ] do
      assert {:error, %Postgrex.Error{postgres: postgres}} = set_scopes(client, scopes)
      assert postgres.code == :check_violation
      assert postgres.constraint == "oauth_clients_web_property_scope_check"
    end
  end

  test "bound clients are out of reach of personal credential management and of viewers" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Ownership #{unique}", "https://owner-#{unique}.example.com", sys)

    {:ok, bound, _secret} =
      Credentials.create_web_property_client(wp.id, admin.id, name: "Bound #{unique}", actor: sys)

    {:ok, personal, _secret} =
      Credentials.create_client(admin.id, name: "Personal #{unique}", scopes: ["read"], actor: sys)

    creator = %{
      id: admin.id,
      role: :viewer,
      email: admin.email,
      permissions: MapSet.new(["settings.api_credentials.manage", "devices.view"])
    }

    for owner <- [creator, %{creator | role: :admin}] do
      assert {:error, _} = OAuthClient.get_by_id(bound.id, actor: owner)
      assert {:error, %Forbidden{}} = OAuthClient.update(bound, %{name: "Renamed"}, actor: owner)
      assert {:error, %Forbidden{}} = OAuthClient.revoke(bound, %{}, actor: owner)
      assert {:error, %Forbidden{}} = OAuthClient.disable(bound, %{}, actor: owner)
      assert {:error, %Forbidden{}} = OAuthClient.enable(bound, %{}, actor: owner)
      assert {:error, %Forbidden{}} = OAuthClient.destroy(bound, actor: owner)
    end

    assert {:ok, []} = OAuthClient.list_by_web_property(wp.id, actor: creator)

    manager = %{creator | permissions: MapSet.new(["settings.networks.manage"])}
    assert {:ok, [listed]} = OAuthClient.list_by_web_property(wp.id, actor: manager)
    assert listed.id == bound.id
    assert listed.enabled
    assert is_nil(listed.revoked_at)

    assert {:ok, %{revoked_at: %DateTime{}}} = OAuthClient.revoke(personal, %{}, actor: creator)
    assert :ok = OAuthClient.destroy(personal, actor: creator)
  end

  test "rate limiting is enforced per bound OAuth client" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Rate Limit #{unique}", "https://rl-#{unique}.example.com", sys)

    {:ok, client_a, secret_a} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "RL A #{unique}", actor: sys)

    {:ok, client_b, secret_b} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "RL B #{unique}", actor: sys)

    token_a = exchange_bound_client_token!(client_a.id, secret_a)
    token_b = exchange_bound_client_token!(client_b.id, secret_b)

    on_exit(fn ->
      RateLimiter.clear(:rum_session_summary, to_string(client_a.id))
      RateLimiter.clear(:rum_session_summary, to_string(client_b.id))
    end)

    {limit, _window} = RateLimiter.resolve_bucket(:rum_session_summary)
    Enum.each(1..limit, fn _ -> RateLimiter.record(:rum_session_summary, to_string(client_a.id)) end)

    denied_a =
      token_a
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})

    assert json_response(denied_a, 429)["error"] == "rate_limited"

    allowed_b =
      token_b
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})

    assert json_response(allowed_b, 200) == @empty_summary
  end

  test "rotating or revoking a bound client immediately invalidates its old secret and issued tokens" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} = create_web_property("Lifecycle #{unique}", "https://life-#{unique}.example.com", sys)

    {:ok, client, secret_v1} =
      Credentials.create_web_property_client(wp.id, operator.id, name: "Lifecycle #{unique}", actor: sys)

    token_v1 = exchange_bound_client_token!(client.id, secret_v1)

    assert token_v1
           |> bearer_json_conn()
           |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})
           |> json_response(200) == @empty_summary

    # Rotate secret -> old secret and old JWT both stop working immediately
    {:ok, rotated_client, secret_v2} = Credentials.rotate_web_property_client(client, actor: sys)
    assert rotated_client.secret_version == 2
    assert secret_v2 != secret_v1

    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "client_credentials",
             "client_id" => to_string(client.id),
             "client_secret" => secret_v1
           })
           |> json_response(401)

    assert token_v1
           |> bearer_json_conn()
           |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})
           |> json_response(401)

    # New secret works
    token_v2 = exchange_bound_client_token!(client.id, secret_v2)

    assert token_v2
           |> bearer_json_conn()
           |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})
           |> json_response(200) == @empty_summary

    # Revoke client -> new secret and v2 JWT both stop working immediately
    {:ok, revoked_client} = Credentials.revoke_web_property_client(rotated_client, actor: sys)
    assert revoked_client.enabled == false
    assert revoked_client.revoked_at

    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "client_credentials",
             "client_id" => to_string(client.id),
             "client_secret" => secret_v2
           })
           |> json_response(401)

    assert token_v2
           |> bearer_json_conn()
           |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"})
           |> json_response(401)

    # Personal user client listing does not expose web-property-bound clients
    {:ok, personal_clients} = OAuthClient.list_by_user(operator.id, actor: sys)
    refute Enum.any?(personal_clients, &(&1.id == client.id))
  end

  defp set_scopes(client, scopes) do
    Repo.transaction(fn ->
      case Repo.query("UPDATE platform.oauth_clients SET scopes = $1 WHERE id = $2", [
             scopes,
             Ecto.UUID.dump!(client.id)
           ]) do
        {:ok, result} -> result
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  defp create_web_property(name, canonical_origin, actor) do
    WebProperty
    |> Ash.Changeset.for_create(:create, %{name: name, canonical_origin: canonical_origin})
    |> Ash.create(actor: actor)
  end

  defp exchange_bound_client_token!(client_id, client_secret) do
    body =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(client_id),
        "client_secret" => client_secret,
        "scope" => "rum.session_summary"
      })
      |> json_response(200)

    assert body["token_type"] == "Bearer"
    assert body["scope"] == "rum.session_summary"

    token = body["access_token"]
    assert {:ok, claims} = Guardian.verify_rum_session_summary_token(token)
    assert claims["typ"] == "rum_session_summary"
    assert claims["sub"] == "oauth_client:#{client_id}"

    token
  end

  defp bearer_json_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  defp insert_rum_beacon!(web_property, session_id, observed_at, attrs) do
    uri = URI.parse(web_property.canonical_origin)

    Repo.query!(
      """
      INSERT INTO platform.rum_beacons (
        web_property_id, observed_at, beacon_id, canonical_origin, environment,
        url, host, path, metric_path, referrer, initiator, trace_id, session_id,
        user_agent, device_type, lcp_ms, inp_ms, client_ip, country, region, city,
        asn, as_org
      ) VALUES (
        $1, $2, $3, $4, $5,
        $6, $7, $8, $9, $10, $11, $12, $13,
        $14, $15, $16, $17, $18, $19, $20, $21,
        $22, $23
      )
      """,
      [
        to_string(web_property.id),
        observed_at,
        Map.fetch!(attrs, :beacon_id),
        web_property.canonical_origin,
        to_string(web_property.environment),
        Map.get(attrs, :url, web_property.canonical_origin <> Map.fetch!(attrs, :path)),
        uri.host,
        Map.fetch!(attrs, :path),
        Map.fetch!(attrs, :path),
        Map.get(attrs, :referrer, ""),
        Map.get(attrs, :initiator, "document"),
        Map.get(attrs, :trace_id, ""),
        session_id,
        Map.get(attrs, :user_agent, ""),
        Map.get(attrs, :device_type, ""),
        Map.get(attrs, :lcp_ms),
        Map.get(attrs, :inp_ms),
        Map.get(attrs, :client_ip, ""),
        Map.get(attrs, :country, ""),
        Map.get(attrs, :region, ""),
        Map.get(attrs, :city, ""),
        Map.get(attrs, :asn),
        Map.get(attrs, :as_org, "")
      ]
    )
  end
end
