defmodule ServiceRadar.Plugins.AddonRequirementsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonRequirements
  alias ServiceRadar.Plugins.AddonRolloutArtifact

  describe "agent_capabilities/1" do
    test "a package that declares devices also needs the addon_devices capability" do
      requires = %{"agent_capabilities" => ["record-relay:v1"], "devices" => ["/dev/tpmrm0"]}

      assert AddonRequirements.agent_capabilities(requires) ==
               {:ok, ["record-relay:v1", "addon_devices"]}
    end

    test "a package without devices needs only what it declares" do
      assert AddonRequirements.agent_capabilities(%{"agent_capabilities" => ["x"]}) ==
               {:ok, ["x"]}

      assert AddonRequirements.agent_capabilities(%{"devices" => [" "]}) == {:ok, []}
      assert AddonRequirements.agent_capabilities(nil) == {:ok, []}
    end

    test "a malformed requirement makes the package unplaceable" do
      for requires <- [
            %{"agent_capabilities" => "record-relay:v1"},
            %{"agent_capabilities" => [:record_relay]},
            %{"devices" => nil},
            %{"devices" => ["dev/tpmrm0"]}
          ] do
        assert AddonRequirements.agent_capabilities(requires) == :error, inspect(requires)
      end
    end
  end

  describe "devices/1" do
    test "keeps non-blank paths verbatim and refuses malformed values" do
      assert AddonRequirements.devices(%{}) == {:ok, []}

      assert AddonRequirements.devices(%{"devices" => ["/dev/tpmrm0 ", ""]}) ==
               {:ok, ["/dev/tpmrm0 "]}

      for value <- [nil, "/dev/tpmrm0", ["dev/tpmrm0"], [%{"path" => "/dev/tpmrm0"}]] do
        assert AddonRequirements.devices(%{"devices" => value}) == :error, inspect(value)
      end
    end
  end

  test "rollout selection skips an agent that cannot receive a device grant" do
    package = %AddonPackage{
      addon_id: "ref-device",
      version: "1.0.0",
      delivery: :pushed_artifact,
      supervision: :agent_sidecar,
      requires: %{"platforms" => ["linux"], "devices" => ["/dev/tpmrm0"]},
      artifacts: %{
        "linux/amd64" => %{"object_key" => "native-addons/ref-device.tar.gz", "sha256" => "ab"}
      }
    }

    agent = %{os: "linux", arch: "amd64", version: "1.5.0", capabilities: []}

    assert AddonRolloutArtifact.incompatibility(package, agent) ==
             "missing_required_agent_capability"

    refute AddonRolloutArtifact.incompatibility(package, %{
             agent
             | capabilities: ["addon_devices"]
           }) ==
             "missing_required_agent_capability"
  end

  test "rollout selection skips every agent for a package with malformed requirements" do
    agent = %{os: "linux", arch: "amd64", version: "1.5.0", capabilities: ["addon_devices", "x"]}

    for requires <- [%{"devices" => nil}, %{"agent_capabilities" => "x"}] do
      package = %AddonPackage{
        addon_id: "ref-device",
        version: "1.0.0",
        delivery: :pushed_artifact,
        supervision: :agent_sidecar,
        requires: Map.put(requires, "platforms", ["linux"]),
        artifacts: %{
          "linux/amd64" => %{"object_key" => "native-addons/ref-device.tar.gz", "sha256" => "ab"}
        }
      }

      assert AddonRolloutArtifact.incompatibility(package, agent) ==
               "invalid_package_requirements",
             inspect(requires)
    end
  end
end
