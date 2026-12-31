defmodule ServiceRadarWebNGWeb.Settings.NotificationSnmpDisplayTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Components.Deliveries
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Routes
  alias ServiceRadarWebNGWeb.Settings.NotificationsLive.Index.Silences
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Data
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.ProfilesPanel

  @moduletag :db_free

  @trap "1.3.6.1.6.3.1.1.5.3"
  @state "1.3.6.1.2.1.2.2.1.8.21"
  @id "00000000-0000-4000-8000-000000000071"
  @raw "#{@trap} from 192.0.2.24: <uplink>"
  @name "linkDown from 192.0.2.24: <uplink>"
  @matcher %{"field" => "alert.title", "equals" => @raw}

  defp lookup(@trap), do: {:ok, %{module: "IF-MIB", name: "linkDown", instance: []}}
  defp lookup(@state), do: {:ok, %{module: "IF-MIB", name: "ifOperStatus", instance: [21]}}
  defp lookup(_oid), do: {:ok, nil}

  defp select(html, css), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(css)

  defp text(html, css), do: html |> select(css) |> LazyHTML.text() |> String.trim()

  test "the delivery log resolves the title from the snapshot and keeps the ID and escaped original" do
    delivery = %{alert_snapshot: %{"title" => @raw, "severity" => "critical"}, alert_id: @id}
    html = render_component(&Deliveries.delivery_alert/1, delivery: delivery, lookup: &lookup/1)
    assert text(html, "div:first-child") == @name
    assert LazyHTML.attribute(select(html, "div:first-child"), "title") == [@raw]
    assert html =~ @id
    refute html =~ "<uplink>"
  end

  test "the log preserves operator titles, unknown traps and missing snapshots without a misleading tooltip" do
    for {snapshot, expected} <- [
          {%{title: "Manual note #{@raw}"}, "Manual note #{@raw}"},
          {%{"title" => "1.3.6.1.4.1.32473.0 from 192.0.2.8"}, "1.3.6.1.4.1.32473.0 from 192.0.2.8"},
          {nil, "(no snapshot)"}
        ] do
      delivery = %{alert_snapshot: snapshot, alert_id: nil}
      html = render_component(&Deliveries.delivery_alert/1, delivery: delivery, lookup: &lookup/1)
      title = select(html, "div:first-child")
      assert title |> LazyHTML.text() |> String.trim() == expected
      assert LazyHTML.attribute(title, "title") == []
      assert html =~ "alert no longer available"
    end
  end

  test "the route preview evaluates the numeric title but shows its name and original" do
    route = %{
      id: @id,
      name: "Uplink route",
      priority: 2,
      enabled: true,
      continue: false,
      match_expression: @matcher,
      escalation_policy_id: @id,
      schedule_id: nil,
      dedupe_key_template: nil
    }

    preview = Routes.preview(%{title: @raw}, [route], &lookup/1)
    html = render_component(&Components.routing_preview/1, preview: preview)
    assert LazyHTML.text(select(html, "ol li")) =~ "Matched - evaluation stops here"
    assert LazyHTML.text(select(html, "p")) =~ @name
    assert LazyHTML.attribute(select(html, "p"), "title") == [@raw]
  end

  test "the silence preview names only alerts matched against their stored titles" do
    preview = Silences.preview(@matcher, [%{title: @raw}, %{title: @name}], &lookup/1)
    form = %{Silences.blank_silence_form() | preview: preview}
    html = render_component(&Components.silence_editor/1, form: form)
    assert html =~ "match 1 of the 2 most recent active alerts"
    assert text(html, "ul li") == @name
    assert LazyHTML.attribute(select(html, "ul li"), "title") == [@raw]
  end

  test "profile conflict tooltip names the conflicting object while retaining the compiler explanation" do
    profile = %{
      id: @id,
      name: "Synthetic interfaces",
      enabled: true,
      is_default: true,
      description: nil,
      poll_interval: 60
    }

    oids = [%{oid: @state, name: "port_state"}, %{oid: "." <> @state, name: "link_state"}]
    conflicts = Data.profile_oid_conflicts([{profile, oids}], &lookup/1)
    html = render_component(&ProfilesPanel.profiles_panel/1, profiles: [profile], profile_oid_conflicts: conflicts)
    assert [message] = LazyHTML.attribute(select(html, "#snmp-profile-#{@id}-oid-conflict"), "title")
    assert String.starts_with?(message, "IF-MIB::ifOperStatus.21")
    assert message =~ "OID .#{@state} has conflicting definitions"
    assert message =~ "port_state"
    assert message =~ "link_state"
  end
end
