defmodule ServiceRadarWebNGWeb.CspReportControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Test.HTTPWire

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  # The shape and media type a browser sends for a `report-uri` violation
  # (CSP Level 2, "Sample violation report").
  test "a browser violation report is stored with its directive and blocked resource", %{conn: conn} do
    document = "https://app.example.com/reports/#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "csp-report" => %{
          "document-uri" => document,
          "violated-directive" => "script-src 'self'",
          "blocked-uri" => "https://cdn.example.net/widget.js"
        }
      })

    conn =
      conn
      |> put_req_header("content-type", "application/csp-report")
      |> post("/api/security/csp-report", body)

    assert conn.status == 204
    Events.flush()

    reports =
      SecurityEvent
      |> Ash.Query.filter(kind == :csp_violation)
      |> Ash.read!(actor: SystemActor.system(:csp_report_test), authorize?: false)
      |> Enum.map(& &1.details["report"])
      |> Enum.filter(&(is_map(&1) and &1["document-uri"] == document))

    assert [%{"violated-directive" => "script-src 'self'", "blocked-uri" => "https://cdn.example.net/widget.js"}] =
             reports
  end

  # RFC 9112, section 9.6: a server that does not read a body to its end sends
  # `connection: close` and closes the connection after the response.
  test "a report over its limit closes an HTTP/1.1 connection and leaves an HTTP/2 one open" do
    port = HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint)
    socket = HTTPWire.open_http1(port)
    headers = [{"content-type", "application/csp-report"}]
    # One byte over the 16 KiB that a report may have.
    body = String.duplicate("a", 16_385)

    {status, response_headers, _body} = HTTPWire.http1(socket, "POST", "/api/security/csp-report", headers, body)

    assert status == 204
    assert List.keyfind(response_headers, "connection", 0) == {"connection", "close"}
    assert HTTPWire.await_close(socket) == :closed

    Enum.reduce([:first, :second], HTTPWire.open_http2(port), fn attempt, conn ->
      {conn, {status, response_headers, _body}} = HTTPWire.http2(conn, "POST", "/api/security/csp-report", headers, body)
      assert status == 204, "#{attempt}"
      assert List.keyfind(response_headers, "connection", 0) == nil, "#{attempt}"
      conn
    end)

    Events.flush()
  end

  test "a report posted with a query string is read and leaves the connection open" do
    port = HTTPWire.listen!(ServiceRadarWebNGWeb.Endpoint)
    socket = HTTPWire.open_http1(port)
    document = "https://app.example.com/reports/#{System.unique_integer([:positive])}"
    body = Jason.encode!(%{"csp-report" => %{"document-uri" => document, "violated-directive" => "img-src 'self'"}})

    for attempt <- [:first, :second] do
      {status, headers, _body} =
        HTTPWire.http1(
          socket,
          "POST",
          "/api/security/csp-report?source=browser",
          [{"content-type", "application/csp-report"}],
          body
        )

      assert status == 204, "#{attempt}"
      assert List.keyfind(headers, "connection", 0) == nil, "#{attempt}"
    end

    {_conn, {status, headers, _body}} =
      port
      |> HTTPWire.open_http2()
      |> HTTPWire.http2(
        "POST",
        "/api/security/csp-report?source=browser",
        [{"content-type", "application/csp-report"}],
        body
      )

    assert status == 204
    assert List.keyfind(headers, "connection", 0) == nil

    Events.flush()

    reports =
      SecurityEvent
      |> Ash.Query.filter(kind == :csp_violation)
      |> Ash.read!(actor: SystemActor.system(:csp_report_test), authorize?: false)
      |> Enum.map(& &1.details["report"])
      |> Enum.filter(&(is_map(&1) and &1["document-uri"] == document))

    assert [_, _, _] = reports
    assert Enum.all?(reports, &(&1["violated-directive"] == "img-src 'self'"))
  end
end
