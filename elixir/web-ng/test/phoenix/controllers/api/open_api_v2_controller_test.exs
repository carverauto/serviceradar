defmodule ServiceRadarWebNGWeb.Api.OpenApiV2ControllerTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias Mix.Tasks.Serviceradar.Openapi.Dump
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.OpenApiV2Controller
  alias ServiceRadarWebNGWeb.AshJsonApiRouter
  alias ServiceRadarWebNGWeb.Auth.ConfigCache

  @moduletag :db_free

  @committed_openapi_path Path.expand("../../../../priv/static/openapi.json", __DIR__)

  test "AshJsonApiRouter mounts the Notifications domain" do
    assert ServiceRadar.Notifications in AshJsonApiRouter.domains()
  end

  test "show/2 generates OpenAPI document containing Notifications routes" do
    conn =
      :get
      |> conn("/api/v2/open_api")
      |> OpenApiV2Controller.show(%{})

    assert conn.status == 200
    doc = Jason.decode!(conn.resp_body)
    assert doc["openapi"] =~ "3.0"
    assert Map.has_key?(doc["paths"], "/api/v2/notification-channels")
    assert Map.has_key?(doc["paths"], "/api/v2/notification-routes")
  end

  test "show/2 includes all /api/v2/declarative-checks endpoints and request/response schemas" do
    conn =
      :get
      |> conn("/api/v2/open_api")
      |> OpenApiV2Controller.show(%{})

    assert conn.status == 200
    doc = Jason.decode!(conn.resp_body)
    paths = doc["paths"]
    schemas = get_in(doc, ["components", "schemas"])

    assert doc["security"] == []
    assert Enum.any?(doc["tags"], &(&1["name"] == "declarative_checks"))

    assert get_in(paths, ["/api/v2/declarative-checks", "get", "operationId"]) ==
             "listDeclarativeChecks"

    assert get_in(paths, ["/api/v2/declarative-checks", "post", "operationId"]) ==
             "createDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/{slug}", "get", "operationId"]) ==
             "getDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/{slug}", "put", "operationId"]) ==
             "updateDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/{slug}", "delete", "operationId"]) ==
             "deleteDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/{slug}/export", "get", "operationId"]) ==
             "exportDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/import", "post", "operationId"]) ==
             "importDeclarativeCheck"

    assert get_in(paths, ["/api/v2/declarative-checks/test-run", "post", "operationId"]) ==
             "testRunDeclarativeCheckInline"

    assert get_in(paths, ["/api/v2/declarative-checks/{slug}/test-run", "post", "operationId"]) ==
             "testRunDeclarativeCheckBySlug"

    for schema_name <- [
          "DeclarativeCheckCanonicalDocument",
          "DeclarativeCheckDetail",
          "DeclarativeCheckCreateRequest",
          "DeclarativeCheckUpdateRequest",
          "DeclarativeCheckListResponse",
          "DeclarativeCheckResponse",
          "DeclarativeCheckImportRequest",
          "DeclarativeCheckImportResult",
          "DeclarativeCheckImportResponse",
          "DeclarativeCheckInlineTestRunRequest",
          "DeclarativeCheckSavedTestRunRequest",
          "DeclarativeCheckNodeTrace",
          "DeclarativeCheckTestRunResult",
          "DeclarativeCheckTestRunResponse",
          "DeclarativeCheckValidationErrorResponse",
          "DeclarativeCheckErrorResponse"
        ] do
      assert is_map(schemas[schema_name]), "expected schema #{schema_name} in components.schemas"
    end
  end

  test "committed priv/static/openapi.json matches AshJsonApiRouter.spec/0 with zero drift" do
    assert {:ok, expected} =
             AshJsonApiRouter.spec()
             |> Jason.encode!()
             |> Dump.decode_document()

    assert {:ok, decoded} =
             @committed_openapi_path
             |> File.read!()
             |> Dump.decode_document()

    assert decoded === expected

    for rel_path <- [
          "/declarative-checks",
          "/declarative-checks/{slug}",
          "/declarative-checks/{slug}/export",
          "/declarative-checks/import",
          "/declarative-checks/test-run",
          "/declarative-checks/{slug}/test-run",
          "/catalog/packs",
          "/catalog/packs/{slug}",
          "/catalog/packs/{slug}/export",
          "/catalog/packs/{slug}/install",
          "/catalog/packs/import",
          "/catalog/packs/export",
          "/catalog/repositories",
          "/catalog/repositories/{id}",
          "/catalog/repositories/{id}/sync",
          "/catalog/repositories/{id}/gitops/push",
          "/catalog/repositories/{id}/gitops/pull"
        ] do
      assert Map.has_key?(decoded["paths"], rel_path),
             "expected #{rel_path} in priv/static/openapi.json"
    end
  end

  test "OpenAPI drift decoding rejects duplicate keys while ignoring key order" do
    canonical =
      ~s({"openapi":"3.0.3","paths":{"/declarative-checks":{"get":{"operationId":"list"}}}})

    reordered =
      ~s({"paths":{"/declarative-checks":{"get":{"operationId":"list"}}},"openapi":"3.0.3"})

    duplicate_path =
      ~s({"openapi":"3.0.3","paths":{"/declarative-checks":{"get":{"operationId":"list"}},"/declarative-checks":{}}})

    duplicate_in_array = ~s({"openapi":"3.0.3","tags":[{"name":"a","name":"b"}]})

    assert {:ok, canonical_doc} = Dump.decode_document(canonical)
    assert {:ok, ^canonical_doc} = Dump.decode_document(reordered)
    assert {:error, _reason} = Dump.decode_document(duplicate_path)
    assert {:error, _reason} = Dump.decode_document(duplicate_in_array)
  end

  test "show/2 includes all /api/v2/catalog endpoints and schemas" do
    conn =
      :get
      |> conn("/api/v2/open_api")
      |> OpenApiV2Controller.show(%{})

    assert conn.status == 200
    doc = Jason.decode!(conn.resp_body)
    paths = doc["paths"]
    schemas = get_in(doc, ["components", "schemas"])

    assert Enum.any?(doc["tags"], &(&1["name"] == "solution_packs_catalog"))
    assert get_in(paths, ["/api/v2/catalog/packs", "get", "operationId"]) == "listSolutionPacks"
    assert get_in(paths, ["/api/v2/catalog/packs/{slug}", "get", "operationId"]) == "getSolutionPack"
    assert get_in(paths, ["/api/v2/catalog/packs/{slug}/export", "get", "operationId"]) == "exportSolutionPack"
    assert get_in(paths, ["/api/v2/catalog/packs/{slug}/install", "post", "operationId"]) == "installSolutionPack"
    assert get_in(paths, ["/api/v2/catalog/packs/import", "post", "operationId"]) == "importSolutionPack"
    assert get_in(paths, ["/api/v2/catalog/repositories", "get", "operationId"]) == "listCatalogRepositories"
    assert get_in(paths, ["/api/v2/catalog/repositories", "post", "operationId"]) == "createCatalogRepository"

    assert get_in(paths, ["/api/v2/catalog/repositories/{id}/gitops/push", "post", "operationId"]) ==
             "pushSolutionPackToGitOps"

    assert get_in(paths, ["/api/v2/catalog/repositories/{id}/gitops/pull", "post", "operationId"]) ==
             "pullSolutionPackFromGitOps"

    for schema_name <- [
          "SolutionPackSummary",
          "SolutionPackListResponse",
          "SolutionPackInstallRequest",
          "CatalogRepository",
          "CatalogGitOpsPushRequest",
          "CatalogGitOpsPullRequest"
        ] do
      assert is_map(schemas[schema_name]), "expected schema #{schema_name} in components.schemas"
    end
  end

  describe "interactive docs UIs served through the router" do
    setup do
      {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
      previous_loader = Application.get_env(:serviceradar_web_ng, :auth_settings_loader)

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        {:error, :not_configured}
      end)

      on_exit(fn ->
        if previous_loader do
          Application.put_env(:serviceradar_web_ng, :auth_settings_loader, previous_loader)
        else
          Application.delete_env(:serviceradar_web_ng, :auth_settings_loader)
        end
      end)

      case Process.whereis(ServiceRadar.PubSub) do
        nil -> start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
        _pid -> :ok
      end

      case Process.whereis(ConfigCache) do
        nil -> start_supervised!(ConfigCache)
        _pid -> :ok
      end

      :ok
    end

    test "SwaggerUI inline scripts carry the per-request nonce from the emitted CSP and nonces rotate" do
      first = get_docs_ui("/api/v2/swaggerui")
      second = get_docs_ui("/api/v2/swaggerui")

      assert first.status == 200
      assert second.status == 200

      script_src = script_src_sources(first)
      refute "'unsafe-inline'" in script_src

      nonce = header_nonce!(script_src)
      assert nonce != header_nonce!(script_src_sources(second))

      inline = inline_script_attrs(first.resp_body)
      assert inline != []

      for attrs <- inline do
        assert attrs =~ ~s(nonce="#{nonce}"), "inline <script#{attrs}> lacks the CSP nonce"
      end

      assert_external_scripts_allowed(first.resp_body, script_src)
    end

    test "ReDoc renders no inline scripts and loads only script hosts the emitted CSP allows" do
      conn = get_docs_ui("/api/v2/redoc")

      assert conn.status == 200
      assert inline_script_attrs(conn.resp_body) == []
      assert_external_scripts_allowed(conn.resp_body, script_src_sources(conn))
    end
  end

  defp get_docs_ui(path) do
    scope =
      Scope.for_user(
        %{
          id: "00000000-0000-4000-8000-000000000001",
          email: "viewer@example.com",
          role: :viewer,
          role_profile_id: nil
        },
        permissions: MapSet.new()
      )

    Phoenix.ConnTest.build_conn()
    |> Plug.Conn.assign(:current_scope, scope)
    |> Plug.Conn.put_req_header("accept", "text/html")
    |> Phoenix.ConnTest.dispatch(ServiceRadarWebNGWeb.Endpoint, :get, path)
  end

  defp script_src_sources(conn) do
    policies =
      Plug.Conn.get_resp_header(conn, "content-security-policy") ++
        Plug.Conn.get_resp_header(conn, "content-security-policy-report-only")

    ["script-src" | sources] =
      policies
      |> Enum.flat_map(&String.split(&1, ";"))
      |> Enum.map(&String.split(String.trim(&1)))
      |> Enum.find(&match?(["script-src" | _], &1))

    sources
  end

  defp header_nonce!(sources) do
    assert [nonce] =
             for(source <- sources, [_, n] <- [Regex.run(~r/^'nonce-(.+)'$/, source)], do: n)

    nonce
  end

  defp inline_script_attrs(html) do
    ~r/<script\b([^>]*)>/i
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.map(&hd/1)
    |> Enum.reject(&Regex.match?(~r/\bsrc=/i, &1))
  end

  defp assert_external_scripts_allowed(html, sources) do
    for [src] <- Regex.scan(~r/<script\b[^>]*\bsrc="([^"]+)"/i, html, capture: :all_but_first) do
      uri = URI.parse(src)

      allowed? =
        if uri.host,
          do: "#{uri.scheme}://#{uri.host}" in sources or "#{uri.scheme}:" in sources,
          else: "'self'" in sources

      assert allowed?, "script src #{src} is not permitted by script-src #{Enum.join(sources, " ")}"
    end
  end
end
