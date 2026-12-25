defmodule ServiceRadarWebNGWeb.Api.OpenApiV2ControllerTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias Mix.Tasks.Serviceradar.Openapi.Dump
  alias OpenApiSpex.Plug.SwaggerUI
  alias Redoc.Plug.RedocUI
  alias ServiceRadarWebNGWeb.Api.OpenApiV2Controller
  alias ServiceRadarWebNGWeb.AshJsonApiRouter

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

  test "SwaggerUI emits nonce on inline scripts and RedocUI external assets fit CSP" do
    nonce = "synthetic-test-nonce-123"

    swagger_opts =
      SwaggerUI.init(
        path: "/api/v2/open_api",
        default_model_expand_depth: 4,
        with_credentials: true,
        persist_authorization: true,
        csp_nonce_assign_key: %{script: :csp_nonce}
      )

    swagger_conn =
      :get
      |> conn("/api/v2/swaggerui")
      |> Plug.Conn.assign(:csp_nonce, nonce)
      |> SwaggerUI.call(swagger_opts)

    assert swagger_conn.status == 200

    inline_scripts =
      ~r/<script\b([^>]*)>/i
      |> Regex.scan(swagger_conn.resp_body, capture: :all_but_first)
      |> Enum.map(&hd/1)
      |> Enum.reject(&Regex.match?(~r/\bsrc=/i, &1))

    assert inline_scripts != []

    for attrs <- inline_scripts do
      assert attrs =~ ~s(nonce="#{nonce}"), "inline <script #{attrs}> missing CSP nonce"
    end

    # Ensure every external script src in SwaggerUI and RedocUI is allowed by
    # the API docs CSP (no blocked CDN hosts or un-nonced inline scripts).
    redoc_opts = RedocUI.init(spec_url: "/api/v2/open_api")

    redoc_conn =
      :get
      |> conn("/api/v2/redoc")
      |> RedocUI.call(redoc_opts)

    assert redoc_conn.status == 200

    redoc_inline_scripts =
      ~r/<script\b([^>]*)>/i
      |> Regex.scan(redoc_conn.resp_body, capture: :all_but_first)
      |> Enum.map(&hd/1)
      |> Enum.reject(&Regex.match?(~r/\bsrc=/i, &1))

    assert redoc_inline_scripts == [],
           "RedocUI emitted inline script(s) without CSP nonce support: #{inspect(redoc_inline_scripts)}"

    allowed_hosts = ["cdnjs.cloudflare.com", "cdn.jsdelivr.net"]

    for {name, html} <- [{"SwaggerUI", swagger_conn.resp_body}, {"RedocUI", redoc_conn.resp_body}] do
      for [src] <- Regex.scan(~r/<script\b[^>]*\bsrc="([^"]+)"/i, html, capture: :all_but_first) do
        host = URI.parse(src).host
        assert is_nil(host) or host in allowed_hosts, "#{name} script src #{src} host #{host} not in CSP"
      end
    end
  end
end
