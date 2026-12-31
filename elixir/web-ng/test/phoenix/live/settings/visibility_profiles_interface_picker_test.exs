defmodule ServiceRadarWebNGWeb.Settings.VisibilityProfilesInterfacePickerTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Settings.VisibilityProfilesLive.Components
  alias ServiceRadarWebNGWeb.Settings.VisibilityProfilesLive.FormState

  @moduletag :db_free

  test "groups reported interfaces by kind and highlights bridges such as vmbr0" do
    reported = [
      %{name: "ens18", kind: "physical", agents: ["agent-pve-01"]},
      %{name: "vmbr0", kind: "bridge", agents: ["agent-pve-01"]},
      %{name: "vlan10", kind: "vlan", agents: ["agent-pve-01"]},
      %{name: "bond0", kind: "bond", agents: ["agent-pve-01"]}
    ]

    grouped = FormState.group_reported_interfaces(reported)
    assert Enum.map(grouped, &elem(&1, 0)) == ["bridge", "physical", "vlan", "bond"]

    form = Map.put(FormState.default_form(), "capture_mode", "hypervisor_bridge")

    html =
      render_component(&Components.profile_form/1,
        form: form,
        errors: [],
        show_form: :new_profile,
        builder: %{"filters" => []},
        reported_interfaces: reported
      )

    assert html =~ "reported-interfaces-picker"
    assert html =~ "Recommended for hypervisor east-west"
    assert html =~ "iface-chip-vmbr0"
    assert html =~ "iface-chip-ens18"
    assert html =~ "capture-mode-guidance"
    assert html =~ "visibility-capture-mode"
    assert html =~ "Hypervisor Bridge"
    assert html =~ "Switch SPAN / Mirror"
  end

  test "rejects any and wildcard capture interfaces" do
    base = Map.put(FormState.default_form(), "name", "Bridge Profile")

    assert "Capture interfaces cannot use any or wildcards" in FormState.validate_form(
             Map.put(base, "capture_interfaces", "any")
           )

    assert "Capture interfaces cannot use any or wildcards" in FormState.validate_form(
             Map.put(base, "capture_interfaces", "eth*")
           )

    assert FormState.validate_form(Map.put(base, "capture_interfaces", "vmbr0\nens18")) == []
  end

  test "toggle_interface adds and removes interfaces cleanly and maps capture_mode" do
    assert FormState.toggle_interface("", "vmbr0") == "vmbr0"
    assert FormState.toggle_interface("vmbr0", "ens18") == "vmbr0\nens18"
    assert FormState.toggle_interface("vmbr0\nens18", "vmbr0") == "ens18"

    form =
      FormState.default_form()
      |> Map.put("name", "PVE Bridge")
      |> Map.put("capture_interfaces", "vmbr0")
      |> Map.put("capture_mode", "hypervisor_bridge")

    attrs = FormState.form_attrs(form)
    assert attrs.capture_mode == :hypervisor_bridge
    assert attrs.capture_interfaces == ["vmbr0"]
  end

  test "profiles_panel includes View Fleet Coverage link to /security/visibility" do
    html =
      render_component(&Components.profiles_panel/1,
        profiles: [],
        can_write: true,
        can_delete: false
      )

    assert html =~ "View Fleet Coverage"
    assert html =~ "/security/visibility"
  end
end
