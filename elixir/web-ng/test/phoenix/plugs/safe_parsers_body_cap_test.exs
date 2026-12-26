defmodule ServiceRadarWebNGWeb.Plugs.SafeParsersBodyCapTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.Api.RawBodyReader
  alias ServiceRadarWebNGWeb.Endpoint
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @moduletag :db_free

  @envelope 67_108_864
  @ordinary 1_048_576
  @form "application/x-www-form-urlencoded"

  @northbound_path "/api/northbound/action-callbacks/example-job"
  @northbound 4_194_304

  # JSON documents of these sizes are read after authentication. See
  # `LargeJsonBodyTest`.
  @larger_json_routes [
    {"POST", "/api/v2/catalog/packs/import"},
    {"POST", "/api/v2/catalog/packs/export"},
    {"POST", "/api/v2/catalog/repositories/example/gitops/push"},
    {"POST", "/api/admin/devices/import"},
    {"PATCH", "/api/devices/metadata/batch"},
    {"POST", "/api/v1/validation-runs"},
    {"POST", "/api/v1/scans"},
    {"POST", "/api/v2/declarative-checks/import"},
    {"POST", "/api/admin/plugin-packages"},
    {"POST", "/api/admin/plugin-assignments"}
  ]

  # Another method, or one more or one fewer segment, than a larger route has.
  @near_larger_json_routes [
    {"PUT", "/api/v2/catalog/packs/import"},
    {"POST", "/api/v2/catalog/packs/import/extra"},
    {"PATCH", "/api/v2/catalog/repositories/example/gitops/push"},
    {"POST", "/api/v2/catalog/repositories/example/gitops/push/extra"},
    {"PUT", "/api/admin/devices/import"},
    {"POST", "/api/admin/devices/import/extra"},
    {"POST", "/api/devices/metadata/batch"},
    {"PATCH", "/api/devices/metadata/batch/extra"},
    {"PUT", "/api/v1/validation-runs"},
    {"POST", "/api/v1/validation-runs/example"},
    {"PUT", "/api/v1/scans"},
    {"POST", "/api/v1/scans/example"},
    {"PUT", "/api/v2/declarative-checks"},
    {"POST", "/api/v2/declarative-checks/example-check"},
    {"PATCH", "/api/v2/declarative-checks/example-check"},
    {"POST", "/api/v2/declarative-checks/example-check/test-run/extra"},
    {"PUT", "/api/admin/plugin-packages"},
    {"POST", "/api/admin/plugin-packages/example"},
    {"PATCH", "/api/admin/plugin-assignments"},
    {"POST", "/api/admin/plugin-assignments/example"},
    {"PUT", @northbound_path},
    {"POST", @northbound_path <> "/extra"}
  ]

  test "an ordinary JSON or form body stops at the small cap on every path" do
    for path <- ["/no/such/route", "/api/query", "/%61pi/query", "/api/v1/dashboard-packages"],
        content_type <- ["application/json", "application/vnd.api+json", @form] do
      assert_parsed(request("POST", path, content_type, body(content_type, @ordinary)))
      assert_refused(request("POST", path, content_type, body(content_type, @ordinary + 1)))
    end
  end

  test "the endpoint refuses a JSON body over the small cap before routing" do
    json = "application/json"

    "POST"
    |> conn("/no/such/route", body(json, @ordinary + 1))
    |> put_req_header("content-type", json)
    |> Endpoint.call(Endpoint.init([]))
    |> assert_refused()
  end

  test "a request that only resembles a larger JSON route gets the small cap" do
    json = "application/json"

    for {method, path} <- @near_larger_json_routes do
      assert_parsed(request(method, path, json, body(json, @ordinary)))
      assert_refused(request(method, path, json, body(json, @ordinary + 1)))
    end
  end

  test "a form sent to a larger JSON route gets the small cap" do
    for {method, path} <- [{"POST", @northbound_path} | @larger_json_routes] do
      assert_parsed(request(method, path, @form, body(@form, @ordinary)))
      assert_refused(request(method, path, @form, body(@form, @ordinary + 1)))
    end
  end

  test "a northbound action result is parsed up to its own cap" do
    json = "application/json"

    for path <- [@northbound_path, "/api/northbound/%61ction-callbacks/example-job"] do
      signed = body(json, @northbound)
      parsed = request("POST", path, json, signed)
      assert_parsed(parsed)
      assert RawBodyReader.raw_body(parsed) == signed
      assert_refused(request("POST", path, json, body(json, @northbound + 1)))
    end
  end

  # It is decoded before its sender is known, so it does not get the decoding
  # memory of the routes in `LargeJsonBodyTest`.
  test "a northbound action result of many small values is refused below its byte cap" do
    value = ~s({"name":"example-check","port":443,"interval":60,"enabled":true,"labels":{"site":"example"}})
    values = List.duplicate(value, div(@northbound, byte_size(value) + 1) - 1)
    body = ~s({"value":[) <> Enum.join(values, ",") <> "]}"
    assert byte_size(body) <= @northbound

    assert_refused(request("POST", @northbound_path, "application/json", body))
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
      body_reader: {RawBodyReader, :read_body, []},
      length: @envelope,
      file_length: @envelope
    )
  end
end
