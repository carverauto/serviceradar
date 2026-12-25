defmodule ServiceRadarWebNGWeb.UserLive.ApiCredentialsCopyTest do
  @moduledoc """
  Database-free contract coverage for the copy buttons on ApiCredentials.

  Every copy button must dispatch `phx:clipboard` synchronously via `JS.dispatch`
  so browsers keep transient user activation (no WebSocket round-trip).
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.UserLive.ApiCredentials

  @moduletag :db_free

  test "all API credential copy buttons synchronously dispatch phx:clipboard with the full value" do
    personal_client = synthetic_client("00000000-0000-4000-8000-000000000101", "Personal Client")
    docs_client = synthetic_client("00000000-0000-4000-8000-000000000202", "Docs Client", ["docs.search"])
    new_client = synthetic_client("00000000-0000-4000-8000-000000000303", "New Client")

    new_secret = "synthetic-client-secret-alpha"
    docs_secret = "synthetic-docs-secret-beta"

    doc =
      (&ApiCredentials.render/1)
      |> render_component(
        flash: %{},
        current_scope: scope(),
        settings_active_view: nil,
        settings_active_category: nil,
        settings_breadcrumbs: [],
        settings_nav_tree: %{categories: [], groups: []},
        settings_palette: [],
        settings_stats: [],
        show_secret_modal: true,
        show_create_modal: false,
        show_revoke_modal: false,
        new_client: new_client,
        new_secret: new_secret,
        clients: [personal_client],
        docs_search_clients: [docs_client],
        revealed_docs_search_client: %{client: docs_client, secret: docs_secret, action: :created},
        base_url: "https://example.test"
      )
      |> LazyHTML.from_fragment()

    assert_clipboard_dispatch(doc, "#copy-client-id-#{personal_client.id}", personal_client.id)
    assert_clipboard_dispatch(doc, "#copy-docs-search-client-id-#{docs_client.id}", docs_client.id)
    assert_clipboard_dispatch(doc, "#copy-revealed-docs-search-client-id", docs_client.id)
    assert_clipboard_dispatch(doc, "#copy-revealed-docs-search-client-secret", docs_secret)
    assert_clipboard_dispatch(doc, "#copy-api-client-id-button", new_client.id)
    assert_clipboard_dispatch(doc, "#copy-api-client-secret-button", new_secret)

    # No legacy async server round-trip handlers should remain on the page.
    assert doc |> LazyHTML.query(~s([phx-click="copy_client_id"], [phx-click="copy_value"])) |> Enum.empty?()
  end

  defp assert_clipboard_dispatch(doc, selector, expected_text) do
    node = LazyHTML.query(doc, selector)
    assert [raw_click] = LazyHTML.attribute(node, "phx-click"), "expected #{selector} to have phx-click"
    assert LazyHTML.attribute(node, "phx-value-id") == []
    assert LazyHTML.attribute(node, "phx-value-text") == []

    assert [["dispatch", %{"event" => "phx:clipboard", "detail" => %{"text" => ^expected_text}}]] =
             Jason.decode!(raw_click)
  end

  defp scope do
    %Scope{
      user: %{id: "00000000-0000-4000-8000-000000000001", email: "synthetic@example.test", timezone: "Etc/UTC"},
      permissions: MapSet.new(["settings.api_credentials.manage"])
    }
  end

  defp synthetic_client(id, name, scopes \\ ["read"]) do
    %{
      id: id,
      name: name,
      description: nil,
      scopes: scopes,
      enabled: true,
      revoked_at: nil,
      last_used_at: nil,
      use_count: 0,
      secret_prefix: "sr_test",
      secret_version: 1
    }
  end
end
