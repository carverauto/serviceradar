defmodule ServiceRadarWebNGWeb.LogLive.ShowSnmpRedactionTest do
  @moduledoc """
  The log detail page masks the SNMP community of rows stored before ingest
  stopped keeping it. SRQL is stubbed, so no log rows are written.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.ShowSnmpRedactionTest.SRQLStub

  # Every value below is invented.
  @trap_id "550e8400-e29b-41d4-a716-446655440096"
  @json_trap_id "550e8400-e29b-41d4-a716-446655440093"
  @bgp_id "550e8400-e29b-41d4-a716-446655440092"
  @bgp_body ~s({"community":"64500:100","peer":"192.0.2.1"})

  setup %{conn: conn} do
    old = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, SRQLStub)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:serviceradar_web_ng, :srql_module),
        else: Application.put_env(:serviceradar_web_ng, :srql_module, old)
    end)

    {:ok, conn: log_in_user(conn, operator_user_fixture())}
  end

  @tag :web_ng_shared_fixture_db
  test "masks a stored trap's forwarded community in every stream page preview", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/logs/#{@trap_id}")

    assert has_element?(lv, "[id^='stream-log-entry-']", "from 192.0.2.10: [REDACTED]")
    refute html =~ "example-community"

    html = render_click(lv, "stream_next", %{})

    assert has_element?(lv, "[id^='stream-log-entry-']", "from 192.0.2.11: [REDACTED]")
    refute html =~ "example-community"
  end

  @tag :web_ng_shared_fixture_db
  test "masks the community of a stored serialized JSON body wherever the page shows it", %{
    conn: conn
  } do
    {:ok, lv, html} = live(conn, ~p"/logs/#{@json_trap_id}")

    assert html =~ "[REDACTED]"
    refute html =~ "example-community"
    assert lv |> element("#stream-log-entry-0") |> render() =~ "[REDACTED]"

    render_click(lv, "copy_message", %{})
    assert_push_event(lv, "clipboard", %{text: message})

    assert Jason.decode!(message) == %{
             "event" => "trap",
             "snmp" => %{"community" => "[REDACTED]"}
           }

    render_click(lv, "copy_json", %{})
    assert_push_event(lv, "clipboard", %{text: copied})
    assert copied =~ "[REDACTED]"
    refute copied =~ "example-community"
  end

  @tag :web_ng_shared_fixture_db
  test "shows a stored BGP community JSON body unchanged", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/logs/#{@bgp_id}")

    render_click(lv, "copy_message", %{})
    assert_push_event(lv, "clipboard", %{text: @bgp_body})
  end

  defmodule SRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @json_trap_body ~s({"event":"trap","snmp":{"community":"example-community"}})

    def query(query), do: query(query, %{})

    def query(query, opts) do
      cond do
        String.contains?(query, ~s(id:"550e8400-e29b-41d4-a716-446655440096")) ->
          results([log("550e8400-e29b-41d4-a716-446655440096", "snmp", "selected notice")])

        String.contains?(query, ~s(id:"550e8400-e29b-41d4-a716-446655440093")) ->
          results([log("550e8400-e29b-41d4-a716-446655440093", "json-trap", @json_trap_body)])

        String.contains?(query, ~s(id:"550e8400-e29b-41d4-a716-446655440092")) ->
          results([
            log(
              "550e8400-e29b-41d4-a716-446655440092",
              "bgp",
              ~s({"community":"64500:100","peer":"192.0.2.1"})
            )
          ])

        String.contains?(query, ~s(service_name:"json-trap")) ->
          results([log("550e8400-e29b-41d4-a716-446655440091", "json-trap", @json_trap_body)])

        String.contains?(query, ~s(service_name:"bgp")) ->
          results([])

        opts[:cursor] == "stream-page-2" ->
          results([trap_row("550e8400-e29b-41d4-a716-446655440094", "192.0.2.11")])

        true ->
          {:ok,
           %{
             "results" => [trap_row("550e8400-e29b-41d4-a716-446655440095", "192.0.2.10")],
             "pagination" => %{"next_cursor" => "stream-page-2"}
           }}
      end
    end

    def query_request(%{"query" => query}), do: query(query)
    def query_request(_), do: {:error, :invalid_request}

    defp results(rows), do: {:ok, %{"results" => rows}}

    defp log(id, service, body) do
      %{
        "id" => id,
        "timestamp" => "2026-08-30T18:00:00Z",
        "severity_text" => "INFO",
        "service_name" => service,
        "body" => body,
        "attributes" => %{}
      }
    end

    # Stored before trap rules stopped copying the forwarded community: the
    # varbind, the detail and the body all hold it. SRQL returns attributes as JSON text.
    defp trap_row(id, ip) do
      id
      |> log("snmp", "SNMP trap from #{ip}: example-community")
      |> Map.put("timestamp", "2026-08-30T17:59:00Z")
      |> Map.put(
        "attributes",
        Jason.encode!(%{
          "snmp" => %{
            "detail" => "example-community",
            "varbinds" => [
              %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "OCTET STRING: example-community"}
            ]
          }
        })
      )
    end
  end
end
