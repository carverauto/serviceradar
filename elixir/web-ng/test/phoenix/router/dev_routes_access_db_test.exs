defmodule ServiceRadarWebNGWeb.Router.DevRoutesAccessDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.AccountsFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User

  @moduletag :web_ng_shared_fixture_db

  @live_paths ["/dev/ash", "/dev/dashboard/home"]
  @paths ["/dev/mailbox/json" | @live_paths]

  setup do
    previous = Application.fetch_env(:serviceradar_web_ng, :dev_routes)
    Application.put_env(:serviceradar_web_ng, :dev_routes, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :dev_routes, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :dev_routes)
      end
    end)
  end

  test "an anonymous visitor is sent to log-in", %{conn: conn} do
    for path <- @paths do
      assert conn |> get(path) |> redirected_to() == ~p"/users/log-in"
    end
  end

  test "a viewer is refused", %{conn: conn} do
    conn = log_in_user(conn, user_fixture(%{role: :viewer}))

    for path <- @paths do
      assert conn |> get(path) |> redirected_to() == ~p"/dashboard"
    end
  end

  test "an admin narrowed by a role profile is refused", %{conn: conn} do
    admin = narrow(user_fixture(%{role: :admin}), ["settings.jobs.manage"])
    conn = log_in_user(conn, admin)

    for path <- @paths do
      assert conn |> get(path) |> redirected_to() == ~p"/dashboard"
    end
  end

  test "a full administrator gets through", %{conn: conn} do
    conn = log_in_user(conn, user_fixture(%{role: :admin}))

    for path <- @paths do
      assert conn |> get(path) |> response(200)
    end
  end

  test "nobody gets through while the flag is off", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :dev_routes, false)
    admin_conn = log_in_user(conn, user_fixture(%{role: :admin}))

    for path <- @paths, visitor <- [conn, admin_conn] do
      assert visitor |> get(path) |> response(404)
    end
  end

  test "a page rendered earlier cannot connect after the flag is turned off", %{conn: conn} do
    conn = log_in_user(conn, user_fixture(%{role: :admin}))
    pages = Enum.map(@live_paths, &get(conn, &1))

    Application.put_env(:serviceradar_web_ng, :dev_routes, false)

    for page <- pages do
      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(page)
    end
  end

  defp narrow(user, permissions) do
    actor = SystemActor.system(:dev_routes_access_test)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "dev-routes-#{System.unique_integer([:positive])}",
          description: "Admin without RBAC management",
          permissions: permissions
        },
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, narrowed} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)
    RBAC.invalidate_user_cache(narrowed.id)
    narrowed
  end
end
