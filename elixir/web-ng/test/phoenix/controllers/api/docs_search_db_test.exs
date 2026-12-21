defmodule ServiceRadarWebNGWeb.Api.DocsSearchDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Docs.BundleLoader
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Inventory.WebProperty
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.TestSupport.DocsBundleFixture

  @moduletag :web_ng_shared_fixture_db
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    RateLimiter.clear(:oauth_client_credentials, "127.0.0.1")
    on_exit(fn -> RateLimiter.clear(:oauth_client_credentials, "127.0.0.1") end)

    source = "api-docs-#{System.unique_integer([:positive])}"
    page = "https://docs.example.test/#{source}/docs/rum"

    chunks = [
      DocsBundleFixture.chunk(
        page,
        "",
        "RUM instrumentation",
        ["RUM instrumentation"],
        "Measure page loads with quokkabeacon.",
        parent: "",
        position: 0
      ),
      DocsBundleFixture.chunk(
        page,
        "install",
        "Install the snippet",
        ["RUM instrumentation", "Install the snippet"],
        "Add the quokkabeacon snippet to every page of the website.",
        parent: page,
        position: 1
      )
    ]

    path = DocsBundleFixture.write!(tmp_dir, source, chunks)
    assert {:ok, ^source, :loaded} = BundleLoader.load(path)

    %{docs_page: page}
  end

  test "a docs.search client gets a token without naming a scope and searches with the site assistant's request",
       %{docs_page: page} do
    {client, secret} = docs_client!()
    token = exchange_docs_token!(client.id, secret)

    body =
      token
      |> bearer_json_conn()
      |> post("/api/v1/docs/search", %{"query" => "quokkabeacon snippet website", "limit" => 5, "expand" => "section"})
      |> json_response(200)

    assert [_ | _] = hits = body["hits"]
    assert body["count"] == length(hits)

    for hit <- hits do
      assert String.starts_with?(hit["url"], page)
      assert is_binary(hit["title"])
      assert is_binary(hit["text"])
      assert is_binary(hit["node_id"])
      assert is_list(hit["heading_path"])
    end

    assert Enum.any?(hits, &String.contains?(&1["text"], "quokkabeacon snippet"))
  end

  test "invalid input is a 422 naming the field" do
    {client, secret} = docs_client!()
    token = exchange_docs_token!(client.id, secret)

    for {params, field} <- [
          {%{"query" => String.duplicate("a", 501)}, "query"},
          {%{"query" => ""}, "query"},
          {%{}, "query"},
          {%{"query" => "quokkabeacon", "limit" => 11}, "limit"},
          {%{"query" => "quokkabeacon", "expand" => "page"}, "expand"}
        ] do
      body =
        token
        |> bearer_json_conn()
        |> post("/api/v1/docs/search", params)
        |> json_response(422)

      assert body["error"] == "validation_error"
      assert body["field"] == field
    end
  end

  test "a docs.search token is refused on every other route" do
    prev_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, prev_mcp) end)

    {client, secret} = docs_client!()
    token = exchange_docs_token!(client.id, secret)

    for opts <- [[], [token_type: "docs_search"], [token_type: ["docs_search"]]] do
      assert {:error, _} = Guardian.verify_token(token, opts)
    end

    denied = [
      token |> bearer_json_conn() |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"}),
      token |> bearer_json_conn() |> post("/api/query", %{"query" => "in:devices limit:1"}),
      token |> bearer_json_conn() |> get("/api/srql/catalog"),
      token |> bearer_json_conn() |> get("/api/devices"),
      token |> bearer_json_conn() |> get("/api/v1/source-inventory"),
      token |> bearer_json_conn() |> get("/api/docs/v1/admin/openapi.json"),
      token
      |> bearer_json_conn()
      |> post("/api/v1/rum/session-summary", %{"session_id" => "#{Ecto.UUID.generate()}-abc123"}),
      token
      |> bearer_json_conn()
      |> put_req_header("content-type", "application/vnd.api+json")
      |> get("/api/v2/event-rules")
    ]

    for resp <- denied do
      assert resp.status in [401, 403], "expected 401/403 for #{resp.method} #{resp.request_path}, got #{resp.status}"
    end
  end

  test "the docs route refuses every credential except a docs.search token" do
    sys = system_actor()
    admin = admin_user_fixture()
    unique = System.unique_integer([:positive])

    {:ok, wp} =
      WebProperty
      |> Ash.Changeset.for_create(:create, %{
        name: "Docs #{unique}",
        canonical_origin: "https://docs-#{unique}.example.com"
      })
      |> Ash.create(actor: sys)

    {:ok, bound, _secret} = Credentials.create_web_property_client(wp.id, admin.id, name: "RUM #{unique}", actor: sys)
    {:ok, rum_token, _claims} = Guardian.create_rum_session_summary_token(bound)
    {:ok, access_token, _claims} = Guardian.create_access_token(admin)

    api_tokens =
      for scopes <- [[:read], [:write], [:admin], [:mcp]] do
        {:ok, api_token, _claims} = Guardian.create_api_token(admin, scopes: scopes)
        api_token
      end

    for token <- [rum_token, access_token, "not-a-token" | api_tokens] do
      resp = token |> bearer_json_conn() |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
      assert json_response(resp, 401)["error"] == "unauthorized"
    end

    anonymous =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})

    assert anonymous.status == 401
  end

  test "docs.search is the only scope its client can hold or be granted" do
    sys = system_actor()
    operator = operator_user_fixture()
    unique = System.unique_integer([:positive])

    assert {:error, _} =
             Credentials.create_client(operator.id,
               name: "Mixed #{unique}",
               scopes: ["docs.search", "read"],
               actor: sys
             )

    {client, secret} = docs_client!()

    for scopes <- [["docs.search", "read"], ["mcp", "docs.search"]] do
      assert {:error, %Postgrex.Error{postgres: postgres}} = set_scopes(client, scopes)
      assert postgres.code == :check_violation
      assert postgres.constraint == "oauth_clients_docs_search_scope_check"
    end

    for scope <- [nil, "read", "docs.search read", "mcp", ",", "docs.search,", " docs.search"] do
      body =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "client_credentials",
          "client_id" => to_string(client.id),
          "client_secret" => secret,
          "scope" => scope
        })
        |> json_response(400)

      assert body["error"] == "invalid_scope"
    end

    for scope <- ["", "docs.search"] do
      body =
        build_conn()
        |> post("/oauth/token", %{
          "grant_type" => "client_credentials",
          "client_id" => to_string(client.id),
          "client_secret" => secret,
          "scope" => scope
        })
        |> json_response(200)

      assert body["scope"] == "docs.search"
      assert {:ok, _claims} = Guardian.verify_docs_search_token(body["access_token"])
    end
  end

  test "rate limiting is per docs.search client" do
    {client_a, secret_a} = docs_client!()
    {client_b, secret_b} = docs_client!()
    token_a = exchange_docs_token!(client_a.id, secret_a)
    token_b = exchange_docs_token!(client_b.id, secret_b)

    on_exit(fn ->
      RateLimiter.clear(:docs_search, to_string(client_a.id))
      RateLimiter.clear(:docs_search, to_string(client_b.id))
    end)

    assert RateLimiter.resolve_bucket(:docs_search) == {60, 60}
    Enum.each(1..59, fn _ -> RateLimiter.record(:docs_search, to_string(client_a.id)) end)

    sixtieth = token_a |> bearer_json_conn() |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
    assert [_ | _] = json_response(sixtieth, 200)["hits"]

    denied = token_a |> bearer_json_conn() |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
    assert json_response(denied, 429)["error"] == "rate_limited"

    allowed = token_b |> bearer_json_conn() |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
    assert [_ | _] = json_response(allowed, 200)["hits"]
  end

  test "rotating and revoking a docs.search client invalidate its secret and issued tokens" do
    {original, old_secret} = docs_client!()
    old_token = exchange_docs_token!(original.id, old_secret)
    assert {:ok, client, secret} = Credentials.rotate_docs_search_client(original, actor: system_actor())

    assert old_token
           |> bearer_json_conn()
           |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
           |> json_response(401)

    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "client_credentials",
             "client_id" => to_string(client.id),
             "client_secret" => old_secret
           })
           |> json_response(401)

    token = exchange_docs_token!(client.id, secret)

    assert {:ok, _revoked} = OAuthClient.revoke(client, %{}, actor: system_actor())

    assert token
           |> bearer_json_conn()
           |> post("/api/v1/docs/search", %{"query" => "quokkabeacon"})
           |> json_response(401)

    assert build_conn()
           |> post("/oauth/token", %{
             "grant_type" => "client_credentials",
             "client_id" => to_string(client.id),
             "client_secret" => secret
           })
           |> json_response(401)
  end

  defp docs_client! do
    operator = operator_user_fixture()

    {:ok, client, secret} =
      Credentials.create_client(operator.id,
        name: "Site assistant #{System.unique_integer([:positive])}",
        scopes: ["docs.search"],
        actor: system_actor()
      )

    {client, secret}
  end

  # The site assistant sends no scope (serviceradar-web ServiceToken).
  defp exchange_docs_token!(client_id, client_secret) do
    body =
      build_conn()
      |> post("/oauth/token", %{
        "grant_type" => "client_credentials",
        "client_id" => to_string(client_id),
        "client_secret" => client_secret
      })
      |> json_response(200)

    assert body["token_type"] == "Bearer"
    assert body["scope"] == "docs.search"
    assert is_integer(body["expires_in"])

    token = body["access_token"]
    assert {:ok, claims} = Guardian.verify_docs_search_token(token)
    assert claims["sub"] == "oauth_client:#{client_id}"
    token
  end

  defp bearer_json_conn(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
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
end
