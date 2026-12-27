defmodule ServiceRadarWebNGWeb.Plugs.RefusedBodyConnectionTest do
  @moduledoc """
  The endpoint, seen from the proxy in front of it, for the requests that need
  no database. The cases behind authentication and the upload and CSP routes
  are in the database lane, next to their controllers.

  RFC 9112, section 9.6: a server that will not reuse an HTTP/1.1 connection
  sends `connection: close` and closes it after the response. A body that was
  not read to its end leaves the framing of the next request unknown, so such a
  response must close the connection, and a body read to its end must not.
  RFC 9113, section 8.2.2, forbids the header in HTTP/2, where every request has
  its own stream.
  """

  use ExUnit.Case, async: false

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Test.HTTPWire

  @moduletag :db_free

  @ordinary 1_048_576
  @small 65_536
  @callback_limit 4_096

  @json "application/json"
  @form "application/x-www-form-urlencoded"
  @multipart "multipart/form-data; boundary=synthetic"
  @note ~s(--synthetic\r\nContent-Disposition: form-data; name="value"\r\n\r\n)

  @callback_path "/api/v1/automation/callback-grants/example/actions/remote_access.ssh_ca.bundle.read"

  # The routes whose limit is smaller than the ordinary one, spelled the way the
  # router decodes them, with the answer to a refusal and the answer of the route
  # to a body at the limit. A route that raises on that body (the CSRF check)
  # ends its connection itself. The automation callback denies the invented
  # grant id with the body the parser refuses with; only the route's rate limit
  # headers tell them apart.
  @malformed {400, "malformed_request"}
  @forbidden {{403, "Forbidden"}, :ended_by_raise}
  @small_limit_routes [
    {"/%6Fauth/token", @form, @small, @malformed, {{400, "invalid_request"}, :open}},
    {"/auth/sign%2Din", @form, @small, @malformed, @forbidden},
    {"/auth/local/%73ign-in", @form, @small, @malformed, @forbidden},
    {"/topology/%71uery", @json, @small, @malformed, @forbidden},
    {@callback_path <> "/", @json, @callback_limit, {401, "callback_denied"},
     {{401, "callback_denied", :rate_limited}, :open}}
  ]

  setup_all do
    if Process.whereis(RateLimiter) == nil, do: start_supervised!(RateLimiter)
    :ok
  end

  setup do
    :ets.delete_all_objects(RateLimiter.__table__())
    on_exit(fn -> :ets.delete_all_objects(RateLimiter.__table__()) end)
    %{port: HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint)}
  end

  test "a refused body closes an HTTP/1.1 connection", %{port: port} do
    for {name, path, content_type, body, expected} <- refused() do
      socket = HTTPWire.open_http1(port)
      {status, headers, response} = HTTPWire.http1(socket, "POST", path, [{"content-type", content_type}], body)

      assert answer(status, headers, response) == expected, name
      assert List.keyfind(headers, "connection", 0) == {"connection", "close"}, name
      assert HTTPWire.await_close(socket) == :closed, name
    end
  end

  test "a body read to its end leaves an HTTP/1.1 connection open for the next request", %{port: port} do
    socket = HTTPWire.open_http1(port)

    for attempt <- [:first, :second] do
      {status, headers, response} =
        HTTPWire.http1(socket, "POST", "/api/v1/identity/resolve", [{"content-type", @json}], json(64))

      assert answer(status, headers, response) == {401, "unauthorized"}, "#{attempt}"
      assert List.keyfind(headers, "connection", 0) == nil, "#{attempt}"
    end
  end

  # RFC 9112, section 7.1: a chunked body announces no length and ends with an
  # empty chunk.
  test "a refused chunked body closes an HTTP/1.1 connection", %{port: port} do
    socket = HTTPWire.open_http1(port)
    chunks = [json(@small + 1)]

    {status, headers, response} =
      HTTPWire.http1_chunked(socket, "POST", "/topology/query", [{"content-type", @json}], chunks)

    assert answer(status, headers, response) == @malformed
    assert List.keyfind(headers, "connection", 0) == {"connection", "close"}
    assert HTTPWire.await_close(socket) == :closed
  end

  test "a chunked body read to its end leaves an HTTP/1.1 connection open for the next request", %{port: port} do
    socket = HTTPWire.open_http1(port)
    chunks = [~s({"value":), ~s("example"})]

    for attempt <- ["first", "second"] do
      {status, headers, response} =
        HTTPWire.http1_chunked(socket, "POST", "/api/v1/identity/resolve", [{"content-type", @json}], chunks)

      assert answer(status, headers, response) == {401, "unauthorized"}, attempt
      assert List.keyfind(headers, "connection", 0) == nil, attempt
    end
  end

  test "a small-limit route hands a body at its limit to the route", %{port: port} do
    for {path, content_type, limit, _refusal, {expected, connection}} <- @small_limit_routes do
      socket = HTTPWire.open_http1(port)
      request = [{"content-type", content_type}]
      {status, headers, response} = HTTPWire.http1(socket, "POST", path, request, body(content_type, limit))

      assert answer(status, headers, response) == expected, path
      assert List.keyfind(headers, "connection", 0) == nil, path

      if connection == :open do
        {status, headers, response} = HTTPWire.http1(socket, "POST", path, request, body(content_type, limit))
        assert answer(status, headers, response) == expected, path
        assert List.keyfind(headers, "connection", 0) == nil, path
      else
        assert HTTPWire.await_close(socket) == :closed, path
      end
    end
  end

  test "an HTTP/2 connection serves every request after a refusal", %{port: port} do
    at_limit =
      Enum.map(@small_limit_routes, fn {path, content_type, limit, _refusal, {expected, _connection}} ->
        {"at the limit of #{path}", path, content_type, body(content_type, limit), expected}
      end)

    accepted = [{"read to its end", "/api/v1/identity/resolve", @json, json(64), {401, "unauthorized"}} | at_limit]

    Enum.reduce(refused() ++ accepted, HTTPWire.open_http2(port), fn {name, path, content_type, body, expected}, conn ->
      request = [{"content-type", content_type}, {"content-length", Integer.to_string(byte_size(body))}]
      {conn, {status, headers, response}} = HTTPWire.http2(conn, "POST", path, request, body)

      assert answer(status, headers, response) == expected, name
      assert List.keyfind(headers, "connection", 0) == nil, name
      conn
    end)
  end

  defp refused do
    [
      {"JSON over the limit", "/api/query", @json, json(@ordinary + 1), @malformed},
      {"malformed JSON", "/api/query", @json, ~s({"value":), @malformed},
      {"multipart over the limit", "/api/query", @multipart, @note <> :binary.copy("a", @ordinary), @malformed},
      {"multipart without a closing boundary", "/api/query", @multipart, @note <> "example", @malformed},
      {"unsupported media type", "/api/notifications/callbacks/example", "text/plain", "example", @malformed},
      {"automation callback over its limit", @callback_path, @json, json(@callback_limit + 1), {401, "callback_denied"}},
      {"scan refused before its document is read", "/api/v1/scans", @json, json(64), {401, "unauthorized"}}
    ] ++
      Enum.map(@small_limit_routes, fn {path, content_type, limit, refusal, _at_limit} ->
        {"over the limit of #{path}", path, content_type, body(content_type, limit + 1), refusal}
      end)
  end

  defp answer(status, headers, body) do
    answer =
      case Jason.decode(body) do
        {:ok, %{"error" => error}} -> {status, error}
        _not_json -> {status, body}
      end

    if List.keymember?(headers, "x-ratelimit-limit", 0), do: Tuple.insert_at(answer, 2, :rate_limited), else: answer
  end

  # Bodies of exactly `size` bytes.
  defp body(@json, size), do: json(size)
  defp body(@form, size), do: "value=" <> :binary.copy("a", size - byte_size("value="))

  defp json(size), do: ~s({"value":") <> :binary.copy("a", size - byte_size(~s({"value":""}))) <> ~s("})
end
