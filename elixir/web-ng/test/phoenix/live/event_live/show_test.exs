defmodule ServiceRadarWebNGWeb.EventLive.ShowTest do
  @moduledoc """
  Tests for the Event Details LiveView (EventLive.Show), focused on the
  "Affected Device" link for device-scoped signals (e.g. Proxmox guest
  bottlenecks) and the "Create alert rule" flow that turns the event being
  viewed into a stateful alert rule.
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Observability.StatefulAlertEngine.Record
  alias ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries

  @device_uid "sr:5bf1b6f6-0e7c-43ac-b883-a13447199d85"
  @event_id "00000000-0000-0000-0000-0000000009a1"
  @triggering_event_id "00000000-0000-0000-0000-0000000009b2"

  setup %{conn: conn} do
    old = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.EventShowSRQLStub)

    on_exit(fn ->
      if is_nil(old) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, old)
      end
    end)

    user =
      then(operator_user_fixture(), fn user ->
        Ash.update!(user, %{timezone: "America/Chicago"},
          action: :update_timezone_preference,
          actor: user
        )
      end)

    conn = log_in_user(conn, user)

    %{conn: conn}
  end

  @tag :web_ng_shared_fixture_db
  test "projected guest replaces the legacy affected-device link without changing copied evidence", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/events/40000000-0000-4000-8000-000000000004")

    guest = "sr:40000000-0000-4000-8000-000000000001"
    target = "sr:40000000-0000-4000-8000-000000000002"
    host = "sr:40000000-0000-4000-8000-000000000003"

    for uid <- [guest, target, host] do
      assert has_element?(lv, "#resource-context a[href='#{~p"/devices/#{uid}"}']")
    end

    refute has_element?(lv, "a", "View device")
    render_click(lv, "copy_json", %{})
    assert_push_event(lv, "clipboard", %{text: text})
    source = Jason.decode!(text)
    assert source["device"]["uid"] == target
    refute Map.has_key?(source, "resource_context")
  end

  @tag :web_ng_shared_fixture_db
  test "an event older than the default window still opens by id", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/events/60000000-0000-4000-8000-000000000001")

    assert html =~ "GitHub example/widget deployment_status failure"
    refute html =~ "Event not found"
  end

  @tag :web_ng_shared_fixture_db
  test "renders OCSF map actor.process cleanly without crashing on nested maps", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/events/60000000-0000-4000-8000-000000000002")

    assert html =~ "Runtime security alert from process monitor"
    assert html =~ "example-worker"
  end

  @tag :web_ng_shared_fixture_db
  test "a source-only Proxmox guest reference links its collection target, never as the affected device", %{
    conn: conn
  } do
    device = device_fixture(%{uid: @device_uid, hostname: "pve-node-01"})

    {:ok, lv, html} = live(conn, ~p"/events/#{@event_id}")

    assert has_element?(
             lv,
             "#event-collection-target a[href='#{~p"/devices/#{@device_uid}"}']",
             "View collection target"
           )

    assert has_element?(lv, "#event-collection-target", device.hostname)
    assert has_element?(lv, "#event-collection-target", "qemu:116")
    assert has_element?(lv, "#event-collection-target", @device_uid)
    refute html =~ "Affected device"
    refute has_element?(lv, "a", "View device")
  end

  @tag :web_ng_shared_fixture_db
  test "an unverified legacy guest reference links no device as the affected guest or its collection target", %{
    conn: conn
  } do
    for {id, message} <- [
          {"conflicting-guest-1", "Guest pressure reported by a different host"},
          {"unverified-guest-1", "Guest disk pressure without a known producer"},
          {"assigned-guest-1", "Guest memory pressure from an unattested assignment"}
        ] do
      {:ok, lv, html} = live(conn, ~p"/events/#{id}")

      assert html =~ message
      refute has_element?(lv, "#event-collection-target")
      refute html =~ "Affected device"
      refute has_element?(lv, "a", "View collection target")
      refute has_element?(lv, "a", "View device")
    end
  end

  @tag :web_ng_shared_fixture_db
  test "renders Horizon PathSense card with plausibility band, score, and BGP facts", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/events/horizon-bgp-pathsense-1")

    assert has_element?(lv, "#horizon-bgp-summary")
    assert has_element?(lv, "#horizon-bgp-summary .sr-ui-badge-warning", "unusual")
    assert html =~ "Horizon PathSense"
    assert html =~ "0.8734"
    assert html =~ "20261203"
  end

  @tag :web_ng_shared_fixture_db
  test "renders Horizon BGP card details and degrades gracefully without PathSense fields", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/events/horizon-bgp-no-pathsense-1")

    assert has_element?(lv, "#horizon-bgp-summary")
    assert html =~ "Horizon BGP"
    assert html =~ "198.51.100.0/24"
    assert html =~ "AS64512"
    assert has_element?(lv, "#horizon-bgp-summary .sr-ui-badge-warning", "Warning")
    refute html =~ "Horizon PathSense"
    assert horizon_bgp_fact_value(html, "PathSense Score") == "—"
  end

  @tag :web_ng_shared_fixture_db
  test "renders the event instant semantically in the authenticated timezone", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

    assert has_element?(
             lv,
             ~s(time#event-detail-time[datetime="2026-07-04T12:00:00Z"][data-user-time-zone="America/Chicago"])
           )

    assert has_element?(
             lv,
             ~s(#event-stream time[datetime="2026-07-04T12:00:00Z"][data-user-time-zone="America/Chicago"])
           )

    assert has_element?(
             lv,
             ~s(time#event-additional-updated-at-time[datetime="2026-07-04T12:30:00Z"][data-user-time-zone="America/Chicago"])
           )

    for {key, instant} <- [
          event_time: "2026-07-04T12:01:00Z",
          observed_at: "2026-07-04T12:02:00Z",
          created_at: "2026-07-04T12:03:00Z",
          expires_at: "2026-07-04T12:04:00Z",
          timestamp: "2026-07-04T12:07:00Z"
        ] do
      id = key |> to_string() |> String.replace("_", "-")

      assert has_element?(
               lv,
               ~s(time#event-context-#{id}-time[datetime="#{instant}"][data-user-time-zone="America/Chicago"])
             )
    end

    assert has_element?(
             lv,
             ~s(time#event-signal-display-widget-3-field-1-time[datetime="2026-07-04T12:05:00Z"][data-user-time-zone="America/Chicago"])
           )

    refute has_element?(lv, "#event-context-note-time")
    refute has_element?(lv, "time#event-context-logged-time-time")
    assert render(lv) =~ "2026-07-04T12:06:30"
    refute render(lv) =~ "2026-07-04T12:06:30Z"
  end

  @tag :web_ng_shared_fixture_db
  test "renders projected exhaustion semantically in the authenticated timezone", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/events/capacity-forecast-1")

    assert has_element?(
             lv,
             ~s(time#event-projected-exhaustion-time[datetime="2026-08-30T18:45:00Z"][data-user-time-zone="America/Chicago"])
           )
  end

  @tag :web_ng_shared_fixture_db
  test "still links by uid when the device cannot be resolved", %{conn: conn} do
    # No device fixture created: the uid is unknown/deleted, but the link and
    # guest label must still render (no crash, no broken page).
    {:ok, lv, html} = live(conn, ~p"/events/#{@event_id}")

    assert has_element?(
             lv,
             "#event-collection-target a[href='#{~p"/devices/#{@device_uid}"}']",
             "View collection target"
           )

    assert html =~ "qemu:116"
  end

  # The event a stateful rule fires is a dead end without these: the device, the
  # metric and the reason all live on the event that triggered it.
  @tag :web_ng_shared_fixture_db
  test "a rule-fired event links the triggering event and the device it grouped on", %{
    conn: conn
  } do
    {:ok, lv, _html} = live(conn, ~p"/events/#{"stateful-fired-1"}")

    assert has_element?(
             lv,
             "a[href='#{~p"/events/#{@triggering_event_id}"}']",
             "View triggering event"
           )

    assert has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}"}']", "View device")
  end

  @tag :web_ng_shared_fixture_db
  test "omits the Affected Device panel for a non-device signal", %{conn: conn} do
    {:ok, lv, html} = live(conn, ~p"/events/#{"no-device"}")

    refute html =~ "Affected device"
    refute has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}"}']")
  end

  @tag :web_ng_shared_fixture_db
  test "related netflows link omits ephemeral source port and includes endpoints and dst port", %{
    conn: conn
  } do
    {:ok, lv, html} = live(conn, ~p"/events/dns-rpz-1")

    assert html =~ "Related netflow"
    assert html =~ "src 192.0.2.10"
    assert html =~ "dst 198.51.100.53"
    assert html =~ "dport 53"
    refute html =~ "sport 43244"

    link_html =
      lv
      |> element("a", "src 192.0.2.10 · dst 198.51.100.53 · dport 53")
      |> render()

    assert link_html =~ ~s(href="/observability/netflows?q=)
    assert link_html =~ "src_endpoint_ip%3A%22192.0.2.10%22"
    assert link_html =~ "dst_endpoint_ip%3A%22198.51.100.53%22"
    assert link_html =~ "dst_endpoint_port%3A53"
    assert link_html =~ "time%3Alast_24h"
    refute link_html =~ "src_endpoint_port"
    refute link_html =~ "43244"
  end

  @tag :web_ng_shared_fixture_db
  test "SNMP anomaly finding shows device/interface/SNMP links and metric context", %{conn: conn} do
    _device = device_fixture(%{uid: @device_uid, hostname: "core-sw-01"})
    event_id = "snmp-anomaly-1"

    {:ok, lv, html} = live(conn, ~p"/events/#{event_id}")

    assert html =~ "Anomaly detection finding"
    assert html =~ "Affected device"
    assert html =~ "ifIndex 4"
    assert html =~ "ifHCInOctets"
    assert html =~ "Metric context"

    assert has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}"}']", "View device")
    assert has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}?tab=interfaces"}']", "Interfaces")
    assert has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}?tab=interfaces"}']", "SNMP metrics")
    assert has_element?(lv, "a[href='#{~p"/devices/#{@device_uid}?tab=interfaces"}']", "SNMP metrics for interface")

    # Wait for async panels: a synchronous render() missed the crash when
    # metric_panels became non-empty.
    html_after = render_async(lv, 5_000)
    assert html_after =~ "Metric context"
    assert html_after =~ "The dashed line marks when ServiceRadar recorded this event."
    refute html_after =~ "Failed to load metric context"
    assert html_after =~ "event-anomaly-metric-0"
    assert html_after =~ ~s(data-timezone="America/Chicago")
  end

  @tag :web_ng_shared_fixture_db
  test "a shared hostname requires the reporting agent to chart the right interface", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/events/network-test")
    html = render_async(view, 5000)
    assert html =~ "event-anomaly-metric-0"
    assert html =~ "Outbound traffic"
    assert html =~ "B/s"
    refute html =~ "SNMP metrics for interface"
  end

  @tag :web_ng_shared_fixture_db
  test "a reader without inventory keeps the source and measurement facts without an unresolved device link", %{
    conn: conn
  } do
    user = source_only_user(operator_user_fixture())
    {:ok, view, _} = live(log_in_user(conn, user), ~p"/events/network-test")
    html = render_async(view, 5000)

    assert html =~ "Network change"
    assert html =~ "network.bytes_sent"
    assert html =~ "single measurement history for this time"
    refute html =~ "event-anomaly-metric-0"
    refute has_element?(view, "a", "Open device")
    refute html =~ "/devices/node.example"
  end

  @tag :web_ng_shared_fixture_db
  test "CPU event shows the individual core and the reading even when metadata omits the value", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/events/core-test")
    html = render_async(view, 5000)
    assert html =~ "event-anomaly-metric-0"
    assert html =~ "CPU usage · Core 2"
    assert html =~ "At this check 94.00%"
    assert html =~ "Recent average 17.00%"
    refute html =~ "SNMP metrics for interface"
  end

  @tag :web_ng_shared_fixture_db
  test "environmental gauges retain sensor identity and units without rate conversion", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/events/sensor-test")
    html = render_async(view, 5000)
    assert html =~ "event-anomaly-metric-0"
    assert html =~ "Temperature · inlet (°C)"
    refute html =~ "average rate"
  end

  @tag :web_ng_shared_fixture_db
  test "usage charts keep the selected mount and distinguish host and core measurements" do
    base = %{
      device_uid: "sr:example",
      metric_class: "sysmon.disk",
      if_index: nil,
      snmp?: false,
      metric_name: "disk.used_percent",
      tags: %{}
    }

    assert [] == AnomalyMetricQueries.queries(base, "last_1h")
    [disk] = AnomalyMetricQueries.queries(%{base | tags: %{"mount_point" => "/data"}}, "last_1h")
    assert disk =~ ~s|tags.mount_point:"/data"|
    refute disk =~ "agg:"

    [memory] =
      AnomalyMetricQueries.queries(%{base | metric_name: "memory.used_percent", metric_class: "sysmon.memory"}, "last_1h")

    assert memory =~ ~s|metric_type:"sysmon.memory"|
    refute memory =~ "agg:"
    [host] = AnomalyMetricQueries.variants("sr:example", nil, "cpu.usage_percent", false, "last_1h")
    assert host =~ "bucket:30s agg:avg"
  end

  @tag :web_ng_shared_fixture_db
  test "interface counters require a specific interface and never retry as raw totals" do
    for metric <- ~w(ifHCInOctets ifOutUcastPkts ifInErrors ifOutDiscards network.packets_recv network.bytes_sent) do
      snmp = not String.starts_with?(metric, "network.")
      assert [] == AnomalyMetricQueries.variants("sr:example", nil, metric, snmp, "last_1h")
      assert [query] = AnomalyMetricQueries.variants("sr:example", 3, metric, snmp, "last_1h")
      assert query =~ "agg:rate"
      assert query =~ "if_index:3"
    end
  end

  describe "Create alert rule from event details" do
    @tag :web_ng_shared_fixture_db
    test "operator can see Create alert rule button", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      assert has_element?(lv, "button", "Create alert rule")
    end

    @tag :web_ng_shared_fixture_db
    test "admin can see Create alert rule button", %{conn: conn} do
      conn = log_in_user(conn, admin_user_fixture())

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      assert has_element?(lv, "button", "Create alert rule")
    end

    @tag :web_ng_shared_fixture_db
    test "viewer cannot see Create alert rule button", %{conn: conn} do
      conn = log_in_user(conn, viewer_user_fixture())

      {:ok, lv, html} = live(conn, ~p"/events/#{@event_id}")

      refute has_element?(lv, "button", "Create alert rule")
      refute String.contains?(html, "Create alert rule")
    end

    @tag :web_ng_shared_fixture_db
    test "viewer cannot open the builder by pushing the event directly", %{conn: conn} do
      conn = log_in_user(conn, viewer_user_fixture())

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      render_click(lv, "open_alert_rule_builder", %{})

      refute has_element?(lv, "#alert_rule_modal")
    end

    @tag :web_ng_shared_fixture_db
    test "opens alert rule modal when clicking Create alert rule", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      assert has_element?(lv, "#alert_rule_modal")
      assert has_element?(lv, "#alert-rule-form")
      assert render(lv) =~ "Create Alert Rule"
    end

    @tag :web_ng_shared_fixture_db
    test "pre-populates match conditions from the event fields", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      assert has_element?(
               lv,
               ~s(#alert-rule-form input[name="alert_rule[body_contains]"][value="Proxmox guest memory bottleneck 95%"])
             )

      assert has_element?(
               lv,
               ~s(#alert-rule-form input[name="alert_rule[service_name]"][value="serviceradar-plugin"])
             )

      assert has_element?(
               lv,
               ~s(#alert-rule-form input[name="alert_rule[severity_text]"][value="Critical"])
             )

      assert has_element?(
               lv,
               ~s(#alert-rule-form select[name="alert_rule[alert_severity]"] option[value="critical"][selected])
             )
    end

    @tag :web_ng_shared_fixture_db
    test "creates a stateful alert rule that matches the source event", %{conn: conn} do
      user = operator_user_fixture()
      conn = log_in_user(conn, user)
      scope = Scope.for_user(user)

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      unique = System.unique_integer([:positive])
      rule_name = "event-alert-#{unique}"

      lv
      |> form("#alert-rule-form", %{"alert_rule" => %{"name" => rule_name}})
      |> render_submit()

      assert_redirect(lv, ~p"/settings/rules?#{%{tab: "alerts"}}")

      rules = unwrap_page(Ash.read(StatefulAlertRule, scope: scope))
      rule = Enum.find(rules, &(&1.name == rule_name))
      assert rule
      assert rule.signal == :event
      assert rule.enabled
      assert rule.threshold == 1
      assert rule.window_seconds == 300
      assert rule.alert == %{"title" => rule_name, "severity" => "critical"}

      assert rule.match == %{
               "service_name" => "serviceradar-plugin",
               "severity_text" => "Critical",
               "body_contains" => "Proxmox guest memory bottleneck 95%"
             }

      source_event = __MODULE__.EventShowSRQLStub.event_fixture(@event_id)
      other_event = __MODULE__.EventShowSRQLStub.event_fixture("no-device")
      assert RuleMatcher.rule_matches_event?(source_event, rule)
      refute RuleMatcher.rule_matches_event?(other_event, rule)

      assert rule.group_by == ["device.uid"]

      assert {:ok, "device.uid=" <> @device_uid, %{"device.uid" => @device_uid}} =
               Record.build_group(rule.group_by, source_event)
    end

    @tag :web_ng_shared_fixture_db
    test "drops an unchecked match condition from the saved rule", %{conn: conn} do
      user = operator_user_fixture()
      conn = log_in_user(conn, user)
      scope = Scope.for_user(user)

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      rule_name = "event-alert-unchecked-#{System.unique_integer([:positive])}"

      lv
      |> form("#alert-rule-form", %{
        "alert_rule" => %{"name" => rule_name, "body_contains_enabled" => "false"}
      })
      |> render_submit()

      assert_redirect(lv, ~p"/settings/rules?#{%{tab: "alerts"}}")

      rules = unwrap_page(Ash.read(StatefulAlertRule, scope: scope))
      rule = Enum.find(rules, &(&1.name == rule_name))
      assert rule

      assert rule.match == %{
               "service_name" => "serviceradar-plugin",
               "severity_text" => "Critical"
             }
    end

    @tag :web_ng_shared_fixture_db
    test "reports the field when the rule name is already taken", %{conn: conn} do
      user = operator_user_fixture()
      conn = log_in_user(conn, user)
      rule_name = "event-alert-taken-#{System.unique_integer([:positive])}"
      stateful_alert_rule_fixture(%{name: rule_name, signal: :event})

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      html =
        lv
        |> form("#alert-rule-form", %{"alert_rule" => %{"name" => rule_name}})
        |> render_submit()

      assert html =~ "name has already been taken"
      assert has_element?(lv, "#alert_rule_modal")
    end

    @tag :web_ng_shared_fixture_db
    test "rejects a rule with no enabled match condition", %{conn: conn} do
      user = operator_user_fixture()
      conn = log_in_user(conn, user)
      scope = Scope.for_user(user)

      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      rule_name = "event-alert-unmatched-#{System.unique_integer([:positive])}"

      html =
        lv
        |> form("#alert-rule-form", %{
          "alert_rule" => %{
            "name" => rule_name,
            "service_name_enabled" => "false",
            "severity_text_enabled" => "false",
            "body_contains_enabled" => "false"
          }
        })
        |> render_submit()

      assert html =~ "Enable at least one match condition"
      assert has_element?(lv, "#alert_rule_modal")

      rules = unwrap_page(Ash.read(StatefulAlertRule, scope: scope))
      refute Enum.any?(rules, &(&1.name == rule_name))
    end

    @tag :web_ng_shared_fixture_db
    test "closes modal when clicking cancel", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/events/#{@event_id}")

      lv
      |> element("button", "Create alert rule")
      |> render_click()

      assert has_element?(lv, "#alert_rule_modal")

      lv
      |> element("#alert-rule-form button", "Cancel")
      |> render_click()

      refute has_element?(lv, "#alert_rule_modal")
    end
  end

  # === Horizon PathSense E2E Tests ===
  describe "Horizon PathSense BGP event details" do
    @tag :web_ng_shared_fixture_db
    test "F7-T1-03: renders Horizon PathSense badge, score, and model date for horizon.bgp_anomaly", %{
      conn: conn
    } do
      {:ok, lv, html} = live(conn, ~p"/events/horizon-bgp-hijack-1")

      assert html =~ "Horizon PathSense"
      assert html =~ "198.51.100.0/24"
      assert html =~ "64512"
      assert html =~ "20261203"
      assert html =~ "0.88"
      assert has_element?(lv, "span.sr-ui-badge", "unusual")
    end

    @tag :web_ng_shared_fixture_db
    test "F7-T1-04 & F7-T2-06: renders horizon.bgp_watchlist with and without PathSense fields", %{
      conn: conn
    } do
      {:ok, lv_ps, html_ps} = live(conn, ~p"/events/horizon-bgp-watchlist-ps-1")
      assert html_ps =~ "wl-edge-1"
      assert html_ps =~ "203.0.113.0/24"
      assert html_ps =~ "Prod Edge Prefix"
      assert html_ps =~ "Horizon PathSense"
      assert has_element?(lv_ps, "span.sr-ui-badge", "unusual")
      assert html_ps =~ "0.72"

      {:ok, lv_plain, html_plain} = live(conn, ~p"/events/horizon-bgp-watchlist-plain-1")
      assert html_plain =~ "wl-edge-1"
      assert html_plain =~ "203.0.113.0/24"
      assert html_plain =~ "Prod Edge Prefix"
      refute html_plain =~ "Horizon PathSense"
      refute has_element?(lv_plain, "span.sr-ui-badge", "unusual")
    end

    @tag :web_ng_shared_fixture_db
    test "F7-T2-03 & F7-T2-02: renders reference 0.0 score and unscored nil score cleanly", %{
      conn: conn
    } do
      {:ok, lv_ref, html_ref} = live(conn, ~p"/events/horizon-bgp-reference-1")
      assert html_ref =~ "Horizon PathSense"
      assert has_element?(lv_ref, "span.sr-ui-badge", "reference")
      assert has_element?(lv_ref, "#horizon-bgp-summary span[title='0']", "0")
      assert horizon_bgp_fact_value(html_ref, "PathSense Score") == "0"

      {:ok, lv_unscored, html_unscored} = live(conn, ~p"/events/horizon-bgp-unscored-1")
      assert html_unscored =~ "Horizon PathSense"
      assert has_element?(lv_unscored, "span.sr-ui-badge", "unscored")
      assert horizon_bgp_fact_value(html_unscored, "PathSense Score") == "—"
      assert horizon_bgp_fact_value(html_unscored, "Model Date") == "20261203"
    end

    @tag :web_ng_shared_fixture_db
    test "F7-T2-04 & F7-T2-05: handles malformed score safely and HTML-escapes XSS payloads", %{
      conn: conn
    } do
      {:ok, lv_bad, html_bad} = live(conn, ~p"/events/horizon-bgp-malformed-1")
      assert html_bad =~ "Horizon PathSense"
      assert has_element?(lv_bad, "span.sr-ui-badge", "uncalibrated")
      refute html_bad =~ "NaN"
      assert horizon_bgp_fact_value(html_bad, "PathSense Score") == "—"

      {:ok, _lv_xss, html_xss} = live(conn, ~p"/events/horizon-bgp-xss-1")
      assert html_xss =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      refute html_xss =~ "<script>alert(1)</script>"
      refute html_xss =~ "onclick=\"alert(1)"
    end
  end

  defp horizon_bgp_fact_value(html, label) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#horizon-bgp-summary div.min-w-0")
    |> Enum.find_value(fn fact ->
      case fact |> LazyHTML.query("span") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) do
        [^label, value] -> value
        _ -> nil
      end
    end)
  end

  defp unwrap_page({:ok, %Ash.Page.Keyset{results: results}}), do: results
  defp unwrap_page({:ok, results}) when is_list(results), do: results
  defp unwrap_page(_), do: []

  defp source_only_user(user) do
    permissions = ["observability.events.view"]
    actor = system_actor()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Event source reader #{System.unique_integer([:positive])}",
          description: "Event reader without inventory access",
          permissions: permissions
        },
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    user =
      user
      |> Ash.Changeset.for_update(:update_role_profile, %{role_profile_id: profile.id}, actor: actor)
      |> Ash.update!()

    RBAC.clear_process_cache()
    RBAC.Cache.put(user.id, %ServiceRadar.Identity.RBAC.AuthorizationContext{permissions: MapSet.new(permissions)})
    user
  end

  defmodule EventShowSRQLStub do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @device_uid "sr:5bf1b6f6-0e7c-43ac-b883-a13447199d85"
    @triggering_event_id "00000000-0000-0000-0000-0000000009b2"

    def query(query) when is_binary(query), do: query(query, %{})

    @impl true
    def query(query, opts) when is_binary(query) do
      scope = opts[:scope]

      cond do
        String.starts_with?(query, "in:devices") and match?(%Scope{}, scope) and
            ServiceRadarWebNG.SRQL.EntityAccess.authorize(query, scope) != :ok ->
          {:error, :forbidden}

        String.contains?(query, "in:events") and String.contains?(query, "60000000-0000-4000-8000-000000000001") ->
          if String.contains?(query, "time:") do
            {:ok, %{"results" => []}}
          else
            row = %{
              "id" => "60000000-0000-4000-8000-000000000001",
              "time" => "2025-01-02T03:04:05Z",
              "message" => "GitHub example/widget deployment_status failure",
              "log_provider" => "github"
            }

            {:ok, %{"results" => [row]}}
          end

        String.contains?(query, "in:events") and String.contains?(query, "60000000-0000-4000-8000-000000000002") ->
          row = %{
            "id" => "60000000-0000-4000-8000-000000000002",
            "time" => "2026-07-04T12:00:00Z",
            "message" => "Runtime security alert from process monitor",
            "log_provider" => "falco",
            "status" => %{"unexpected" => "map"},
            "actor" => %{
              "app_name" => %{"unexpected" => "map"},
              "process" => %{"name" => "example-worker", "pid" => 4242}
            }
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, "40000000-0000-4000-8000-000000000004") and
            String.contains?(query, "context:resource") ->
          target = %{"uid" => "sr:40000000-0000-4000-8000-000000000002"}

          row = %{
            "id" => "40000000-0000-4000-8000-000000000004",
            "message" => "Guest utilization exceeded the configured threshold",
            "time" => "2025-04-01T12:00:00Z",
            "device" => target,
            "resource_context" => %{
              "version" => 1,
              "resolution" => "resolved",
              "basis" => "cluster_guest",
              "source_at" => "2025-04-01T12:00:00Z",
              "identity_observed_at" => "2025-04-01T12:02:00Z",
              "checked_at" => "2025-04-01T12:03:00Z",
              "subject" => %{"kind" => "vm", "uid" => "sr:40000000-0000-4000-8000-000000000001"},
              "collection_target" => target,
              "resident_host" => %{"uid" => "sr:40000000-0000-4000-8000-000000000003"}
            }
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, "in:events") and String.contains?(query, "conflicting-guest-1") ->
          row = %{
            "id" => "conflicting-guest-1",
            "time" => "2025-04-01T12:00:00Z",
            "message" => "Guest pressure reported by a different host",
            "device" => %{"uid" => "sr:50000000-0000-4000-8000-000000000001"},
            "unmapped" => %{
              "condition_key" => "proxmox:guest_memory:sr:50000000-0000-4000-8000-000000000002:qemu:9"
            }
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, "in:events") and String.contains?(query, "unverified-guest-1") ->
          row = %{
            "id" => "unverified-guest-1",
            "time" => "2025-04-01T12:00:00Z",
            "message" => "Guest disk pressure without a known producer",
            "device_uid" => "sr:50000000-0000-4000-8000-000000000003",
            "metadata" => %{"guest_id" => 12}
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, "in:events") and String.contains?(query, "assigned-guest-1") ->
          row = %{
            "id" => "assigned-guest-1",
            "time" => "2025-04-01T12:00:00Z",
            "message" => "Guest memory pressure from an unattested assignment",
            "device" => %{"uid" => "sr:50000000-0000-4000-8000-000000000004"},
            "metadata" => %{
              "service_radar" => %{
                "plugin_id" => "60000000-0000-4000-8000-000000000001",
                "agent_id" => "agent-example-01",
                "partition_id" => "default",
                "source_type" => "proxmox-inventory"
              }
            },
            "unmapped" => %{
              "condition_key" => "proxmox:guest_memory:sr:50000000-0000-4000-8000-000000000004:qemu:21"
            }
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, "in:events") and String.contains?(query, "sensor-test") ->
          finding = %{
            "type" => "anomaly",
            "device_id" => "sr:example-sensor",
            "metric_class" => "snmp",
            "metric_name" => "temperature"
          }

          row = %{
            "id" => "sensor-test",
            "time" => "2025-01-01T03:27:00Z",
            "message" => "Temperature change",
            "metadata" => %{"detection_finding" => finding},
            "unmapped" => %{"source_identity" => %{"tags" => %{"sensor" => "inlet"}}}
          }

          {:ok, %{"results" => [row]}}

        String.contains?(query, ~s|metric_type:"snmp" metric_name:"temperature" tags.sensor:"inlet"|) and
            not String.contains?(query, "agg:") ->
          {:ok,
           %{
             "results" => [
               %{"timestamp" => "2025-01-01T03:26:30Z", "value" => 19.0, "unit" => "°C"},
               %{"timestamp" => "2025-01-01T03:27:00Z", "value" => 28.0, "unit" => "°C"}
             ]
           }}

        String.contains?(query, "in:events") and String.contains?(query, "core-test") ->
          finding = %{
            "type" => "anomaly",
            "device_id" => "node.example",
            "metric_name" => "cpu.usage_percent",
            "metric_class" => "sysmon.cpu",
            "signals" => [%{"name" => "rolling", "mean" => 17.0, "ready" => true}]
          }

          row = %{
            "id" => "core-test",
            "time" => "2025-01-01T03:27:00Z",
            "message" => "CPU change",
            "metadata" => %{"detection_finding" => finding},
            "unmapped" => %{
              "anomaly" => %{"sample_value" => 94.0},
              "source_identity" => %{"agent_id" => "collector-example", "tags" => %{"core_id" => "2"}}
            }
          }

          {:ok, %{"results" => [row]}}

        String.contains?(
          query,
          ~s|device_id:"sr:example-network" metric_type:"sysmon.cpu" metric_name:"cpu.usage_percent" tags.core_id:"2" time:[|
        ) and
            not String.contains?(query, "agg:") ->
          {:ok,
           %{
             "results" => [
               %{"timestamp" => "2025-01-01T03:26:30Z", "value" => 92.0},
               %{"timestamp" => "2025-01-01T03:27:00Z", "value" => 94.0}
             ]
           }}

        String.contains?(query, "in:events") and String.contains?(query, "network-test") ->
          finding = %{
            "type" => "anomaly",
            "device_id" => "node.example",
            "if_index" => 8,
            "metric_name" => "network.bytes_sent",
            "metric_class" => "sysmon.network"
          }

          row = %{
            "id" => "network-test",
            "unmapped" => %{"source_identity" => %{"agent_id" => "collector-example"}},
            "message" => "Network change",
            "time" => "2025-01-01T03:27:00Z",
            "metadata" => %{"detection_finding" => finding}
          }

          {:ok, %{"results" => [row]}}

        query == ~s|in:devices hostname:"node.example" agent_id:"collector-example" limit:2| ->
          {:ok, %{"results" => [%{"uid" => "sr:example-network"}]}}

        String.starts_with?(query, ~s|in:devices hostname:"node.example"|) ->
          {:ok, %{"results" => [%{"uid" => "sr:other"}, %{"uid" => "sr:example-network"}]}}

        String.contains?(
          query,
          ~s|device_id:"sr:example-network" metric_type:"sysmon.network" metric_name:"network.bytes_sent" if_index:8 time:[|
        ) and
            String.contains?(query, "bucket:1m agg:rate") ->
          {:ok,
           %{
             "results" => [
               %{"timestamp" => "2025-01-01T03:26:00Z", "value" => 820.0},
               %{"timestamp" => "2025-01-01T03:27:00Z", "value" => 155.0}
             ]
           }}

        String.contains?(query, "in:logs") ->
          {:ok, %{"results" => [], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:snmp_metrics") ->
          {:ok, %{"results" => snmp_metric_rows(), "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "stateful-fired-1") ->
          {:ok, %{"results" => [stateful_fired_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "no-device") ->
          {:ok, %{"results" => [non_device_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "dns-rpz-1") ->
          {:ok, %{"results" => [dns_rpz_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "snmp-anomaly-1") ->
          {:ok, %{"results" => [snmp_anomaly_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "capacity-forecast-1") ->
          {:ok, %{"results" => [capacity_forecast_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "horizon-bgp-pathsense-1") ->
          {:ok, %{"results" => [horizon_bgp_pathsense_event()], "pagination" => %{}, "error" => nil}}

        String.contains?(query, "in:events") and String.contains?(query, "horizon-bgp-no-pathsense-1") ->
          {:ok, %{"results" => [horizon_bgp_no_pathsense_event()], "pagination" => %{}, "error" => nil}}

        # === Horizon PathSense E2E Tests ===
        String.contains?(query, "in:events") and String.contains?(query, "horizon-bgp-") ->
          {:ok,
           %{
             "results" => [horizon_bgp_event(query)],
             "pagination" => %{},
             "error" => nil
           }}

        String.contains?(query, "in:events") ->
          {:ok, %{"results" => [proxmox_event()], "pagination" => %{}, "error" => nil}}

        true ->
          {:ok, %{"results" => [], "pagination" => %{}, "error" => nil}}
      end
    end

    def query(_query, _opts), do: {:error, :invalid_query}

    def event_fixture("stateful-fired-1"), do: stateful_fired_event()
    def event_fixture("no-device"), do: non_device_event()
    def event_fixture("dns-rpz-1"), do: dns_rpz_event()
    def event_fixture("snmp-anomaly-1"), do: snmp_anomaly_event()
    def event_fixture("capacity-forecast-1"), do: capacity_forecast_event()
    def event_fixture(_id), do: proxmox_event()

    @impl true
    def query_request(%{"query" => query}) when is_binary(query), do: query(query, %{})
    def query_request(_payload), do: {:error, :invalid_request}

    defp proxmox_event do
      %{
        "id" => "00000000-0000-0000-0000-0000000009a1",
        "time" => "2026-07-04T12:00:00Z",
        "updated_at" => "2026-07-04T12:30:00Z",
        "severity" => "Critical",
        "log_provider" => "serviceradar-plugin",
        "message" => "Proxmox guest memory bottleneck 95%",
        "device" => %{"uid" => @device_uid},
        "raw_data" => %{
          "event_time" => "2026-07-04T12:01:00Z",
          "observed_at" => "2026-07-04T12:02:00Z",
          "created_at" => "2026-07-04T12:03:00Z",
          "expires_at" => "2026-07-04T12:04:00Z",
          "timestamp" => "2026-07-04T12:07:00Z",
          "logged_time" => "2026-07-04T12:06:30",
          "note" => "2026-07-04T12:06:00Z"
        },
        "metadata" => %{
          "logged_time" => "2026-07-04T12:05:00Z",
          "service_radar" => %{
            "plugin_id" => "proxmox-inventory",
            "signal_schema" => %{
              "producer_id" => "proxmox-inventory",
              "producer_version" => "0.1.1",
              "schema_id" => "com.carverauto.proxmox.resource_event",
              "schema_version" => "1.0.0"
            }
          }
        },
        "unmapped" => %{
          "condition_key" => "proxmox:guest_memory:#{@device_uid}:qemu:116"
        }
      }
    end

    # What the stateful alert engine recorded before it carried a device: an empty
    # device object, with the device and the triggering event only in diagnostics.
    defp stateful_fired_event do
      %{
        "id" => "stateful-fired-1",
        "time" => "2026-07-04T12:00:00Z",
        "severity" => "Medium",
        "log_provider" => "serviceradar.core",
        "log_name" => "alert.health.causal_prediction",
        "message" => "Causal prediction finding detected",
        "device" => %{},
        "metadata" => %{
          "serviceradar" => %{
            "stateful_rule" => true,
            "diagnostics" => %{
              "group_values" => %{"device" => @device_uid},
              "source" => %{
                "source_signal" => "event",
                "source_event_id" => @triggering_event_id
              }
            }
          }
        },
        "unmapped" => %{"rule_name" => "causal_prediction_health_finding"}
      }
    end

    defp non_device_event do
      %{
        "id" => "no-device",
        "time" => "2026-07-04T12:00:00Z",
        "severity" => "Info",
        "log_provider" => "ns03",
        "message" => "RPZ blocked suspicious.example",
        "unmapped" => %{"condition_key" => "powerdns:rpz:suspicious.example"}
      }
    end

    defp dns_rpz_event do
      %{
        "id" => "dns-rpz-1",
        "time" => "2026-07-04T12:00:00Z",
        "severity" => "Medium",
        "log_provider" => "ns03",
        "message" => "PowerDNS RPZ NXDOMAIN match for malware.example",
        "src_endpoint" => %{
          "ip" => "192.0.2.10",
          "port" => 43_244
        },
        "dst_endpoint" => %{
          "ip" => "198.51.100.53",
          "port" => 53
        },
        "metadata" => %{
          "service_radar" => %{
            "signal_schema" => %{
              "producer_id" => "powerdns",
              "producer_version" => "0.1.7",
              "schema_id" => "com.carverauto.powerdns.dns_activity",
              "schema_version" => "1.0.0"
            }
          }
        },
        "unmapped" => %{"condition_key" => "powerdns:rpz:malware.example"}
      }
    end

    defp snmp_anomaly_event do
      series_key =
        Enum.join(
          [
            "v2",
            component("partition", "demo"),
            component("class", "snmp"),
            component("family", "interface"),
            component("identity", @device_uid),
            component("if_index", "4"),
            component("metric", "ifHCInOctets"),
            tag_component("label", "Gi0/1")
          ],
          ":"
        )

      %{
        "id" => "snmp-anomaly-1",
        "time" => "2026-07-04T12:00:00Z",
        "severity" => "High",
        "log_provider" => "anomaly_detection",
        "message" => "Anomalous SNMP interface traffic on Gi0/1",
        "metadata" => %{
          "service_radar" => %{"source_type" => "anomaly_detection"},
          "detection_finding" => %{
            "type" => "anomaly",
            "series_key" => series_key,
            "metric_name" => "ifHCInOctets",
            "metric_class" => "snmp/interface",
            "state" => "open",
            "score" => "4.2",
            "reason" => "rate spike above baseline"
          },
          "finding_info" => %{
            "title" => "SNMP interface rate anomaly",
            "uid" => "finding-snmp-1"
          }
        }
      }
    end

    defp capacity_forecast_event do
      %{
        "id" => "capacity-forecast-1",
        "time" => "2026-08-30T18:00:00Z",
        "severity" => "High",
        "log_provider" => "capacity_forecasting",
        "message" => "Disk capacity forecast",
        "unmapped" => %{
          "event_type" => "capacity_forecast",
          "capacity_forecast" => %{
            "resource_label" => "disk /data",
            "metric_name" => "disk_used_percent",
            "status" => "projected",
            "projected_exhaustion_at" => "2026-08-30T18:45:00Z"
          }
        }
      }
    end

    defp horizon_bgp_pathsense_event do
      %{
        "id" => "horizon-bgp-pathsense-1",
        "time" => "2026-12-03T16:05:00Z",
        "severity" => "Critical",
        "log_name" => "horizon.bgp_anomaly",
        "log_provider" => "horizon.bgp_anomalies",
        "message" => "BGP origin hijack detected for 198.51.100.0/24",
        "unmapped" => %{
          "event_id" => "horizon-bgp-pathsense-1",
          "kind" => "hijack",
          "level" => "critical",
          "covering_prefix" => "198.51.100.0/24",
          "origin_asn" => 64_512,
          "as_path" => [3356, 64_500, 64_512],
          "rpki_status" => "invalid",
          "caida_leak_inference" => "valley_free_violation",
          "pathsense_score" => 0.873412,
          "pathsense_band" => "unusual",
          "pathsense_model_date" => "20261203"
        }
      }
    end

    defp horizon_bgp_no_pathsense_event do
      %{
        "id" => "horizon-bgp-no-pathsense-1",
        "time" => "2026-12-03T16:05:00Z",
        "severity" => "Warning",
        "log_name" => "horizon.bgp_anomaly",
        "log_provider" => "horizon.bgp_anomalies",
        "message" => "BGP anomaly detected for 198.51.100.0/24",
        "unmapped" => %{
          "event_id" => "horizon-bgp-no-pathsense-1",
          "kind" => "anomaly",
          "level" => "warning",
          "covering_prefix" => "198.51.100.0/24",
          "origin_asn" => 64_512,
          "rpki_status" => "valid"
        }
      }
    end

    defp snmp_metric_rows do
      [
        %{
          "timestamp" => "2026-07-04T11:00:00Z",
          "metric_name" => "ifHCInOctets",
          "value" => 1000.0,
          "if_index" => 4,
          "device_id" => @device_uid
        },
        %{
          "timestamp" => "2026-07-04T12:00:00Z",
          "metric_name" => "ifHCInOctets",
          "value" => 9000.0,
          "if_index" => 4,
          "device_id" => @device_uid
        },
        %{
          "timestamp" => "2026-07-04T13:00:00Z",
          "metric_name" => "ifHCInOctets",
          "value" => 1200.0,
          "if_index" => 4,
          "device_id" => @device_uid
        }
      ]
    end

    defp component(name, value), do: "#{name}=#{hex(value)}"
    defp tag_component(name, value), do: "tag_#{hex(name)}=#{hex(value)}"
    defp hex(value), do: value |> to_string() |> Base.encode16(case: :lower)

    # === Horizon PathSense E2E Tests ===
    defp horizon_bgp_event(query) do
      cond do
        String.contains?(query, "horizon-bgp-hijack-1") ->
          bgp_anomaly_fixture("horizon-bgp-hijack-1", %{
            "kind" => "hijack",
            "level" => "critical",
            "covering_prefix" => "198.51.100.0/24",
            "origin_asn" => 64_512,
            "rpki_status" => "invalid",
            "pathsense_score" => 0.88,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          })

        String.contains?(query, "horizon-bgp-watchlist-ps-1") ->
          bgp_watchlist_fixture("horizon-bgp-watchlist-ps-1", %{
            "pathsense_score" => 0.72,
            "pathsense_band" => "unusual",
            "pathsense_model_date" => "20261203"
          })

        String.contains?(query, "horizon-bgp-watchlist-plain-1") ->
          bgp_watchlist_fixture("horizon-bgp-watchlist-plain-1", %{})

        String.contains?(query, "horizon-bgp-reference-1") ->
          bgp_anomaly_fixture("horizon-bgp-reference-1", %{
            "kind" => "flap",
            "level" => "info",
            "pathsense_score" => 0.0,
            "pathsense_band" => "reference",
            "pathsense_model_date" => "20261203"
          })

        String.contains?(query, "horizon-bgp-unscored-1") ->
          bgp_anomaly_fixture("horizon-bgp-unscored-1", %{
            "kind" => "withdrawal",
            "level" => "info",
            "pathsense_score" => nil,
            "pathsense_band" => "unscored",
            "pathsense_model_date" => "20261203"
          })

        String.contains?(query, "horizon-bgp-malformed-1") ->
          bgp_anomaly_fixture("horizon-bgp-malformed-1", %{
            "pathsense_score" => "NaN",
            "pathsense_band" => "uncalibrated",
            "pathsense_model_date" => "20261203"
          })

        String.contains?(query, "horizon-bgp-xss-1") ->
          bgp_anomaly_fixture("horizon-bgp-xss-1", %{
            "pathsense_score" => 0.91,
            "pathsense_band" => "<script>alert(1)</script>",
            "pathsense_model_date" => "20261203\" onclick=\"alert(1)"
          })

        true ->
          bgp_anomaly_fixture("horizon-bgp-default", %{})
      end
    end

    defp bgp_anomaly_fixture(id, unmapped_overrides) do
      %{
        "id" => id,
        "time" => "2026-12-03T16:05:00Z",
        "severity" => "Critical",
        "log_name" => "horizon.bgp_anomaly",
        "log_provider" => "horizon.bgp_anomalies",
        "message" => "Horizon BGP anomaly #{id}",
        "unmapped" =>
          Map.merge(
            %{
              "event_id" => id,
              "kind" => "hijack",
              "level" => "critical",
              "covering_prefix" => "198.51.100.0/24",
              "origin_asn" => 64_512,
              "as_path" => [64_500, 64_512]
            },
            unmapped_overrides
          )
      }
    end

    defp bgp_watchlist_fixture(id, unmapped_overrides) do
      %{
        "id" => id,
        "time" => "2026-12-03T16:10:00Z",
        "severity" => "Medium",
        "log_name" => "horizon.bgp_watchlist",
        "log_provider" => "horizon.bgp_watchlist",
        "message" => "Horizon BGP watchlist match #{id}",
        "unmapped" =>
          Map.merge(
            %{
              "event_id" => id,
              "watchlist_id" => "wl-edge-1",
              "label" => "Prod Edge Prefix",
              "level" => "warning",
              "event_type" => "origin_change",
              "watched_prefix" => "203.0.113.0/24",
              "observed_prefix" => "203.0.113.0/24",
              "observed_origin_asn" => 64_555,
              "observed_as_path" => [64_501, 64_555]
            },
            unmapped_overrides
          )
      }
    end
  end
end
