defmodule ServiceRadarWebNGWeb.Api.DocsSearchDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias Ash.Error.Forbidden
  alias Guardian.Token.Jwt
  alias ServiceRadar.Docs.BundleLoader
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Inventory.WebProperty
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    RateLimiter.clear(:oauth_client_credentials, "127.0.0.1")

    on_exit(fn ->
      RateLimiter.clear(:oauth_client_credentials, "127.0.0.1")
    end)

    source = "docs-api-#{System.unique_integer([:positive])}"
    page = "https://docs.example.test/#{source}/docs/rum"
    long_section_body = "Synthetic pelican docs section. " <> String.duplicate("word ", 520)

    chunks = [
      docs_chunk(
        page,
        "",
        "Pelican Telemetry Guide",
        ["Pelican Telemetry Guide"],
        "Overview of synthetic pelican telemetry setup.",
        parent: "",
        position: 0,
        summary: "Synthetic telemetry guide."
      ),
      docs_chunk(
        page,
        "install",
        "Install the collector",
        ["Pelican Telemetry Guide", "Install the collector"],
        "Configure pelicanbeacon ingestion on every synthetic host.",
        parent: page,
        position: 1
      ),
      docs_chunk(
        page,
        "tuning",
        "Tuning",
        ["Pelican Telemetry Guide", "Install the collector", "Tuning"],
        long_section_body,
        parent: "#{page}#install",
        position: 2
      )
    ]

    bundle_path = write_docs_bundle!(tmp_dir, source, chunks)
    assert {:ok, ^source, :loaded} = BundleLoader.load(bundle_path)

    %{docs_source: source, docs_page: page}
  end

  test "docs.search token searches docs with optional limit and section expansion", %{
    docs_source: source,
    docs_page: page
  } do
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, client, secret} =
      Credentials.create_docs_search_client(admin.id,
        name: "Docs Search #{unique}",
        description: "Synthetic assistant search credential",
        actor: admin
      )

    token = exchange_docs_search_token!(client.id, secret)

    resp =
      token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon collector"})

    assert get_resp_header(resp, "cache-control") == ["no-store"]
    body = json_response(resp, 200)
    assert %{"hits" => [first_hit | _]} = body

    assert first_hit |> Map.keys() |> Enum.sort() == [
             "heading_path",
             "node_id",
             "score",
             "source",
             "text",
             "title",
             "url"
           ]

    assert first_hit["source"] == source
    assert first_hit["node_id"] == "#{page}#install"
    assert first_hit["url"] == "#{page}#install"
    assert first_hit["title"] == "Install the collector"
    assert first_hit["heading_path"] == ["Pelican Telemetry Guide", "Install the collector"]
    assert first_hit["text"] =~ "pelicanbeacon"
    assert is_float(first_hit["score"])

    expanded_resp =
      token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{
        "query" => "pelicanbeacon",
        "limit" => 1,
        "expand" => "section"
      })

    assert get_resp_header(expanded_resp, "cache-control") == ["no-store"]
    %{"hits" => [expanded_hit]} = json_response(expanded_resp, 200)
    assert expanded_hit["node_id"] == "#{page}#install"
    assert String.length(expanded_hit["text"]) > 2_000
    assert String.length(expanded_hit["text"]) <= 4_000
    assert expanded_hit["text"] =~ "Synthetic pelican docs section"
  end

  test "returns 422 validation errors for missing, invalid, or over-limit parameters" do
    admin = admin_user_fixture()

    {:ok, client, secret} =
      Credentials.create_docs_search_client(admin.id,
        name: "Docs Validation #{System.unique_integer([:positive])}",
        actor: admin
      )

    token = exchange_docs_search_token!(client.id, secret)

    for invalid_payload <- [
          %{},
          %{"query" => ""},
          %{"query" => "   "},
          %{"query" => 123},
          %{"query" => String.duplicate("a", 501)},
          %{"query" => "pelicanbeacon", "limit" => 0},
          %{"query" => "pelicanbeacon", "limit" => 11},
          %{"query" => "pelicanbeacon", "limit" => "5"},
          %{"query" => "pelicanbeacon", "expand" => "full"}
        ] do
      resp =
        token
        |> bearer_json_conn()
        |> post("/api/v1/docs/search", invalid_payload)

      assert get_resp_header(resp, "cache-control") == ["no-store"]
      body = json_response(resp, 422)
      assert body["error"] == "validation_error"
      assert is_binary(body["field"])
      assert is_binary(body["message"])
    end
  end

  test "docs.search token is rejected on /mcp, /api/query, /api/srql/*, /api/v1/rum/session-summary, and every other route" do
    prev_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, prev_mcp) end)

    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, docs_client, docs_secret} =
      Credentials.create_docs_search_client(admin.id,
        name: "Confined Docs #{unique}",
        actor: admin
      )

    docs_token = exchange_docs_search_token!(docs_client.id, docs_secret)

    denied_responses = [
      docs_token
      |> bearer_json_conn()
      |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}),
      docs_token |> bearer_json_conn() |> post("/api/query", %{"query" => "in:devices limit:1"}),
      docs_token |> bearer_json_conn() |> get("/api/srql/catalog"),
      docs_token |> bearer_json_conn() |> get("/api/devices"),
      docs_token |> bearer_json_conn() |> get("/api/admin/edge-packages"),
      docs_token |> bearer_json_conn() |> get("/api/v1/source-inventory"),
      docs_token
      |> bearer_json_conn()
      |> put_req_header("content-type", "application/vnd.api+json")
      |> get("/api/v2/event-rules"),
      docs_token |> bearer_json_conn() |> get("/api/docs/v1/admin/openapi.json"),
      docs_token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"}),
      docs_token
      |> bearer_json_conn()
      |> post("/api/edge-packages/#{Ecto.UUID.generate()}/bundle", %{}),
      docs_token
      |> bearer_json_conn()
      |> post("/api/admin/edge-packages/#{Ecto.UUID.generate()}/download", %{}),
      docs_token |> bearer_json_conn() |> post("/api/v1/cli/auth/device", %{}),
      docs_token |> bearer_json_conn() |> post("/api/security/csp-report", %{}),
      docs_token |> bearer_json_conn() |> post("/api/notifications/callbacks/slack", %{}),
      docs_token
      |> bearer_json_conn()
      |> put_req_header("accept", "text/html")
      |> get("/api/notifications/actions/unknown"),
      docs_token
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

    # Coarse API tokens, user access tokens, and rum.session_summary tokens MUST be rejected.
    for scopes <- [["read"], ["write"], ["admin"], ["mcp"]] do
      {:ok, api_token, _claims} = Guardian.create_api_token(admin, scopes: scopes)

      resp =
        api_token
        |> bearer_json_conn()
        |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

      assert resp.status == 401
    end

    {:ok, user_access_token, _claims} = Guardian.create_access_token(admin)

    user_resp =
      user_access_token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

    assert user_resp.status == 401

    {:ok, wp} =
      WebProperty
      |> Ash.Changeset.for_create(:create, %{
        name: "RUM Isolation #{unique}",
        canonical_origin: "https://rum-#{unique}.example.com"
      })
      |> Ash.create(actor: sys)

    {:ok, rum_client, rum_secret} =
      Credentials.create_web_property_client(wp.id, admin.id,
        name: "RUM Isolation #{unique}",
        actor: sys
      )

    rum_token =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(rum_client.id),
        "client_secret" => rum_secret,
        "scope" => "rum.session_summary"
      })
      |> json_response(200)
      |> Map.fetch!("access_token")

    rum_resp =
      rum_token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

    assert json_response(rum_resp, 403)["error"] == "insufficient_scope"

    # A docs_search token carrying mismatched scope claims returns 403 insufficient_scope.
    {:ok, _tok, valid_claims} = Guardian.create_docs_search_token(docs_client)
    bad_scope_claims = Map.put(valid_claims, "scope", "read")
    {:ok, bad_scope_token} = Jwt.create_token(Guardian, bad_scope_claims)

    bad_scope_resp =
      bad_scope_token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

    assert json_response(bad_scope_resp, 403)["error"] == "insufficient_scope"
  end

  test "docs.search cannot be granted via personal clients or without settings.api_credentials.manage" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    assert {:error, _} =
             Credentials.create_client(admin.id,
               name: "Personal Docs Invalid #{unique}",
               scopes: ["docs.search"],
               actor: sys
             )

    {:ok, personal_client, personal_secret} =
      Credentials.create_client(admin.id,
        name: "Personal Read #{unique}",
        scopes: ["read", "mcp"],
        actor: sys
      )

    denied_personal =
      post(build_conn(), "/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(personal_client.id),
        "client_secret" => personal_secret,
        "scope" => "docs.search"
      })

    assert denied_personal.status in [400, 403]

    {:ok, docs_client, docs_secret} =
      Credentials.create_docs_search_client(admin.id,
        name: "Docs Only #{unique}",
        actor: admin
      )

    for bad_scope <- ["read", "mcp", "rum.session_summary", "read docs.search"] do
      denied =
        post(build_conn(), "/oauth/token", %{
          "grant_type" => "client_credentials",
          "client_id" => to_string(docs_client.id),
          "client_secret" => docs_secret,
          "scope" => bad_scope
        })

      assert json_response(denied, 400)["error"] == "invalid_scope"
    end

    limited_actor = %{
      id: admin.id,
      role: :admin,
      email: admin.email,
      permissions: MapSet.new(["settings.networks.manage", "settings.mcp.manage", "devices.view"])
    }

    assert {:error, %Forbidden{}} =
             Credentials.create_docs_search_client(admin.id,
               name: "Unauthorized Docs #{unique}",
               actor: limited_actor
             )
  end

  test "the database enforces three mutually exclusive arms on oauth_clients_web_property_scope_check" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} =
      WebProperty
      |> Ash.Changeset.for_create(:create, %{
        name: "Constraint #{unique}",
        canonical_origin: "https://constraint-#{unique}.example.com"
      })
      |> Ash.create(actor: sys)

    {:ok, bound, _secret} =
      Credentials.create_web_property_client(wp.id, admin.id, name: "Bound #{unique}", actor: sys)

    {:ok, docs, _secret} =
      Credentials.create_docs_search_client(admin.id, name: "Docs #{unique}", actor: admin)

    {:ok, personal, _secret} =
      Credentials.create_client(admin.id, name: "Personal #{unique}", scopes: ["read"], actor: sys)

    assert {:ok, %{num_rows: 1}} = set_scopes(bound, ["rum.session_summary"])
    assert {:ok, %{num_rows: 1}} = set_scopes(docs, ["docs.search"])
    assert {:ok, %{num_rows: 1}} = set_scopes(personal, ["read", "mcp"])

    for {client, scopes} <- [
          {bound, ["docs.search"]},
          {bound, ["docs.search", "rum.session_summary"]},
          {bound, ["read"]},
          {docs, ["docs.search", "read"]},
          {docs, ["rum.session_summary"]},
          {docs, ["docs.search", "rum.session_summary"]},
          {personal, ["docs.search"]},
          {personal, ["read", "docs.search"]},
          {personal, ["rum.session_summary"]}
        ] do
      assert {:error, %Postgrex.Error{postgres: postgres}} = set_scopes(client, scopes)
      assert postgres.code == :check_violation
      assert postgres.constraint == "oauth_clients_web_property_scope_check"
    end
  end

  test "docs.search clients are isolated from personal credential management actions" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, docs_client, _secret} =
      Credentials.create_docs_search_client(admin.id,
        name: "Isolated Docs #{unique}",
        actor: admin
      )

    owner = %{
      id: admin.id,
      role: :admin,
      email: admin.email,
      permissions: MapSet.new(["settings.api_credentials.manage", "devices.view"])
    }

    assert {:error, _} = OAuthClient.get_by_id(docs_client.id, actor: owner)
    assert {:error, %Forbidden{}} = OAuthClient.update(docs_client, %{name: "Renamed"}, actor: owner)
    assert {:error, %Forbidden{}} = OAuthClient.revoke(docs_client, %{}, actor: owner)
    assert {:error, %Forbidden{}} = OAuthClient.disable(docs_client, %{}, actor: owner)
    assert {:error, %Forbidden{}} = OAuthClient.enable(docs_client, %{}, actor: owner)
    assert {:error, %Forbidden{}} = OAuthClient.destroy(docs_client, actor: owner)

    {:ok, personal_clients} = OAuthClient.list_by_user(admin.id, actor: sys)
    refute Enum.any?(personal_clients, &(&1.id == docs_client.id))
  end

  test "rate limiting is enforced per docs.search OAuth client" do
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, client_a, secret_a} =
      Credentials.create_docs_search_client(admin.id, name: "Docs RL A #{unique}", actor: admin)

    {:ok, client_b, secret_b} =
      Credentials.create_docs_search_client(admin.id, name: "Docs RL B #{unique}", actor: admin)

    token_a = exchange_docs_search_token!(client_a.id, secret_a)
    token_b = exchange_docs_search_token!(client_b.id, secret_b)

    on_exit(fn ->
      RateLimiter.clear(:docs_search, to_string(client_a.id))
      RateLimiter.clear(:docs_search, to_string(client_b.id))
    end)

    {limit, _window} = RateLimiter.resolve_bucket(:docs_search)
    Enum.each(1..limit, fn _ -> RateLimiter.record(:docs_search, to_string(client_a.id)) end)

    denied_a =
      token_a
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

    assert json_response(denied_a, 429)["error"] == "rate_limited"

    allowed_b =
      token_b
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})

    assert %{"hits" => [_ | _]} = json_response(allowed_b, 200)
  end

  test "rotating or revoking a docs.search client immediately invalidates old secret and issued tokens" do
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, client, secret_v1} =
      Credentials.create_docs_search_client(admin.id,
        name: "Docs Lifecycle #{unique}",
        actor: admin
      )

    token_v1 = exchange_docs_search_token!(client.id, secret_v1)

    assert %{"hits" => [_ | _]} =
             token_v1
             |> bearer_json_conn()
             |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})
             |> json_response(200)

    {:ok, rotated_client, secret_v2} = Credentials.rotate_docs_search_client(client, actor: admin)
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
           |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})
           |> json_response(401)

    token_v2 = exchange_docs_search_token!(client.id, secret_v2)

    assert %{"hits" => [_ | _]} =
             token_v2
             |> bearer_json_conn()
             |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})
             |> json_response(200)

    {:ok, revoked_client} = Credentials.revoke_docs_search_client(rotated_client, actor: admin)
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
           |> post("/api/v1/docs/search", %{"query" => "pelicanbeacon"})
           |> json_response(401)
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

  defp exchange_docs_search_token!(client_id, client_secret) do
    body =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(client_id),
        "client_secret" => client_secret,
        "scope" => "docs.search"
      })
      |> json_response(200)

    assert body["token_type"] == "Bearer"
    assert body["scope"] == "docs.search"

    token = body["access_token"]
    assert {:ok, claims} = Guardian.verify_docs_search_token(token)
    assert claims["typ"] == "docs_search"
    assert claims["sub"] == "oauth_client:#{client_id}"

    token
  end

  defp bearer_json_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  defp docs_chunk(page_url, anchor, title, heading_path, body, opts) do
    node_id = if anchor == "", do: page_url, else: "#{page_url}##{anchor}"

    %{
      "chunk_key" => "#{page_url}##{anchor}:1",
      "url" => node_id,
      "title" => title,
      "heading_path" => heading_path,
      "body" => body,
      "content_hash" =>
        :sha256
        |> :crypto.hash(Jason.encode!([title, heading_path, body]))
        |> Base.encode16(case: :lower),
      "node_id" => node_id,
      "parent_id" => Keyword.fetch!(opts, :parent),
      "position" => Keyword.fetch!(opts, :position),
      "sidebar_placements" => Keyword.get(opts, :placements, []),
      "summary" => Keyword.get(opts, :summary)
    }
  end

  defp write_docs_bundle!(dir, source, chunks) do
    ndjson = Enum.map_join(chunks, "", &(Jason.encode!(&1) <> "\n"))

    manifest = %{
      "source" => source,
      "version" => "1.0.0",
      "commit" => nil,
      "format" => 1,
      "chunk_count" => length(chunks),
      "sha256" => :sha256 |> :crypto.hash(ndjson) |> Base.encode16(case: :lower)
    }

    path = Path.join(dir, "#{source}.tar")

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        [
          {~c"manifest.json", Jason.encode!(manifest)},
          {~c"chunks.ndjson", ndjson}
        ]
      )

    path
  end
end
