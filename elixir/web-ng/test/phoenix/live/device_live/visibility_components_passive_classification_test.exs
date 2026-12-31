defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponentsPassiveClassificationTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Topology.BitmapSource
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents
  alias ServiceRadarWebNGWeb.Settings.VisibilityProfilesLive.FormState

  @moduletag :db_free

  test "renders passive classification summary, protocols, and conflict indicator" do
    device_row = %{
      "uid" => "dev-synthetic-plc",
      "vendor_name" => "Acme Controls",
      "model" => "PLC-100",
      "metadata" => %{
        "device_class" => "plc",
        "purdue_level" => 1,
        "firmware_version" => "4.2.1",
        "classification_confidence" => 65,
        "classification_pack_version" => "2026.12.1",
        "observed_protocols" => ["ethernet_ip", "modbus_tcp"],
        "classification_evidence" => [
          %{
            "family" => "ot_identity",
            "rule_id" => "ot-modbus-plc",
            "weight" => 90,
            "asset_class" => "plc",
            "disagreement" => false
          },
          %{
            "family" => "snmp",
            "rule_id" => "snmp-switch",
            "weight" => 80,
            "asset_class" => "network_switch",
            "disagreement" => true
          }
        ]
      }
    }

    html = render_component(&VisibilityComponents.network_visibility_section/1, device_row: device_row)

    assert html =~ "passive-classification-summary"
    assert html =~ "plc"
    assert html =~ "Purdue L1"
    assert html =~ "4.2.1"
    assert html =~ "Confidence 65%"
    assert html =~ "Pack 2026.12.1"
    assert html =~ "modbus_tcp"
    assert html =~ "ethernet_ip"
    assert html =~ "Evidence conflict"
    assert html =~ "ot_identity"
    assert html =~ "snmp-switch"
  end

  test "marks passive classification and decision chain as overridden when higher-authority type disagrees" do
    base_device = %{
      "uid" => "dev-synthetic-router",
      "type" => "Router",
      "metadata" => %{
        "device_role" => "router",
        "device_class" => "printer",
        "classification_confidence" => 82,
        "classification_chain" => %{
          "rule_pack_version" => "2026.12.1",
          "confidence_tier" => "medium",
          "winning_family" => "mdns",
          "winning_rule_id" => "mdns-service-printer",
          "signals" => [
            %{
              "family" => "mdns",
              "signal" => "mdns_services_contains",
              "value" => "_ipp._tcp,_airplay._tcp,_hap._tcp",
              "authority_weight" => 0.75,
              "confidence" => 0.82,
              "selected" => true
            }
          ]
        }
      }
    }

    with_provenance =
      Map.put(base_device, "attribute_provenance", %{
        "type" => %{"source" => "mapper", "strength" => 3}
      })

    html =
      render_component(&VisibilityComponents.network_visibility_section/1,
        device_row: with_provenance
      )

    assert html =~ "Overridden by Mapper (Router)"
    assert html =~ "Passive guess: mdns"
    assert html =~ "Overridden"
    refute html =~ ">Winning<"

    srql_shape = Map.put(base_device, "discovery_sources", ["mapper", "netprobe-mdns"])

    srql_html =
      render_component(&VisibilityComponents.network_visibility_section/1,
        device_row: srql_shape
      )

    assert srql_html =~ "Overridden by Mapper (Router)"
    assert srql_html =~ "Overridden"
    refute srql_html =~ ">Winning<"

    low_strength =
      Map.put(base_device, "attribute_provenance", %{
        "type" => %{"source" => "netprobe-mdns", "strength" => 2}
      })

    low_html =
      render_component(&VisibilityComponents.network_visibility_section/1,
        device_row: low_strength
      )

    refute low_html =~ "Overridden by"
    assert low_html =~ "Winning"

    agreeing = Map.put(with_provenance, "type", "Printer")

    agreeing_html =
      render_component(&VisibilityComponents.network_visibility_section/1,
        device_row: agreeing
      )

    refute agreeing_html =~ "Overridden by"
    assert agreeing_html =~ "Winning"
  end

  test "VisibilityProfiles FormState defaults OT dissectors, host creation, and capture flags to false" do
    form = FormState.default_form()

    assert form["dpi"]["allow_passive_host_creation"] == "false"
    assert form["dpi"]["max_events_per_sec"] == "0"
    assert form["dpi"]["cpu_budget_pct"] == "0"

    for flag <- FormState.capture_flag_keys() do
      assert form["dpi"]["capture"][flag] == "false"
    end

    for proto <- FormState.ot_dpi_protocols() do
      assert form["dpi"]["protocols"][proto] == "false"
    end
  end

  test "BitmapSource advertises additive asset_class facet while preserving numeric device_class" do
    assert {:ok, facets} = BitmapSource.supported_facets(:device)
    assert "device_class" in facets
    assert "asset_class" in facets

    assert {:ok, descriptor} = BitmapSource.query_descriptor()
    facet_keys = Enum.map(descriptor.facets, & &1.key)
    assert "device_class" in facet_keys
    assert "asset_class" in facet_keys
  end
end
