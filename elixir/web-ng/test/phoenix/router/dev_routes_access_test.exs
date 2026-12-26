defmodule ServiceRadarWebNGWeb.Router.DevRoutesAccessTest do
  use ExUnit.Case, async: false
  use ServiceRadarWebNGWeb, :verified_routes

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Auth.ConfigCache

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint

  @live_paths ["/dev/ash", "/dev/dashboard/home"]
  @paths ["/dev/mailbox/json" | @live_paths]

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    case Process.whereis(ServiceRadar.PubSub) do
      nil -> start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
      _pid -> :ok
    end

    case Process.whereis(ConfigCache) do
      nil -> start_supervised!({ConfigCache, ttl_ms: 60_000})
      _pid -> :ok
    end

    previous_loader = Application.fetch_env(:serviceradar_web_ng, :auth_settings_loader)
    previous_dev_routes = Application.fetch_env(:serviceradar_web_ng, :dev_routes)

    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
      {:error, :not_configured}
    end)

    Application.put_env(:serviceradar_web_ng, :dev_routes, true)

    on_exit(fn ->
      case previous_loader do
        {:ok, loader} -> Application.put_env(:serviceradar_web_ng, :auth_settings_loader, loader)
        :error -> Application.delete_env(:serviceradar_web_ng, :auth_settings_loader)
      end

      case previous_dev_routes do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :dev_routes, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :dev_routes)
      end

      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
      end
    end)

    {:ok, conn: build_conn()}
  end

  test "returns 404 when dev_routes is false, unset, nil, or non-boolean", %{conn: conn} do
    admin_conn = assign_scope(conn, :admin, ["settings.rbac.manage"])

    for flag_setting <- [:delete, nil, false, "true", 1] do
      case flag_setting do
        :delete -> Application.delete_env(:serviceradar_web_ng, :dev_routes)
        value -> Application.put_env(:serviceradar_web_ng, :dev_routes, value)
      end

      for path <- @paths, visitor <- [conn, admin_conn] do
        response_conn = get(visitor, path)
        assert response_conn.status == 404
        assert response_conn.resp_body == "Not Found"
      end
    end
  end

  test "redirects anonymous visitors to log-in and stores return path", %{conn: conn} do
    for path <- @paths do
      response_conn = get(conn, path)
      assert redirected_to(response_conn) == ~p"/users/log-in"
      assert Plug.Conn.get_session(response_conn, :user_return_to) == path
    end
  end

  test "refuses a viewer on all /dev routes", %{conn: conn} do
    viewer_conn = assign_scope(conn, :viewer, [])

    for path <- @paths do
      assert viewer_conn |> get(path) |> redirected_to() == ~p"/dashboard"
    end
  end

  test "refuses an admin narrowed by effective permissions lacking settings.rbac.manage", %{conn: conn} do
    narrowed_conn = assign_scope(conn, :admin, ["settings.jobs.manage"])

    for path <- @paths do
      assert narrowed_conn |> get(path) |> redirected_to() == ~p"/dashboard"
    end
  end

  test "full administrator renders mailbox preview, AshAdmin without actor/tenant controls, and LiveDashboard", %{
    conn: conn
  } do
    {:ok, _} = Application.ensure_all_started(:swoosh)
    admin_conn = assign_scope(conn, :admin, ["settings.rbac.manage"])

    mailbox_conn = get(admin_conn, "/dev/mailbox/json")
    assert mailbox_conn.status == 200
    assert %{"data" => _emails} = Jason.decode!(mailbox_conn.resp_body)

    ash_conn =
      admin_conn
      |> Plug.Test.put_req_cookie("actor_authorizing", "false")
      |> Plug.Test.put_req_cookie("actor_paused", "true")
      |> Plug.Test.put_req_cookie("tenant", "other")
      |> get("/dev/ash")

    assert ash_conn.status == 200
    ash_doc = LazyHTML.from_document(ash_conn.resp_body)
    assert ash_doc |> LazyHTML.query("title") |> LazyHTML.text() =~ "Ash Admin"
    assert ash_doc |> LazyHTML.query(~s([phx-click="toggle_authorizing"])) |> Enum.empty?()
    assert ash_doc |> LazyHTML.query(~s([phx-click="toggle_actor_paused"])) |> Enum.empty?()
    assert ash_doc |> LazyHTML.query(~s([phx-click="clear_actor"])) |> Enum.empty?()
    refute ash_conn.resp_body =~ "Set Actor"
    refute ash_conn.resp_body =~ "Set Tenant"

    dashboard_conn = get(admin_conn, "/dev/dashboard/home")
    assert dashboard_conn.status == 200
    assert dashboard_conn.resp_body =~ "LiveDashboard"
  end

  test "a page rendered while the flag was on cannot connect over websocket after the flag is turned off", %{
    conn: conn
  } do
    admin_conn = assign_scope(conn, :admin, ["settings.rbac.manage"])
    pages = Enum.map(@live_paths, &get(admin_conn, &1))

    for page <- pages do
      assert page.status == 200
    end

    Application.put_env(:serviceradar_web_ng, :dev_routes, false)

    for page <- pages do
      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(page)
    end
  end

  test "a page rendered without a verified session token is refused at websocket mount", %{conn: conn} do
    admin_conn = assign_scope(conn, :admin, ["settings.rbac.manage"])
    pages = Enum.map(@live_paths, &get(admin_conn, &1))

    for page <- pages do
      assert page.status == 200
      assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(page)
    end
  end

  defp assign_scope(conn, role, permissions) do
    user = %{
      id: Ecto.UUID.generate(),
      email: "dev-tools@example.com",
      role: role,
      role_profile_id: nil
    }

    scope = Scope.for_user(user, permissions: MapSet.new(permissions))
    Plug.Conn.assign(conn, :current_scope, scope)
  end
end
