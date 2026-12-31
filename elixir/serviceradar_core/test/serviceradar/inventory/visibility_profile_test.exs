defmodule ServiceRadar.Inventory.VisibilityProfileTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.VisibilityProfile

  @tag :visibility
  test "allows DPI, flow attribution, and process snapshot fields" do
    attrs = %{
      name: "Phase 3 Visibility Fields",
      target_query: "in:devices",
      capture_interfaces: ["eth0"],
      dpi: %{"enabled" => true},
      flow_attribution: %{"tcp" => true, "udp" => true, "quic" => false},
      process_snapshot_interval_s: 60
    }

    changeset = Ash.Changeset.for_create(VisibilityProfile, :create, attrs)

    assert changeset.valid?
  end

  @tag :visibility
  test "accepts valid optional capture_mode values and preserves wildcard rejection" do
    for mode <- [:hypervisor_bridge, :span_mirror, :host_local, nil] do
      changeset =
        Ash.Changeset.for_create(VisibilityProfile, :create, %{
          name: "Mode #{inspect(mode)}",
          target_query: "in:devices",
          capture_interfaces: ["vmbr0"],
          capture_mode: mode
        })

      assert changeset.valid?
    end

    invalid_mode =
      Ash.Changeset.for_create(VisibilityProfile, :create, %{
        name: "Invalid Mode",
        target_query: "in:devices",
        capture_interfaces: ["vmbr0"],
        capture_mode: :promiscuous_all
      })

    refute invalid_mode.valid?

    wildcard =
      Ash.Changeset.for_create(VisibilityProfile, :create, %{
        name: "Wildcard Interfaces",
        target_query: "in:devices",
        capture_interfaces: ["any"],
        capture_mode: :hypervisor_bridge
      })

    refute wildcard.valid?
  end
end
