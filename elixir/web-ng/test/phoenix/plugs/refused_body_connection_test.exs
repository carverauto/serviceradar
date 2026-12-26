defmodule ServiceRadarWebNGWeb.Plugs.RefusedBodyConnectionTest do
  @moduledoc """
  The endpoint, seen from the proxy in front of it.

  RFC 9112, section 9.6: a server that will not reuse an HTTP/1.1 connection
  sends `connection: close` and closes it after the response. A body that was
  not read to its end leaves the framing of the next request unknown, so such a
  response must close the connection. RFC 9113, section 8.2.2, forbids the
  header in HTTP/2, where every request has its own stream.
  """

  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNG.Test.HTTPWire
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

  # The endpoint's body plugs with the route's `:large_json_body` step, as a
  # caller that passed authentication reaches them.
  defmodule AfterAuthentication do
    @moduledoc false
    use Plug.Builder, init_mode: :runtime

    plug ServiceRadarWebNGWeb.RefusedRequestBody

    plug ServiceRadarWebNGWeb.Plugs.SafeParsers,
      parsers: [:urlencoded, :multipart, :json],
      pass: ["*/*"],
      json_decoder: Jason,
      body_reader: {ServiceRadarWebNGWeb.Api.RawBodyReader, :read_body, []},
      length: 67_108_864

    plug ServiceRadarWebNGWeb.Plugs.LargeJsonBody
    plug :accept

    def accept(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "accepted")
  end

  describe "over HTTP/1.1" do
    setup do
      %{endpoint: HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint), signed_in: HTTPWire.listen!(AfterAuthentication)}
    end

    test "a refused body closes the connection", %{endpoint: endpoint, signed_in: signed_in} do
      for {name, port, path, content_type, body, status} <- [
            {"JSON over the limit", endpoint, "/api/query", @json, json(@ordinary + 1), 400},
            {"malformed JSON", endpoint, "/api/query", @json, ~s({"value":), 400},
            {"multipart over the limit", endpoint, "/api/query", @multipart, @note <> :binary.copy("a", @ordinary), 400},
            {"multipart without a closing boundary", endpoint, "/api/query", @multipart, @note <> "example", 400},
            {"automation callback over its limit", endpoint, @callback_path, @json, json(@callback_limit + 1), 401},
            {"larger document over its limit", signed_in, "/api/v1/scans", @json, json(@definition + 1), 400},
            {"malformed larger document", signed_in, "/api/v1/scans", @json, ~s({"value":), 400}
          ] do
        assert_closes(port, path, content_type, body, status, name)
      end
    end

    test "an answer sent before the body is read closes the connection", %{endpoint: endpoint} do
      # Authentication refuses this caller before the route reads its document.
      assert_closes(endpoint, "/api/v1/scans", @json, json(64), 401, "unauthenticated scan")
    end

    test "a body read to its end leaves the connection open", %{endpoint: endpoint, signed_in: signed_in} do
      for {port, path, content_type, body, status} <- [
            {endpoint, "/api/v1/identity/resolve", @json, json(64), 401},
            {signed_in, "/api/v1/scans", @json, json(@ordinary + 1), 200},
            {signed_in, "/api/query", @multipart, @note <> "example\r\n--synthetic--\r\n", 200}
          ] do
        socket = HTTPWire.open_http1(port)

        for attempt <- [:first, :second] do
          {got, headers, _body} = HTTPWire.http1(socket, "POST", path, [{"content-type", content_type}], body)
          assert got == status, "#{path} #{attempt}"
          assert List.keyfind(headers, "connection", 0) == nil, "#{path} #{attempt}"
        end
      end
    end
  end

  test "an HTTP/2 connection stays open after every refusal" do
    conn = ServiceRadarWebNGWeb.Endpoint |> HTTPWire.listen!() |> HTTPWire.open_http2()

    requests = [
      {"/api/query", ~s({"value":), 400},
      {@callback_path, json(@callback_limit + 1), 401},
      {"/api/v1/scans", json(64), 401},
      {"/api/v1/identity/resolve", json(64), 401}
    ]

    Enum.reduce(requests, conn, fn {path, body, status}, conn ->
      {conn, {got, headers, _body}} = HTTPWire.http2(conn, "POST", path, [{"content-type", @json}], body)

      assert got == status, path
      assert List.keyfind(headers, "connection", 0) == nil, path
      conn
    end)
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

  defp assert_closes(port, path, content_type, body, status, name) do
    socket = HTTPWire.open_http1(port)
    {got, headers, _body} = HTTPWire.http1(socket, "POST", path, [{"content-type", content_type}], body)

    assert got == status, name
    assert List.keyfind(headers, "connection", 0) == {"connection", "close"}, name
    assert HTTPWire.await_close(socket) == :closed, name
  end

  # Bodies of exactly `size` bytes.
  defp body(@json, size), do: json(size)
  defp body(@form, size), do: "value=" <> :binary.copy("a", size - byte_size("value="))

  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})
end
