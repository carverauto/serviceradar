defmodule ServiceRadarWebNGWeb.Settings.MobileDevicesLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth.MobileDevices
  alias ServiceRadarWebNG.RBAC

  @moduletag :web_ng_shared_fixture_db

  @path "/settings/mobile-devices"

  setup do
    %{user: viewer_user_fixture(), other: viewer_user_fixture()}
  end

  test "the setup API and both device views share only the trusted address and leave grants alone", %{user: user} do
    endpoint = ServiceRadarWebNGWeb.Endpoint
    previous = Application.fetch_env!(:serviceradar_web_ng, endpoint)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, endpoint, previous) end)
    url = [scheme: "https", host: "camera.example.com", port: 9443, path: "/install"]
    Application.put_env(:serviceradar_web_ng, endpoint, Keyword.put(previous, :url, url))

    {phone, _} = sign_in(user, installation())
    expected = "https://camera.example.com:9443/install"

    for {actor, path} <- [{user, @path}, {admin_user_fixture(), @path <> "?view=all"}] do
      conn = log_in_user(build_conn(), actor)
      grants = conn |> get(~p"/api/v1/mobile-devices") |> json_response(200)

      assert %{"server_url" => expected} ==
               conn
               |> put_req_header("x-forwarded-host", "untrusted.example.com")
               |> get(~p"/api/v1/mobile-devices/setup", %{"server_url" => "https://untrusted.example.com"})
               |> json_response(200)

      {:ok, view, _} = open(actor, path)
      refute has_element?(view, "#mobile-setup-code")
      view |> element("#add-phone") |> render_click()
      assert has_element?(view, ~s(#mobile-setup-code[data-url="#{expected}"]))
      assert has_element?(view, "#mobile-server-url", expected)
      assert has_element?(view, row(phone))
      view |> element("#add-phone") |> render_click()
      refute has_element?(view, "#mobile-setup-code")

      after_setup = conn |> get(~p"/api/v1/mobile-devices") |> json_response(200)
      assert Enum.map(after_setup["devices"], & &1["id"]) == Enum.map(grants["devices"], & &1["id"])
    end

    Application.put_env(:serviceradar_web_ng, endpoint, Keyword.put(previous, :url, host: "example.com"))
    conn = log_in_user(build_conn(), user)
    assert %{"error" => "invalid_server_url"} == conn |> get(~p"/api/v1/mobile-devices/setup") |> json_response(503)
    {:ok, view, _} = open(user, @path)
    view |> element("#add-phone") |> render_click()
    refute has_element?(view, "#mobile-setup-code")
    assert has_element?(view, "#mobile-setup", "enter manually")
  end

  describe "a user without the MCP permission" do
    # Every built-in role has it.
    setup %{user: user}, do: %{user: without_mcp_permission(user)}

    test "sees only their own devices and signs one out", %{user: user, other: other} do
      {phone, phone_tokens} = sign_in(user, installation(device_name: "Test <phone>"))
      {tablet, tablet_tokens} = sign_in(user, installation(device_name: "Test tablet"))
      {theirs, _} = sign_in(other, installation(device_name: "Other phone"))

      {:ok, view, html} = open(user, @path)
      assert html =~ "Test &lt;phone&gt;"
      assert has_element?(view, row(tablet), "Password")
      refute has_element?(view, row(theirs))

      view |> element("#{row(phone)} button", "Revoke") |> render_click()

      assert has_element?(view, row(phone), "Revoked")
      assert has_element?(view, row(tablet), "Active")
      assert refresh(phone_tokens.refresh_token) == {:error, :invalid_grant}
      assert {:ok, _} = refresh(tablet_tokens.refresh_token)
    end

    test "cannot reach other users' devices by address or by a forged event", %{user: user, other: other} do
      {theirs, _} = sign_in(other, installation(device_name: "Other phone"))

      {:ok, view, html} = open(user, @path <> "?view=all")
      refute html =~ "Other phone"
      refute html =~ "All users"

      assert render_click(view, "revoke", %{"id" => theirs.id}) =~ "Device not found."
      refute reload(theirs).revoked_at
    end

    test "cannot list them past the page either", %{user: user, other: other} do
      sign_in(other, installation())

      assert MobileDevices.list(scope(user), :all, 1) == {:ok, %{devices: [], more?: false}}
      refute match?({:ok, [_ | _]}, McpOAuthGrant.list_by_user(other.id, scope: scope(user)))
    end

    test "still sees and ends no MCP grant, not even their own", %{user: user} do
      mcp = mcp_grant(user)
      {phone, _} = sign_in(user, installation())

      assert {:ok, [listed]} = McpOAuthGrant.list_by_user(user.id, scope: scope(user))
      assert listed.id == phone.id
      assert {:error, _} = McpOAuthGrant.revoke(mcp, scope: scope(user))
      refute reload(mcp).revoked_at
    end
  end

  describe "an administrator" do
    test "lists every user's devices, and signing one out is recorded under their name", %{other: other} do
      admin = admin_user_fixture()
      {theirs, tokens} = sign_in(other, installation(device_name: "Other phone"))

      {:ok, view, _html} = open(admin, @path)
      refute has_element?(view, row(theirs))

      view |> element("a[href*='view=all']") |> render_click()
      assert has_element?(view, row(theirs), to_string(other.email))

      view |> element("#{row(theirs)} button", "Revoke") |> render_click()

      assert reload(theirs).revoked_at
      assert refresh(tokens.refresh_token) == {:error, :invalid_grant}

      assert [event] = revocations(theirs)
      assert event.actor_id == admin.id
      assert event.details["user_id"] == other.id
    end

    test "sees only their own devices once the permission is removed, even on an open page", %{other: other} do
      admin = admin_user_fixture()
      {own, _} = sign_in(admin, installation(device_name: "Own phone"))
      {theirs, _} = sign_in(other, installation(device_name: "Other phone"))

      {:ok, view, _html} = open(admin, @path)
      assert has_element?(view, "a[href*='view=all']")

      User.update_role!(admin, %{role: :viewer}, actor: system_actor())
      view |> element("a[href*='view=all']") |> render_click()

      assert has_element?(view, row(own))
      refute has_element?(view, row(theirs))
      refute render(view) =~ to_string(other.email)
      refute has_element?(view, "a[href*='view=all']")
    end

    test "cannot end an MCP grant from this page" do
      admin = admin_user_fixture()
      mcp = mcp_grant(admin)

      {:ok, view, _html} = open(admin, @path)

      assert render_click(view, "revoke", %{"id" => mcp.id}) =~ "Device not found."
      refute reload(mcp).revoked_at
    end
  end

  test "a device whose sign-in has run out under the current limits is shown as expired", %{user: user} do
    {phone, _} = sign_in(user, installation())
    age_sign_in(phone, 72)
    {:ok, view, _html} = open(user, @path)
    assert has_element?(view, row(phone), "Active")

    set_limits(%{mobile_idle_days: 2})

    {:ok, view, _html} = open(user, @path)
    assert has_element?(view, row(phone), "Expired")
  end

  test "longer lists are paged, with signed-in devices before revoked ones", %{user: user} do
    {newest_revoked, grants} =
      1..26
      |> Enum.map(fn _ -> user |> sign_in(installation()) |> elem(0) end)
      |> List.pop_at(-1)

    :ok = MobileDevices.revoke(scope(user), newest_revoked.id, "/settings/mobile-devices")

    {:ok, view, _html} = open(user, @path)
    assert Enum.all?(grants, &has_element?(view, row(&1)))
    refute has_element?(view, row(newest_revoked))

    view |> element("nav[aria-label='Pages'] a", "Next") |> render_click()
    assert has_element?(view, row(newest_revoked))
  end

  defp open(user, path), do: build_conn() |> log_in_user(user) |> live(path)

  defp row(grant), do: "#devices-#{grant.id}"

  defp scope(user), do: Scope.for_user(user, permissions: RBAC.permissions_for_scope(Scope.for_user(user)))

  defp without_mcp_permission(user) do
    permissions = :viewer |> Catalog.permissions_for_role() |> MapSet.delete("settings.mcp.manage") |> Enum.sort()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "No MCP #{System.unique_integer([:positive])}", permissions: permissions},
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    user
    |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: system_actor())
    |> Ash.update!()
  end

  defp mcp_grant(user) do
    McpOAuthGrant.create!(
      %{user_id: user.id, client_id: "serviceradar-mcp", scope: "mcp read", auth_method: :password},
      actor: SystemActor.system(:test)
    )
  end

  defp revocations(grant) do
    Events.flush()

    SecurityEvent
    |> Ash.read!(actor: SystemActor.system(:test))
    |> Enum.filter(&(&1.kind == :oauth_grant_revoked and &1.details["grant_id"] == grant.id))
  end
end
