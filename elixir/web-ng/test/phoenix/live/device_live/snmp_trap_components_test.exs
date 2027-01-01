defmodule ServiceRadarWebNGWeb.DeviceLive.SnmpTrapComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents
  alias ServiceRadarWebNGWeb.DeviceLive.LogComponents
  alias ServiceRadarWebNGWeb.DeviceLive.SnmpTrapComponents
  alias ServiceRadarWebNGWeb.DeviceLive.SnmpTrapData

  @moduletag :db_free

  @device_uid "sr:11111111-2222-3333-4444-555555555555"
  @device_ip "192.0.2.10"

  defp synthetic_trap_row do
    %{
      "id" => "019bc186-e5d0-706b-bc94-0d3c741db8fc",
      "timestamp" => "2026-12-27T12:00:00Z",
      "severity_text" => "WARN",
      "service_name" => "serviceradar-trapd",
      "source" => "snmp",
      "source_ip" => @device_ip,
      "event_name" => "SYNTH-IF-MIB::linkDown",
      "body" => "SNMP trap linkDown from 192.0.2.10: ifName eth7",
      "attributes" => %{
        "device_uid" => @device_uid,
        "snmp" => %{
          "trap" => %{
            "oid" => "1.3.6.1.6.3.1.1.5.3",
            "name" => "linkDown",
            "module" => "SYNTH-IF-MIB",
            "resolved" => true,
            "severity" => "high"
          }
        }
      }
    }
  end

  defp synthetic_syslog_row do
    %{
      "id" => "019bc186-e5d0-706b-bc94-0d3c741db8fd",
      "timestamp" => "2026-12-27T12:01:00Z",
      "severity_text" => "INFO",
      "service_name" => "sshd",
      "source" => "syslog",
      "source_ip" => @device_ip,
      "body" => "Accepted publickey for synthetic-user",
      "attributes" => %{}
    }
  end

  test "identifies SNMP trap rows and builds Observability SNMP query" do
    assert SnmpTrapData.snmp_trap_row?(synthetic_trap_row())
    refute SnmpTrapData.snmp_trap_row?(synthetic_syslog_row())

    assert SnmpTrapData.observability_snmp_query(@device_uid, @device_ip) ==
             ~s(in:logs source:snmp source_ip:"192.0.2.10" time:last_24h sort:timestamp:desc)

    assert SnmpTrapData.observability_snmp_query(@device_uid, nil) ==
             ~s(in:logs source:snmp device_id:"#{@device_uid}" time:last_24h sort:timestamp:desc)
  end

  test "has_snmp_traps? fallback collapses IPs into an unsorted limit:1 query and probes them before device_id" do
    defmodule RecordingMissSRQL do
      @moduledoc false
      def query(query, opts) do
        send(Process.get(:snmp_trap_test_pid), {:snmp_probe, query, opts})
        {:ok, %{"results" => [], "pagination" => %{}}}
      end
    end

    defmodule RecordingHitSRQL do
      @moduledoc false
      def query(query, opts) do
        send(Process.get(:snmp_trap_test_pid), {:snmp_probe, query, opts})
        {:ok, %{"results" => [%{"id" => "hit"}], "pagination" => %{}}}
      end
    end

    Process.put(:snmp_trap_test_pid, self())

    refute SnmpTrapData.has_snmp_traps?(
             RecordingMissSRQL,
             @device_uid,
             :scope,
             ["192.0.2.10", "2001:db8::1", "not-an-ip", "192.0.2.10"]
           )

    assert_receive {:snmp_probe, ip_query, %{scope: :scope, limit: 1}}

    assert ip_query ==
             ~s|in:logs source:snmp source_ip:("192.0.2.10","2001:db8::1") time:last_24h limit:1|

    refute ip_query =~ "sort:"

    assert_receive {:snmp_probe, device_query, %{scope: :scope, limit: 1}}
    assert device_query == ~s(in:logs source:snmp device_id:"#{@device_uid}" time:last_24h limit:1)
    refute device_query =~ "sort:"

    refute_receive {:snmp_probe, _, _}

    assert SnmpTrapData.has_snmp_traps?(
             RecordingHitSRQL,
             @device_uid,
             :scope,
             ["192.0.2.10"]
           )

    assert_receive {:snmp_probe, hit_query, %{scope: :scope, limit: 1}}
    assert hit_query == ~s(in:logs source:snmp source_ip:"192.0.2.10" time:last_24h limit:1)
    refute_receive {:snmp_probe, _, _}
  end

  test "renders SNMP Traps tab with translated trap, severity, clean message, and Observability SNMP link" do
    query = SnmpTrapData.observability_snmp_query(@device_uid, @device_ip)

    html =
      render_component(&SnmpTrapComponents.snmp_traps_tab_content/1,
        traps: [synthetic_trap_row()],
        device_uid: @device_uid,
        query: query,
        limit: 50
      )

    assert html =~ "SNMP Traps"
    assert html =~ "linkDown"
    assert html =~ "SYNTH-IF-MIB"
    assert html =~ "HIGH"
    assert html =~ "linkDown from 192.0.2.10: ifName eth7"
    refute html =~ "SNMP trap linkDown"
    assert html =~ "Open in Observability → SNMP"
    assert html =~ "/observability/logs?q="
    assert html =~ "source%3Asnmp"
    assert html =~ ~s(/logs/019bc186-e5d0-706b-bc94-0d3c741db8fc)
  end

  test "generic Device Logs tab excludes SNMP trap rows" do
    html =
      render_component(&LogComponents.device_logs_tab_content/1,
        logs: [synthetic_trap_row(), synthetic_syslog_row()],
        device_uid: @device_uid,
        query: ~s(in:logs device_id:"#{@device_uid}" time:last_24h sort:timestamp:desc),
        limit: 50
      )

    assert html =~ "(1 rows)"
    assert html =~ "Accepted publickey for synthetic-user"
    refute html =~ "linkDown"
  end

  test "device_tabs renders SNMP Traps tab only when has_snmp_traps is true" do
    shown =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => @device_uid},
        active_tab: "snmp_traps",
        has_logs: true,
        has_snmp_traps: true
      )

    assert shown =~ "SNMP Traps"
    assert shown =~ ~s(phx-value-tab="snmp_traps")

    hidden =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => @device_uid},
        active_tab: "details",
        has_logs: true,
        has_snmp_traps: false
      )

    refute hidden =~ "SNMP Traps"
  end
end
