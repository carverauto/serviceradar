defmodule ServiceRadarWebNGWeb.LogLive.ShowMibDisplayTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.LogLive.Show

  @moduletag :db_free

  @log_id "550e8400-e29b-41d4-a716-446655440101"

  defmodule TrapSRQLStub do
    @moduledoc false
    def query(_query, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "id" => "550e8400-e29b-41d4-a716-446655440202",
             "timestamp" => "2026-12-27T12:00:00Z",
             "severity_text" => "INFO",
             "service_name" => "snmp",
             "source_ip" => "192.0.2.20",
             "body" => "SNMP trap from 192.0.2.20: synth-community",
             "attributes" => %{
               "snmp" => %{
                 "community" => "synth-community",
                 "varbinds" => [
                   %{
                     "oid" => "1.3.6.1.6.3.18.1.4.0",
                     "value" => "OCTET STRING: synth-community"
                   }
                 ]
               }
             }
           }
         ],
         "pagination" => %{}
       }}
    end
  end

  defp base_assigns(overrides) do
    scope = %Scope{
      user: %{
        id: "00000000-0000-4000-8000-000000000010",
        email: "op@example.test",
        role: :operator,
        timezone: "Etc/UTC"
      }
    }

    raw_log = %{
      "id" => @log_id,
      "timestamp" => "2026-12-27T12:00:00Z",
      "severity_text" => "WARNING",
      "service_name" => "snmp",
      "source_ip" => "192.0.2.10",
      "body" => "SNMP trap 1.3.6.1.4.1.59999.0.2 from 192.0.2.10: synth-raw-varbind",
      "attributes" => %{
        "snmp" => %{
          "community" => "[REDACTED]",
          "trap_oid" => "1.3.6.1.4.1.59999.0.2",
          "varbinds" => [
            %{"oid" => "1.3.6.1.4.1.59999.1.1.0", "value" => "OCTET STRING: synth port 4 online"},
            %{"oid" => "1.3.6.1.6.3.18.1.4.0", "value" => "[REDACTED]"}
          ]
        }
      }
    }

    translated_log = %{
      "id" => @log_id,
      "timestamp" => "2026-12-27T12:00:00Z",
      "severity_text" => "WARNING",
      "service_name" => "snmp",
      "source_ip" => "192.0.2.10",
      "event_name" => "SYNTH-SWITCH-MIB::synthLinkChange",
      "body" => "synthLinkChange from 192.0.2.10: synthEventDesc synth port 4 online",
      "attributes" => %{
        "snmp" => %{
          "community" => "[REDACTED]",
          "trap" => %{
            "oid" => "1.3.6.1.4.1.59999.0.2",
            "name" => "synthLinkChange",
            "module" => "SYNTH-SWITCH-MIB",
            "resolved" => true,
            "severity" => "warning"
          },
          "varbinds" => [
            %{
              "oid" => "1.3.6.1.4.1.59999.1.1.0",
              "name" => "synthEventDesc",
              "display_value" => "synth port 4 online",
              "value" => "OCTET STRING: synth port 4 online",
              "resolved" => true
            },
            %{
              "oid" => "1.3.6.1.6.3.18.1.4.0",
              "name" => "snmpTrapCommunity",
              "display_value" => "[REDACTED]",
              "value" => "[REDACTED]",
              "resolved" => true
            }
          ],
          "vars" => %{"synthEventDesc" => "synth port 4 online"},
          "catalog" => %{"shipped" => "abc123", "operator" => nil}
        }
      }
    }

    trap_view = %{
      event_name: "SYNTH-SWITCH-MIB::synthLinkChange",
      body: translated_log["body"],
      trap_oid: "1.3.6.1.4.1.59999.0.2",
      trap_name: "synthLinkChange",
      module: "SYNTH-SWITCH-MIB",
      resolved?: true,
      severity: "warning",
      source_ip: "192.0.2.10",
      device_uid: nil,
      varbinds: translated_log["attributes"]["snmp"]["varbinds"],
      vars: translated_log["attributes"]["snmp"]["vars"],
      catalog: %{"shipped" => "abc123", "operator" => nil},
      partial?: false
    }

    Map.merge(
      %{
        flash: %{},
        current_scope: scope,
        srql: %{
          enabled: true,
          entity: "logs",
          query: "in:logs",
          draft: "in:logs",
          page_path: "/logs/#{@log_id}",
          error: nil,
          loading: false
        },
        log_id: @log_id,
        raw_log: raw_log,
        log: translated_log,
        resource_context: nil,
        signal_display: nil,
        trap_view: trap_view,
        show_raw_oids: false,
        error: nil,
        show_rule_builder: false,
        stream_entries: [
          %{
            id: @log_id,
            dom_id: "log-entry-0",
            href: "/logs/#{@log_id}",
            severity: "WARNING",
            secondary: "snmp",
            timestamp: "2026-12-27T12:00:00Z",
            preview: translated_log["body"]
          }
        ],
        stream_severity: "all",
        stream_query: "in:logs service_name:\"snmp\" time:last_24h sort:timestamp:desc",
        stream_query_modal_open: false,
        stream_cursor: nil,
        stream_next_cursor: nil,
        stream_prev_cursor: nil,
        stream_page: 1,
        stream_page_size: 10,
        body_mode: "raw",
        page_title: translated_log["body"]
      },
      overrides
    )
  end

  defp push_events(socket) do
    get_in(socket.private, [:live_temp, :push_events]) || []
  end

  test "renders translated MIB headline, message hero, and stream by default and toggles to raw OIDs" do
    assigns = base_assigns(%{})
    html = render_component(&Show.render/1, assigns)
    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.text(LazyHTML.query(doc, "h1")) =~
             "synthLinkChange from 192.0.2.10: synthEventDesc synth port 4 online"

    assert LazyHTML.text(LazyHTML.query(doc, "#log-stream")) =~ "synthLinkChange from 192.0.2.10:"
    assert html =~ "Show raw OIDs"
    refute LazyHTML.text(LazyHTML.query(doc, "h1")) =~ "SNMP trap 1.3.6.1.4.1.59999.0.2"
    refute LazyHTML.text(LazyHTML.query(doc, "pre")) =~ "synth-raw-varbind"
    refute LazyHTML.text(LazyHTML.query(doc, "pre")) =~ "OCTET STRING:"

    socket = %Socket{assigns: Map.put(assigns, :__changed__, %{}), private: %{live_temp: %{}}}
    {:noreply, translated_copy_socket} = Show.handle_event("copy_message", %{}, socket)

    assert [["clipboard", %{text: "synthLinkChange from 192.0.2.10: synthEventDesc synth port 4 online"}]] =
             push_events(translated_copy_socket)

    {:noreply, toggled_socket} = Show.handle_event("toggle_raw_oids", %{}, socket)
    assert toggled_socket.assigns.show_raw_oids == true
    assert toggled_socket.assigns.page_title =~ "SNMP trap 1.3.6.1.4.1.59999.0.2"

    raw_html = render_component(&Show.render/1, toggled_socket.assigns)
    raw_doc = LazyHTML.from_fragment(raw_html)

    assert LazyHTML.text(LazyHTML.query(raw_doc, "h1")) =~ "SNMP trap 1.3.6.1.4.1.59999.0.2"
    assert LazyHTML.text(LazyHTML.query(raw_doc, "pre")) =~ "synth-raw-varbind"
    assert raw_html =~ "Hide raw OIDs"
    assert raw_html =~ "Raw Value"

    {:noreply, raw_copy_socket} = Show.handle_event("copy_message", %{}, %{toggled_socket | private: %{live_temp: %{}}})

    assert [["clipboard", %{text: "SNMP trap 1.3.6.1.4.1.59999.0.2 from 192.0.2.10: synth-raw-varbind"}]] =
             push_events(raw_copy_socket)
  end

  test "preserves resolved trap name in header when source_ip is absent and redacts secrets" do
    assigns =
      %{}
      |> base_assigns()
      |> update_in([:log], fn log ->
        log
        |> Map.delete("source_ip")
        |> Map.put("body", "synthLinkChange: synthEventDesc password=synth-secret-value")
      end)

    html = render_component(&Show.render/1, assigns)
    doc = LazyHTML.from_fragment(html)
    headline = LazyHTML.text(LazyHTML.query(doc, "h1"))

    assert headline =~ "synthLinkChange: synthEventDesc password=[REDACTED]"
    refute html =~ "synth-secret-value"

    socket = %Socket{assigns: Map.put(assigns, :__changed__, %{}), private: %{live_temp: %{}}}
    {:noreply, json_socket} = Show.handle_event("copy_json", %{}, socket)
    assert [["clipboard", %{text: copied_json}]] = push_events(json_socket)
    refute copied_json =~ "synth-secret-value"
    assert copied_json =~ "[REDACTED]"
  end

  test "DeviceLive.QueryData.load_logs passes SNMP traps through MibTranslator" do
    {rows, _pagination, nil} = QueryData.load_logs(TrapSRQLStub, "dev-synth-01", nil, nil, 10, [])

    assert [row] = rows
    assert row["body"] == "from 192.0.2.20: [REDACTED]"
    assert row["attributes"]["snmp"]["community"] == "[REDACTED]"

    comm_vb = Enum.find(row["attributes"]["snmp"]["varbinds"], &(&1["oid"] == "1.3.6.1.6.3.18.1.4.0"))
    assert comm_vb["value"] == "[REDACTED]"
    assert comm_vb["display_value"] == "[REDACTED]"
    assert is_map(row["attributes"]["snmp"]["trap"])
    assert is_map(row["attributes"]["snmp"]["catalog"])
  end

  test "DeviceLive.QueryData.logs_queries emits service_name only for non-IP hostnames" do
    device_row = %{
      "ip" => "192.0.2.10",
      "hostname" => "switch01.example.com",
      "name" => "dns"
    }

    hostnames = QueryData.device_hostnames(device_row)

    queries =
      QueryData.logs_queries(
        "dev-synth-01",
        ["192.0.2.10", "switch01.example.com", "dns", "switch01.example.com", "   ", ""],
        hostnames ++ ["192.0.2.10", "switch01.example.com", "   ", ""]
      )

    assert queries == [
             ~s(in:logs device_id:"dev-synth-01" time:last_24h sort:timestamp:desc),
             ~s(in:logs source_ip:"192.0.2.10" time:last_24h sort:timestamp:desc),
             ~s(in:logs source:"switch01.example.com" time:last_24h sort:timestamp:desc),
             ~s(in:logs source:"dns" time:last_24h sort:timestamp:desc),
             ~s(in:logs service_name:"switch01.example.com" time:last_24h sort:timestamp:desc)
           ]

    assert QueryData.device_hostnames(%{"hostname" => "192.0.2.10", "name" => "dns"}) == []
  end
end
