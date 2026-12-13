defmodule ServiceRadarWebNGWeb.Api.DashboardProxyControllerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Plug.Conn

  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.DashboardProxyController
  alias ServiceRadarWebNGWeb.Auth.ConfigCache

  @endpoint ServiceRadarWebNGWeb.Endpoint
  @moduletag :db_free

  @secret_api_key "sk_live_dashboard_proxy_secret_never_log"
  @horizon_api_key "hrz_live_dashboard_proxy_secret_never_log"

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _apps} = Application.ensure_all_started(:plug)
    {:ok, _apps} = Application.ensure_all_started(:req)
    {:ok, _apps} = Application.ensure_all_started(:telemetry)

    previous_loader = Application.get_env(:serviceradar_web_ng, :auth_settings_loader)
    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:error, :not_configured} end)

    if is_nil(Process.whereis(ServiceRadar.PubSub)) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    if is_nil(Process.whereis(ConfigCache)) do
      start_supervised!(ConfigCache)
    end

    if is_nil(Process.whereis(RateLimiter)) do
      start_supervised!(RateLimiter)
    end

    if is_nil(Process.whereis(ServiceRadarWebNGWeb.Endpoint)) do
      start_supervised!(ServiceRadarWebNGWeb.Endpoint)
    end

    on_exit(fn ->
      restore_env(:auth_settings_loader, previous_loader)
    end)

    :ok
  end

  setup do
    prev_instance_resolver = Application.get_env(:serviceradar_web_ng, :dashboard_proxy_instance_resolver)
    prev_upstream_resolver = Application.get_env(:serviceradar_web_ng, :dashboard_proxy_upstream_resolver)
    prev_secret_resolver = Application.get_env(:serviceradar_web_ng, :dashboard_proxy_secret_resolver)
    prev_http_client = Application.get_env(:serviceradar_web_ng, :dashboard_proxy_http_client)
    prev_horizon_resolver = Application.get_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver)
    clear_rate_limiter()

    on_exit(fn ->
      restore_env(:dashboard_proxy_instance_resolver, prev_instance_resolver)
      restore_env(:dashboard_proxy_upstream_resolver, prev_upstream_resolver)
      restore_env(:dashboard_proxy_secret_resolver, prev_secret_resolver)
      restore_env(:dashboard_proxy_http_client, prev_http_client)
      restore_env(:horizon_proxy_upstream_resolver, prev_horizon_resolver)
      clear_rate_limiter()
    end)

    :ok
  end

  describe "authentication" do
    test "router rejects unauthenticated requests with 401" do
      conn =
        build_conn()
        |> put_req_header("accept", "application/json")
        |> get("/api/dashboards/custom-net/proxy/v1/sites/site-1")

      assert json_response(conn, 401) == %{"error" => "authentication_required"}
    end

    test "controller rejects nil current_scope with 401" do
      conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-1", nil)
      assert conn.status == 401
    end
  end

  describe "generic third-party dashboard package proxy" do
    setup do
      stub_instance(custom_net_instance())

      stub_secret_resolver(fn "cred-uuid-1", _actor -> {:ok, @secret_api_key} end)

      stub_http_client(fn req_opts ->
        send(self(), {:upstream_request, req_opts})

        {:ok,
         %Req.Response{
           status: 200,
           headers: %{"content-type" => ["application/json"]},
           body: Jason.encode!(%{"ok" => true})
         }}
      end)

      :ok
    end

    test "forwards manifest-declared GET route with custom header resolved from SecretBroker" do
      conn =
        call_proxy(
          :get,
          "/api/dashboards/custom-net/proxy/v1/sites/site-01?window=24h",
          scope_for_role(:viewer)
        )

      assert json_response(conn, 200) == %{"ok" => true}
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert_receive {:upstream_request, req_opts}
      assert req_opts[:method] == :get
      assert req_opts[:url] == "https://api.example.com/v1/sites/site-01?window=24h"
      assert {"x-api-key", @secret_api_key} in req_opts[:headers]
      assert {"accept", "application/json"} in req_opts[:headers]
    end

    test "forwards manifest-declared POST route with JSON body when caller has permission" do
      conn =
        call_proxy(
          :post,
          "/api/dashboards/custom-net/proxy/v1/alerts",
          scope_for_role(:operator),
          %{"site_id" => "site-01", "enabled" => true}
        )

      assert json_response(conn, 200) == %{"ok" => true}
      assert_receive {:upstream_request, req_opts}
      assert req_opts[:method] == :post
      assert req_opts[:url] == "https://api.example.com/v1/alerts"
      assert {"content-type", "application/json"} in req_opts[:headers]
      assert Jason.decode!(req_opts[:body]) == %{"site_id" => "site-01", "enabled" => true}
    end

    test "enforces per-route RBAC permission from manifest" do
      conn =
        call_proxy(
          :post,
          "/api/dashboards/custom-net/proxy/v1/alerts",
          scope_for_role(:viewer),
          %{"site_id" => "site-01"}
        )

      assert conn.status == 403
      refute_received {:upstream_request, _}
    end

    test "supports bearer auth and auth.type none without requiring a secret" do
      bearer_instance =
        custom_net_instance(%{
          "auth" => %{
            "type" => "bearer",
            "header" => "authorization",
            "prefix" => "Bearer ",
            "credential_setting" => "vendor_secret_id",
            "base_url_setting" => "vendor_base_url"
          }
        })

      stub_instance(bearer_instance)

      conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer))
      assert json_response(conn, 200) == %{"ok" => true}
      assert_receive {:upstream_request, req_opts}
      assert {"authorization", "Bearer #{@secret_api_key}"} in req_opts[:headers]

      no_auth_instance =
        custom_net_instance(%{
          "auth" => %{
            "type" => "none",
            "base_url_setting" => "vendor_base_url"
          }
        })

      stub_instance(no_auth_instance)

      conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer))
      assert json_response(conn, 200) == %{"ok" => true}
      assert_receive {:upstream_request, req_opts}
      refute Enum.any?(req_opts[:headers], fn {k, _} -> k in ["authorization", "x-api-key"] end)
    end
  end

  describe "built-in horizon integration without hardcoded OSS routes" do
    setup do
      horizon_instance = %{
        slug: "horizon",
        settings: %{},
        dashboard_package: %{
          status: :enabled,
          capabilities: ["api.proxy", "map.deck.render"],
          manifest: %{
            "api_proxy" => %{
              "auth" => %{"type" => "bearer", "integration" => "horizon"},
              "routes" => [
                %{
                  "method" => "GET",
                  "path" => "/api/v1/asn/:asn/routing-security",
                  "permission" => "analytics.view",
                  "params" => %{"asn" => "asn"}
                },
                %{
                  "method" => "GET",
                  "path" => "/api/v1/asn/:asn/forgeable-roas",
                  "permission" => "analytics.view",
                  "params" => %{"asn" => "asn"}
                }
              ]
            }
          }
        }
      }

      stub_instance(horizon_instance)

      Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
        {:ok, %{base_url: "https://api.horizon.serviceradar.cloud", api_key: @horizon_api_key}}
      end)

      stub_http_client(fn req_opts ->
        send(self(), {:upstream_request, req_opts})

        {:ok,
         %Req.Response{
           status: 200,
           headers: %{"content-type" => ["application/json"]},
           body: Jason.encode!(%{"asn" => 15_169, "status" => "ok"})
         }}
      end)

      :ok
    end

    test "routes manifest-declared Horizon endpoints using existing Horizon integration credentials" do
      conn =
        call_proxy(
          :get,
          "/api/dashboards/horizon/proxy/api/v1/asn/15169/routing-security",
          scope_for_role(:viewer)
        )

      assert json_response(conn, 200) == %{"asn" => 15_169, "status" => "ok"}
      assert_receive {:upstream_request, req_opts}
      assert req_opts[:url] == "https://api.horizon.serviceradar.cloud/api/v1/asn/15169/routing-security"
      assert {"authorization", "Bearer #{@horizon_api_key}"} in req_opts[:headers]

      conn =
        call_proxy(
          :get,
          "/api/dashboards/horizon/proxy/api/v1/asn/AS24940/forgeable-roas?limit=50",
          scope_for_role(:viewer)
        )

      assert json_response(conn, 200) == %{"asn" => 15_169, "status" => "ok"}
      assert_receive {:upstream_request, req_opts}
      assert req_opts[:url] == "https://api.horizon.serviceradar.cloud/api/v1/asn/AS24940/forgeable-roas?limit=50"
    end

    test "rejects invalid typed :asn param with 404" do
      conn =
        call_proxy(
          :get,
          "/api/dashboards/horizon/proxy/api/v1/asn/not-an-asn/routing-security",
          scope_for_role(:viewer)
        )

      assert conn.status == 404
      refute_received {:upstream_request, _}
    end
  end

  describe "fail-closed security invariants" do
    setup do
      stub_instance(custom_net_instance())
      stub_secret_resolver(fn "cred-uuid-1", _actor -> {:ok, @secret_api_key} end)

      stub_http_client(fn req_opts ->
        send(self(), {:upstream_request, req_opts})
        {:ok, %Req.Response{status: 200, headers: %{}, body: "{}"}}
      end)

      :ok
    end

    test "returns 404 when package lacks api.proxy capability or is disabled" do
      no_cap = put_in(custom_net_instance(), [:dashboard_package, :capabilities], ["srql.execute"])
      stub_instance(no_cap)

      assert call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer)).status ==
               404

      disabled = put_in(custom_net_instance(), [:dashboard_package, :status], :disabled)
      stub_instance(disabled)

      assert call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer)).status ==
               404

      refute_received {:upstream_request, _}
    end

    test "rejects undeclared routes, traversal attempts, and encoded slashes with 404" do
      for path <- [
            "/api/dashboards/custom-net/proxy/v1/admin/secrets",
            "/api/dashboards/custom-net/proxy/v1/sites/..",
            "/api/dashboards/custom-net/proxy/v1/sites/site-01%2F..%2Fadmin"
          ] do
        conn = call_proxy(:get, path, scope_for_role(:admin))
        assert conn.status == 404
      end

      refute_received {:upstream_request, _}
    end

    test "rejects token query parameters with 400" do
      conn =
        call_proxy(
          :get,
          "/api/dashboards/custom-net/proxy/v1/sites/site-01?token=leaked",
          scope_for_role(:viewer)
        )

      assert json_response(conn, 400) == %{"error" => "invalid_query"}
      refute_received {:upstream_request, _}
    end

    test "rejects upstream base URLs outside manifest allowed_hosts with 502" do
      rogue_host = put_in(custom_net_instance(), [:settings, "vendor_base_url"], "https://evil.example.net")
      stub_instance(rogue_host)

      conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer))
      assert json_response(conn, 502) == %{"error" => "dashboard_upstream_host_not_allowed"}
      refute_received {:upstream_request, _}
    end

    test "rejects SSRF private IP or non-HTTPS upstream URLs with 502" do
      ssrf = put_in(custom_net_instance(), [:settings, "vendor_base_url"], "http://169.254.169.254")
      stub_instance(ssrf)

      conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer))
      assert json_response(conn, 502) == %{"error" => "dashboard_upstream_invalid"}
      refute_received {:upstream_request, _}
    end

    test "never logs secrets when upstream fails" do
      stub_http_client(fn _req_opts ->
        {:error, {:unexpected, @secret_api_key}}
      end)

      log =
        capture_log(fn ->
          conn = call_proxy(:get, "/api/dashboards/custom-net/proxy/v1/sites/site-01", scope_for_role(:viewer))
          assert json_response(conn, 502) == %{"error" => "dashboard_upstream_unavailable"}
        end)

      refute String.contains?(log, @secret_api_key)
    end
  end

  defp custom_net_instance(api_proxy_overrides \\ %{}) do
    base_proxy = %{
      "allowed_hosts" => ["api.example.com"],
      "auth" => %{
        "type" => "header",
        "header" => "x-api-key",
        "credential_setting" => "vendor_secret_id",
        "base_url_setting" => "vendor_base_url"
      },
      "routes" => [
        %{
          "method" => "GET",
          "path" => "/v1/sites/:site_id",
          "permission" => "analytics.view",
          "params" => %{"site_id" => "id"}
        },
        %{
          "method" => "POST",
          "path" => "/v1/alerts",
          "permission" => "settings.integrations.manage",
          "params" => %{}
        }
      ]
    }

    %{
      slug: "custom-net",
      settings: %{
        "vendor_base_url" => "https://api.example.com",
        "vendor_secret_id" => "cred-uuid-1"
      },
      dashboard_package: %{
        status: :enabled,
        capabilities: ["api.proxy", "map.deck.render"],
        manifest: %{
          "api_proxy" => Map.merge(base_proxy, api_proxy_overrides)
        }
      }
    }
  end

  defp call_proxy(method, full_path, scope, body_params \\ nil) do
    uri = URI.parse(full_path)
    ["api", "dashboards", slug, "proxy" | path_segments] = String.split(uri.path, "/", trim: true)

    conn =
      method
      |> build_conn(full_path)
      |> put_req_header("accept", "application/json")
      |> Phoenix.Controller.accepts(["json"])
      |> assign(:current_scope, scope)
      |> Map.put(:params, %{"slug" => slug, "path" => path_segments})

    conn =
      if is_map(body_params) do
        Map.put(conn, :body_params, body_params)
      else
        conn
      end

    DashboardProxyController.call(conn, :proxy)
  end

  defp scope_for_role(role) do
    Scope.for_user(
      %{
        id: "00000000-0000-4000-8000-000000000001",
        email: "#{role}@example.com",
        role: role,
        role_profile_id: nil
      },
      permissions: Catalog.permissions_for_role(role)
    )
  end

  defp clear_rate_limiter do
    table = RateLimiter.__table__()

    if :ets.whereis(table) != :undefined do
      :ets.delete_all_objects(table)
    end
  end

  defp stub_instance(instance) do
    Application.put_env(:serviceradar_web_ng, :dashboard_proxy_instance_resolver, fn slug, _scope ->
      if slug == instance.slug, do: {:ok, instance}, else: {:error, :not_found}
    end)
  end

  defp stub_secret_resolver(fun) do
    Application.put_env(:serviceradar_web_ng, :dashboard_proxy_secret_resolver, fun)
  end

  defp stub_http_client(fun) do
    Application.put_env(:serviceradar_web_ng, :dashboard_proxy_http_client, fun)
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
