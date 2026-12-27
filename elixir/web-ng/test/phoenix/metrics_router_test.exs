defmodule ServiceRadarWebNGWeb.MetricsRouterTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias ServiceRadarWebNG.Test.HTTPWire
  alias ServiceRadarWebNGWeb.MetricsRouter

  @moduletag :db_free

  test "GET /metrics on internal listener succeeds without requiring auth" do
    reporter = ServiceRadarWebNGWeb.Telemetry.prometheus_reporter()

    if !Process.whereis(reporter) do
      start_supervised!({TelemetryMetricsPrometheus.Core, metrics: [], name: reporter, start_async: false})
    end

    conn =
      :get
      |> conn("/metrics")
      |> MetricsRouter.call(MetricsRouter.init([]))

    assert conn.status == 200
    assert conn |> get_resp_header("content-type") |> List.first() =~ "version=0.0.4"
    assert is_binary(conn.resp_body)
  end

  test "unrecognized routes return 404" do
    conn =
      :get
      |> conn("/unknown")
      |> MetricsRouter.call(MetricsRouter.init([]))

    assert conn.status == 404
    assert conn.resp_body == "not found"
  end

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response.
  test "an answer to an unread body closes an HTTP/1.1 connection, and one without a body does not" do
    port = HTTPWire.listen!(MetricsRouter)
    socket = HTTPWire.open_http1(port)

    for attempt <- ["first", "second"] do
      {status, headers, body} = HTTPWire.http1(socket, "GET", "/unknown", [], "")
      assert {status, body} == {404, "not found"}, attempt
      assert List.keyfind(headers, "connection", 0) == nil, attempt
    end

    {status, headers, body} = HTTPWire.http1(socket, "POST", "/unknown", [{"content-type", "text/plain"}], "example")
    assert {status, body} == {404, "not found"}
    assert List.keyfind(headers, "connection", 0) == {"connection", "close"}
    assert HTTPWire.await_close(socket) == :closed

    Enum.reduce(["first", "second"], HTTPWire.open_http2(port), fn attempt, conn ->
      {conn, {status, headers, body}} =
        HTTPWire.http2(conn, "POST", "/unknown", [{"content-type", "text/plain"}], "example")

      assert {status, body} == {404, "not found"}, attempt
      assert List.keyfind(headers, "connection", 0) == nil, attempt
      conn
    end)
  end
end
