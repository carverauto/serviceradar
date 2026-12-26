defmodule ServiceRadarWebNGWeb.Plugs.SafeParsersBodyCapTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  @envelope 67_108_864
  @ordinary_multipart 8_388_608
  @ordinary 1_048_576
  @form "application/x-www-form-urlencoded"

  @larger_json_routes [
    {"POST", "/api/v2/declarative-checks", 4_194_304},
    {"POST", "/api/v2/declarative-checks/import", 4_194_304},
    {"POST", "/api/v2/declarative-checks/test-run", 4_194_304},
    {"PUT", "/api/v2/declarative-checks/example-check", 4_194_304},
    {"POST", "/api/admin/plugin-packages", 4_194_304},
    {"POST", "/api/admin/plugin-assignments", 4_194_304},
    {"PATCH", "/api/admin/plugin-assignments/example", 4_194_304},
    {"POST", "/api/northbound/action-callbacks/example-job", 4_194_304},
    {"POST", "/api/admin/devices/import", 8_388_608},
    {"PATCH", "/api/devices/metadata/batch", 8_388_608},
    {"POST", "/api/v1/validation-runs", 8_388_608}
  ]

  @solution_pack_paths [
    "/api/v2/catalog/packs/import",
    "/api/v2/catalog/packs/export",
    "/api/v2/catalog/repositories/example/gitops/push"
  ]

  test "an ordinary JSON or form body stops at the small cap on every path" do
    for path <- ["/no/such/route", "/api/query", "/%61pi/query", "/api/v1/dashboard-packages"],
        content_type <- ["application/json", "application/vnd.api+json", @form] do
      assert_parsed(request("POST", path, content_type, body(content_type, @ordinary)))
      assert_refused(request("POST", path, content_type, body(content_type, @ordinary + 1)))
    end
  end

  test "routes that take a larger JSON document accept it up to their own cap" do
    for {method, path, limit} <- @larger_json_routes do
      assert %{} = Phoenix.Router.route_info(Router, method, path, "localhost")

      assert_parsed(request(method, path, "application/json", body("application/json", limit)))
      assert_refused(request(method, path, "application/json", body("application/json", limit + 1)))
      assert_refused(request(method, path, @form, body(@form, @ordinary + 1)))
    end
  end

  test "solution pack routes accept the largest archive in base64 and refuse a larger body" do
    archive = Base.encode64(:binary.copy(<<0>>, PackArchive.max_compressed_bytes()))
    document = Jason.encode!(%{"archive_base64" => archive, "dry_run" => true})
    oversized = body("application/json", byte_size(document) + @ordinary)

    for path <- @solution_pack_paths do
      assert %{} = Phoenix.Router.route_info(Router, "POST", path, "localhost")

      conn = request("POST", path, "application/json", document)
      refute conn.halted
      assert conn.body_params["archive_base64"] == archive

      assert_refused(request("POST", path, "application/json", oversized))
    end
  end

  test "an encoded spelling of a path gets the cap of the route it reaches" do
    json = "application/json"
    path = "/api/v2/declarative-checks/%69mport"
    assert_parsed(request("POST", path, json, body(json, @ordinary + 1)))
    assert_refused(request("POST", path, json, body(json, 4_194_305)))

    note = :binary.copy("a", @ordinary_multipart)

    multipart =
      "--synthetic\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n" <> note <> "\r\n--synthetic--\r\n"

    conn = request("POST", "/%61dmin/plugins/new", "multipart/form-data; boundary=synthetic", multipart)
    refute conn.halted
    assert conn.body_params["note"] == note
  end

  test "the content type that selects the parser also selects the cap" do
    for path <- ["/api/query", "/api/v1/dashboard-packages"] do
      conn = conn("POST", path, body("application/json", @ordinary + 1))

      headers = [
        {"content-type", "application/json"},
        {"content-type", "multipart/form-data; boundary=synthetic"}
      ]

      assert_refused(SafeParsers.call(%{conn | req_headers: headers}, parser_opts()))
    end
  end

  defp assert_parsed(conn) do
    refute conn.halted
    assert %{"value" => _value} = conn.body_params
  end

  defp assert_refused(conn) do
    assert conn.halted
    assert conn.status == 400
    assert Jason.decode!(conn.resp_body) == %{"error" => "malformed_request"}
  end

  defp request(method, path, content_type, body) do
    method
    |> conn(path, body)
    |> put_req_header("content-type", content_type)
    |> SafeParsers.call(parser_opts())
  end

  # A body of exactly `size` bytes.
  defp body(@form, size), do: pad("value=", "", size)
  defp body(_json, size), do: pad(~s({"value":"), ~s("}), size)

  defp pad(prefix, suffix, size) do
    prefix <> :binary.copy("a", size - byte_size(prefix) - byte_size(suffix)) <> suffix
  end

  defp parser_opts do
    SafeParsers.init(
      parsers: [:urlencoded, :multipart, :json],
      pass: ["*/*"],
      json_decoder: Jason,
      length: @envelope,
      file_length: @envelope
    )
  end
end
