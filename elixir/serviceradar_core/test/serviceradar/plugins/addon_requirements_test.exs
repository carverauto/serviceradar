defmodule ServiceRadar.Plugins.AddonRequirementsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonRequirements
  alias ServiceRadar.Plugins.AddonRolloutArtifact

  describe "agent_capabilities/1" do
    test "a package that declares devices also needs the addon_devices capability" do
      requires = %{"agent_capabilities" => ["record-relay:v1"], "devices" => ["/dev/tpmrm0"]}

      assert AddonRequirements.agent_capabilities(requires) == [
               "record-relay:v1",
               "addon_devices"
             ]
    end

    test "a package without devices needs only what it declares" do
      assert AddonRequirements.agent_capabilities(%{"agent_capabilities" => ["x"]}) == ["x"]
      assert AddonRequirements.agent_capabilities(%{"devices" => [" "]}) == []
      assert AddonRequirements.agent_capabilities(nil) == []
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
end
