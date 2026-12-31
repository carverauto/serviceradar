defmodule ServiceRadarWebNGWeb.EventLive.PromotedTrapDisplayTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadar.SNMP.MibTranslator
  alias ServiceRadarWebNGWeb.AlertLive.Show.Header, as: AlertHeader
  alias ServiceRadarWebNGWeb.AlertLive.Show.Incident
  alias ServiceRadarWebNGWeb.DeviceLive.AllMetadataComponents
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents
  alias ServiceRadarWebNGWeb.EventLive.Show.Header, as: EventHeader
  alias ServiceRadarWebNGWeb.LogLive.Index
  alias ServiceRadarWebNGWeb.Settings.DeviceEnrichmentRulesLive.Fields
  alias ServiceRadarWebNGWeb.SnmpDisplay

  @moduletag :db_free

  @id "00000000-0000-4000-8000-000000000022"
  @trap "1.3.6.1.6.3.1.1.5.3"
  @state "1.3.6.1.2.1.2.2.1.8.27"
  @object "1.3.6.1.4.1.32473.9"
  @source "192.0.2.19"
  @message "#{@trap} from #{@source}"
  @display "linkDown from #{@source}: ifOperStatus down (2)"

  defp lookup(@trap), do: {:ok, %{name: "linkDown", module: "IF-MIB", instance: []}}
  defp lookup(@state), do: {:ok, %{name: "ifOperStatus", module: "IF-MIB", instance: [27], enumerations: [{2, "down"}]}}
  defp lookup(@object), do: {:ok, %{name: "sampleSwitch", module: "SAMPLE-MIB", instance: []}}
  defp lookup(_), do: {:ok, nil}

  defp attributes do
    %{
      "source_ip" => @source,
      "snmp" => %{
        "trap" => %{"oid" => @trap},
        "varbinds" => [%{"oid" => @state, "value" => "INTEGER: 2"}]
      }
    }
  end

  defp text(html, selector) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()
  end

  test "the log list and promoted event list show the same resolved trap and enum value" do
    attrs = attributes()
    log = %{"id" => @id, "attributes" => attrs, "source_ip" => @source, "body" => @message}
    [translated] = MibTranslator.translate_logs([log], lookup: &lookup/1)

    logs = render_component(&Index.logs_table/1, id: "logs", logs: [{"sample-log", translated}], timezone: "Etc/UTC")
    assert text(logs, "#sample-log td:last-child") == @display

    event = %{"id" => @id, "message" => @message, "short_message" => @message, "unmapped" => %{"log_attributes" => attrs}}
    shown = SnmpDisplay.event(event, &lookup/1)
    events = render_component(&Index.events_table/1, id: "events", events: [{"sample-event", shown}], timezone: "Etc/UTC")
    assert text(events, "#sample-event td:last-child") == @display
    assert shown["unmapped"] == event["unmapped"]
    assert shown == SnmpDisplay.event(shown, &lookup/1)
  end

  test "the event detail shows names first and keeps the stored line and rule text available" do
    for unmapped <- [
          Jason.encode!(%{"log_attributes" => attributes()}),
          %{"log_attributes" => Jason.encode!(attributes())}
        ] do
      raw = %{
        "message" => @message,
        "finding_title" => "Watch circuit state",
        "unmapped" => unmapped
      }

      shown = SnmpDisplay.event(raw, &lookup/1)
      assert shown["finding_title"] == raw["finding_title"]
      assert shown["unmapped"] == raw["unmapped"]
      header = render_component(&EventHeader.event_detail_header/1, event: shown, event_id: @id)
      assert text(header, "h1") == @display

      hero = render_component(&EventHeader.event_message_hero/1, event: shown, stored: raw["message"])
      assert hero =~ @display
      assert text(hero, "#event-stored-message") == @message
    end
  end

  test "the alert's projected title and description leave the action payload numeric" do
    title = @message
    raw = %{"title" => title, "description" => @message <> ": sample circuit"}
    shown = SnmpDisplay.alert(raw, &lookup/1)

    header = render_component(&AlertHeader.alert_detail_header/1, alert: shown, stored: raw, alert_id: @id)
    assert text(header, "h1") == "linkDown from #{@source}"
    assert header |> LazyHTML.from_fragment() |> LazyHTML.query("h1") |> LazyHTML.attribute("title") == [title]

    hero = render_component(&Incident.alert_message_hero/1, alert: shown, stored: raw["description"])
    assert text(hero, "p:first-child") == "linkDown from #{@source}: sample circuit"
    assert text(hero, "#alert-stored-description") == raw["description"]
    assert SnmpDisplay.alert(%{"title" => "Custom", "description" => @message}, &lookup/1)["title"] == "Custom"
  end

  test "unrelated and unresolved titles survive the projection" do
    for message <- [
          "Release 2.4.1.3.8 from #{@source}",
          "192.0.2.1 from #{@source}",
          "Device #{@trap} failed",
          "#{@trap} from maintenance queue",
          "#{@trap} from maintenance",
          "#{@trap} from #{@source} during maintenance",
          nil
        ] do
      assert SnmpDisplay.line(message, fn _ -> flunk("unexpected catalog lookup") end) == message
    end

    assert SnmpDisplay.line(@message, fn _ -> {:error, :unavailable} end) == @message
    assert SnmpDisplay.line("1.3.6.1.4.1.32473.300 from #{@source}", &lookup/1) == "1.3.6.1.4.1.32473.300 from #{@source}"
    assert SnmpDisplay.line("SNMP trap .#{@trap} from #{@source}", &lookup/1) == "linkDown from #{@source}"
    assert SnmpDisplay.line("#{@trap} from 2001:db8::19", &lookup/1) == "linkDown from 2001:db8::19"

    assert SnmpDisplay.line("#{@trap} from 2001:db8::19: sample circuit", &lookup/1) ==
             "linkDown from 2001:db8::19: sample circuit"

    for custom <- [
          "Switch state changed",
          "#{@trap} from maintenance queue",
          "#{@trap} from #{@source} during maintenance",
          "#{@trap} from 198.51.100.7"
        ] do
      event = %{"message" => custom, "unmapped" => %{"log_attributes" => attributes()}}
      assert SnmpDisplay.event(event, &lookup/1)["message"] == custom
    end

    mismatched_oid_attrs = put_in(attributes(), ["snmp", "trap", "oid"], "1.3.6.1.6.3.1.1.5.4")

    assert SnmpDisplay.event(
             %{"message" => @message, "unmapped" => %{"log_attributes" => mismatched_oid_attrs}},
             &lookup/1
           )["message"] == @message
  end

  test "promotion keeps the operator's suffix even when the trap OID and source agree" do
    message = @message <> ": planned maintenance"

    for body <- [nil, @message, @message <> ": #{@state} INTEGER: 2"] do
      event = %{
        "message" => message,
        "short_message" => message,
        "finding_title" => message,
        "raw_data" => body,
        "unmapped" => %{"log_attributes" => attributes()}
      }

      assert SnmpDisplay.event(event, &lookup/1) == event
    end
  end

  test "a stored trap summary still resolves varbinds after SRQL trims the message" do
    message = @message <> ": #{@state} INTEGER: 2"

    for body <- [message, "  #{message}\n"] do
      event = %{"message" => message, "raw_data" => body, "unmapped" => %{"log_attributes" => attributes()}}
      assert %{"message" => @display, "raw_data" => ^body} = SnmpDisplay.event(event, &lookup/1)
    end
  end

  test "prefix-matched trap events preserve distinct unmatched OID suffixes" do
    prefix_lookup = fn
      "1.3.6.1.4.1.32473.9" -> {:ok, %{name: "sampleVendor", module: "SAMPLE-MIB", exact: false, instance: [9]}}
      "1.3.6.1.4.1.32473.10" -> {:ok, %{name: "sampleVendor", module: "SAMPLE-MIB", exact: false, instance: [10]}}
      oid -> lookup(oid)
    end

    for suffix <- [9, 10] do
      oid = "1.3.6.1.4.1.32473.#{suffix}"
      attrs = put_in(attributes(), ["snmp", "trap", "oid"], oid)
      event = %{"message" => "#{oid} from #{@source}", "unmapped" => %{"log_attributes" => attrs}}

      assert SnmpDisplay.event(event, prefix_lookup)["message"] ==
               "sampleVendor.#{suffix} from #{@source}: ifOperStatus down (2)"

      assert SnmpDisplay.line("#{oid} from #{@source}", prefix_lookup) ==
               "sampleVendor.#{suffix} from #{@source}"
    end
  end

  test "Object ID renders the catalog name before the exact device identifier and keeps metadata raw" do
    value = "." <> @object

    html =
      render_component(&VisibilityComponents.metadata_kv/1,
        label: "Object ID",
        value: value,
        oid: true,
        oid_name: SnmpDisplay.object_name(value, &lookup/1)
      )

    assert text(html, "[data-role=snmp-name]") == "SAMPLE-MIB::sampleSwitch"
    assert text(html, "[data-role=snmp-name] + code") == value
    assert SnmpDisplay.object_name(@state, &lookup/1) == "IF-MIB::ifOperStatus.27"

    metadata = %{"sys_object_id" => value}

    doc =
      (&AllMetadataComponents.all_metadata_section/1)
      |> render_component(device_row: %{"metadata" => metadata})
      |> LazyHTML.from_fragment()

    assert [payload] = doc |> LazyHTML.query("#device-all-metadata-body") |> LazyHTML.attribute("data-metadata-json")
    assert Jason.decode!(payload) == metadata
  end

  test "ALL and ANY enrichment fields annotate known prefixes without modifying filter text" do
    raw = ".#{@object}., 1.3.6.1.4.1.32473.12"
    params = %{"all_sys_object_id_prefixes" => raw, "any_sys_object_id_prefixes" => @state, "all_hostname" => @trap}
    form = Phoenix.Component.to_form(Map.merge(Fields.default_rule_form(), params), as: :rule)

    html =
      render_component(&Fields.editor/1,
        rule_form: form,
        show_rule_editor: true,
        prefixes: Fields.oid_prefixes(form, &lookup/1)
      )

    assert text(html, "#rule-all_sys_object_id_prefixes-names [data-role=snmp-name]") == "SAMPLE-MIB::sampleSwitch"
    assert text(html, "#rule-all_sys_object_id_prefixes-names li:first-child code") == ".#{@object}."
    assert text(html, "#rule-all_sys_object_id_prefixes-names li:last-child code") == "1.3.6.1.4.1.32473.12"
    assert text(html, "#rule-any_sys_object_id_prefixes-names [data-role=snmp-name]") == "IF-MIB::ifOperStatus.27"

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("input[name='rule[all_sys_object_id_prefixes]']")
           |> LazyHTML.attribute("value") == [raw]

    refute html =~ "linkDown"
  end
end
