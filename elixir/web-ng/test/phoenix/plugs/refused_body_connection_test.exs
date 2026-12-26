defmodule ServiceRadarWebNGWeb.Plugs.RefusedBodyConnectionTest do
  @moduledoc """
  RFC 9112, section 9.6: a server that will not reuse the connection sends
  `connection: close`. RFC 9113, section 8.2.2, forbids that header in HTTP/2.
  """

  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNGWeb.Plugs.LargeJsonBody
  alias ServiceRadarWebNGWeb.Plugs.SafeParsers

  @moduletag :db_free

  @ordinary 1_048_576
  @definition 4_194_304
  @small 65_536
  @callback_limit 4_096

  @json "application/json"
  @form "application/x-www-form-urlencoded"
  @multipart "multipart/form-data; boundary=synthetic"
  @note ~s(--synthetic\r\nContent-Disposition: form-data; name="value"\r\n\r\n)

  @callback_path "/api/v1/automation/callback-grants/example/actions/remote_access.ssh_ca.bundle.read"

  test "a refused body ends an HTTP/1.1 connection and leaves an HTTP/2 connection open" do
    refused = [
      {"JSON over the limit", "/api/query", @json, json(@ordinary + 1), 400},
      {"malformed JSON", "/api/query", @json, ~s({"value":), 400},
      {"multipart over the limit", "/api/query", @multipart, @note <> :binary.copy("a", @ordinary), 400},
      {"multipart without a closing boundary", "/api/query", @multipart, @note <> "example", 400},
      {"malformed JSON for an automation callback", @callback_path, @json, ~s({"value":), 401}
    ]

    for {name, path, content_type, body, status} <- refused do
      http_1 = path |> request(content_type, body) |> before_routing()
      assert {http_1.halted, http_1.status} == {true, status}, name
      assert get_resp_header(http_1, "connection") == ["close"], name

      http_2 = path |> request(content_type, body) |> put_http_protocol(:"HTTP/2") |> before_routing()
      assert {http_2.halted, http_2.status} == {true, status}, name
      assert get_resp_header(http_2, "connection") == [], name
    end
  end

  test "a larger document that is refused after authentication follows the same rule" do
    for body <- [json(@definition + 1), ~s({"value":)] do
      http_1 = "/api/v1/scans" |> request(@json, body) |> before_routing()
      refute http_1.halted
      http_1 = after_authentication(http_1)
      assert http_1.status == 400
      assert get_resp_header(http_1, "connection") == ["close"]

      http_2 =
        "/api/v1/scans"
        |> request(@json, body)
        |> put_http_protocol(:"HTTP/2")
        |> before_routing()
        |> after_authentication()

      assert http_2.status == 400
      assert get_resp_header(http_2, "connection") == []
    end
  end

  test "an accepted body leaves the connection open" do
    for {path, content_type, body} <- [
          {"/api/query", @json, json(@ordinary)},
          {"/api/query", @multipart, @note <> "example\r\n--synthetic--\r\n"},
          {"/api/v1/scans", @json, json(@ordinary + 1)}
        ] do
      conn = path |> request(content_type, body) |> before_routing() |> after_authentication()

      refute conn.halted
      assert %{"value" => _value} = conn.body_params
      assert get_resp_header(conn, "connection") == []
    end
  end

  test "an encoded path has the body limit of the route it reaches" do
    for {path, content_type, limit} <- [
          {"/%6Fauth/token", @form, @small},
          {"/auth/sign%2Din", @form, @small},
          {"/auth/local/%73ign-in", @form, @small},
          {"/topology/%71uery", @json, @small}
        ] do
      accepted = path |> request(content_type, body(content_type, limit)) |> before_routing()
      refute accepted.halted, path
      assert %{"value" => _value} = accepted.body_params

      refused = path |> request(content_type, body(content_type, limit + 1)) |> before_routing()
      assert {refused.halted, refused.status} == {true, 400}, path
    end
  end

  test "a trailing slash keeps the automation callback limit and its denial" do
    path = @callback_path <> "/"

    accepted = path |> request(@json, json(@callback_limit)) |> before_routing()
    refute accepted.halted
    assert %{"value" => _value} = accepted.body_params

    refused = path |> request(@json, json(@callback_limit + 1)) |> before_routing()
    assert refused.halted
    assert refused.status == 401
    assert Jason.decode!(refused.resp_body) == %{"error" => "callback_denied"}
  end

  defp request(path, content_type, body) do
    "POST" |> conn(path, body) |> put_req_header("content-type", content_type)
  end

  defp before_routing(conn) do
    opts =
      SafeParsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Jason,
        length: 67_108_864
      )

    SafeParsers.call(conn, opts)
  end

  defp after_authentication(conn), do: LargeJsonBody.call(conn, LargeJsonBody.init([]))

  # Bodies of exactly `size` bytes.
  defp body(@json, size), do: json(size)
  defp body(@form, size), do: "value=" <> :binary.copy("a", size - byte_size("value="))

  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})
end
