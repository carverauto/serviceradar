defmodule ServiceRadarWebNGWeb.UserLive.ApiCredentialsTest do
  @moduledoc """
  Regression coverage for the API credentials (OAuth client) management view.

  The delete/revoke handlers look the client up with `OAuthClient.get_by_id/2`.
  That read is governed by the owner policy
  (`user_id == ^actor(:id)` OR `is_admin()`), so it must be given the
  current-scope user as the Ash actor. Previously the actor was omitted, the
  read filtered to empty, and the handler surfaced a spurious
  "Client not found." — delete/revoke never worked.
  """
  use ServiceRadarWebNGWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.AccountsFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User

  @moduletag :web_ng_shared_fixture_db

  # Real logins stamp sudo mode in the session (20-minute window); the
  # ApiCredentials LiveView mounts under `:require_sudo_mode`, so tests must
  # simulate the freshly-authenticated session.
  defp put_sudo_mode(conn) do
    Plug.Conn.put_session(
      conn,
      "sudo_authenticated_at",
      DateTime.to_unix(DateTime.utc_now())
    )
  end

  defp create_client!(user, name) do
    {:ok, client, _secret} =
      Credentials.create_client(user.id,
        name: name,
        scopes: ["read"],
        actor: user
      )

    client
  end

  describe "permission gate" do
    test "redirects when the role profile omits settings.api_credentials.manage", %{conn: conn} do
      user = restrict_user(user_fixture(%{role: :viewer}), ["devices.view"])

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               conn
               |> log_in_user(user)
               |> put_sudo_mode()
               |> live(~p"/settings/api-credentials")
    end
  end

  describe "create_client modal and scopes" do
    setup %{conn: conn} do
      user = user_fixture()
      conn = conn |> log_in_user(user) |> put_sudo_mode()
      %{conn: conn, user: user}
    end

    test "checking Read, Write and MCP preserves all three and creates client with all scopes",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      # Open the create client modal
      render_click(lv, "open_create_modal")
      assert has_element?(lv, "#create-api-client-modal")

      # Initially, only Read is checked
      assert has_element?(lv, "#create-api-client-modal input[value='read'][checked]")
      refute has_element?(lv, "#create-api-client-modal input[value='write'][checked]")
      refute has_element?(lv, "#create-api-client-modal input[value='mcp'][checked]")

      # Form with read, write, and mcp checked together
      create_form =
        form(lv, "#create-api-client-modal form", %{
          "client" => %{
            "name" => "All Scopes Client",
            "description" => "Testing all scopes",
            "scopes" => ["read", "write", "mcp"]
          }
        })

      # Trigger validate_create (phx-change)
      render_change(create_form)

      # Assert all three stay checked in the modal
      assert has_element?(lv, "#create-api-client-modal input[value='read'][checked]")
      assert has_element?(lv, "#create-api-client-modal input[value='write'][checked]")
      assert has_element?(lv, "#create-api-client-modal input[value='mcp'][checked]")

      # Submit the form
      render_submit(create_form)

      # Verify secret modal opens
      assert has_element?(lv, "#api-client-secret-modal")

      # Verify client is saved in DB with all three scopes
      {:ok, clients} = OAuthClient.list_by_user(user.id, actor: user)
      client = Enum.find(clients, &(&1.name == "All Scopes Client"))
      assert client
      assert Enum.sort(client.scopes) == ["mcp", "read", "write"]
    end

    test "Docs search creates a docs.search-only client and cannot be combined", %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")
      render_click(lv, "open_create_modal")

      lv
      |> form("#create-api-client-modal form", %{
        "client" => %{"name" => "Mixed Docs Client", "scopes" => ["read", "docs.search"]}
      })
      |> render_submit()

      refute has_element?(lv, "#api-client-secret-modal")

      lv
      |> form("#create-api-client-modal form", %{
        "client" => %{"name" => "Docs Client", "scopes" => ["docs.search"]}
      })
      |> render_submit()

      assert has_element?(lv, "#api-client-secret-modal")

      {:ok, clients} = OAuthClient.list_by_user(user.id, actor: user)
      assert [%{scopes: ["docs.search"]}] = Enum.filter(clients, &(&1.name =~ "Docs Client"))
    end
  end

  describe "delete_client" do
    setup %{conn: conn} do
      user = user_fixture()
      conn = conn |> log_in_user(user) |> put_sudo_mode()
      %{conn: conn, user: user}
    end

    test "a user can delete their own OAuth client (regression: was 'Client not found')",
         %{conn: conn, user: user} do
      client = create_client!(user, "Deletable Client")

      {:ok, lv, html} = live(conn, ~p"/settings/api-credentials")
      assert html =~ "Deletable Client"

      result = render_click(lv, "delete_client", %{"id" => to_string(client.id)})

      assert result =~ "Client deleted successfully."
      refute result =~ "Client not found."

      # The client is actually destroyed, not just hidden.
      assert {:ok, []} = OAuthClient.list_by_user(user.id, actor: user)
    end

    test "a user can delete their own revoked OAuth client", %{conn: conn, user: user} do
      client = create_client!(user, "Revoked Client")
      {:ok, _} = OAuthClient.revoke(client, %{}, actor: user)

      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      # `:by_id` has no enabled/revoked filter, so a revoked client is still
      # findable (and deletable) once the actor is passed.
      result = render_click(lv, "delete_client", %{"id" => to_string(client.id)})

      assert result =~ "Client deleted successfully."
      refute result =~ "Client not found."
      assert {:ok, []} = OAuthClient.list_by_user(user.id, actor: user)
    end
  end

  describe "confirm_revoke" do
    setup %{conn: conn} do
      user = user_fixture()
      conn = conn |> log_in_user(user) |> put_sudo_mode()
      %{conn: conn, user: user}
    end

    test "a user can revoke their own OAuth client", %{conn: conn, user: user} do
      client = create_client!(user, "Revocable Client")

      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      result = render_click(lv, "confirm_revoke", %{"id" => to_string(client.id)})

      assert result =~ "Client revoked successfully."
      refute result =~ "Client not found."
    end
  end

  describe "docs.search credentials" do
    setup %{conn: conn} do
      user = user_fixture()
      conn = conn |> log_in_user(user) |> put_sudo_mode()
      %{conn: conn, user: user}
    end

    test "operator can create, rotate, and revoke a docs.search credential without leaking it into personal clients",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      create_form =
        form(lv, "#create-docs-search-client-form", %{
          "docs_search_client" => %{
            "name" => "Synthetic Docs Assistant",
            "description" => "Synthetic read-only docs search"
          }
        })

      render_submit(create_form)

      assert has_element?(lv, "#docs-search-client-secret-banner")
      assert has_element?(lv, "#docs-search-clients-table")

      {:ok, docs_clients} = OAuthClient.list_docs_search_clients(actor: user)
      client = Enum.find(docs_clients, &(&1.name == "Synthetic Docs Assistant"))
      assert client
      assert client.scopes == ["docs.search"]
      assert is_nil(client.web_property_id)

      # Must not appear in personal clients list
      assert {:ok, []} = OAuthClient.list_by_user(user.id, actor: user)

      # Rotate secret
      render_click(lv, "rotate_docs_search_client", %{"id" => to_string(client.id)})
      assert has_element?(lv, "#docs-search-client-secret-banner")

      {:ok, rotated_clients} = OAuthClient.list_docs_search_clients(actor: user)
      rotated = Enum.find(rotated_clients, &(&1.id == client.id))
      assert rotated.secret_version == 2

      # Revoke credential
      render_click(lv, "revoke_docs_search_client", %{"id" => to_string(client.id)})
      refute has_element?(lv, "#docs-search-client-secret-banner")

      {:ok, revoked_clients} = OAuthClient.list_docs_search_clients(actor: user)
      revoked = Enum.find(revoked_clients, &(&1.id == client.id))
      assert revoked.enabled == false
      assert revoked.revoked_at
    end
  end

  describe "copy handlers" do
    setup %{conn: conn} do
      user = user_fixture()
      conn = conn |> log_in_user(user) |> put_sudo_mode()
      %{conn: conn, user: user}
    end

    test "copy_client_id pushes the clipboard event the client listens for",
         %{conn: conn, user: user} do
      client = create_client!(user, "Copyable Client")

      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      render_click(lv, "copy_client_id", %{"id" => to_string(client.id)})

      # The client-side hook listens on "phx:clipboard" (see
      # assets/js/utils/window_events.js); pushing any other event name
      # silently does nothing, which was the reported bug.
      assert_push_event(lv, "clipboard", %{text: text})
      assert text == to_string(client.id)
    end

    test "copy_value pushes the clipboard event with the value", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/settings/api-credentials")

      render_click(lv, "copy_value", %{"value" => "copied-value"})

      assert_push_event(lv, "clipboard", %{text: "copied-value"})
    end
  end

  defp restrict_user(user, permissions) do
    actor = SystemActor.system(:api_credentials_rbac_test)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "api-creds-rbac-#{System.unique_integer([:positive])}",
          description: "catalog-gate fixture",
          permissions: permissions
        },
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, assigned} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)
    RBAC.invalidate_user_cache(assigned.id)
    RBAC.clear_process_cache()
    assigned
  end
end
