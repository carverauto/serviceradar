defmodule ServiceRadar.Plugins.AddonRequirementsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonRequirements
  alias ServiceRadar.Plugins.AddonRolloutArtifact

  describe "missing_agent_capabilities/2" do
    test "a package that declares devices also needs the addon_devices capability" do
      requires = %{"agent_capabilities" => ["record-relay:v1"], "devices" => ["/dev/tpmrm0"]}

      assert AddonRequirements.missing_agent_capabilities(requires, []) ==
               {:ok, ["record-relay:v1", "addon_devices"]}

      assert AddonRequirements.missing_agent_capabilities(requires, ["record-relay:v1"]) ==
               {:ok, ["addon_devices"]}

      assert AddonRequirements.missing_agent_capabilities(requires, [
               "addon_devices",
               "record-relay:v1"
             ]) == {:ok, []}
    end

    test "a package without devices needs only what it declares" do
      assert AddonRequirements.missing_agent_capabilities(%{"agent_capabilities" => ["x"]}, []) ==
               {:ok, ["x"]}

      assert AddonRequirements.missing_agent_capabilities(%{"devices" => [" "]}, []) == {:ok, []}
      assert AddonRequirements.missing_agent_capabilities(%{}, []) == {:ok, []}
      assert AddonRequirements.missing_agent_capabilities(nil, []) == {:ok, []}
    end

    test "a malformed requirement makes the package unplaceable on every agent" do
      for requires <- [
            %{"agent_capabilities" => nil},
            %{"agent_capabilities" => "record-relay:v1"},
            %{"agent_capabilities" => [:record_relay]},
            %{"devices" => nil},
            %{"devices" => ["dev/tpmrm0"]},
            %{"devices" => ["/dev/tpmrm0", "", "/dev/tpmrm0"]}
          ] do
        assert AddonRequirements.missing_agent_capabilities(requires, [
                 "addon_devices",
                 "record-relay:v1"
               ]) == {:error, :invalid_requirements},
               inspect(requires)
      end
    end
  end

  describe "devices/1" do
    test "keeps non-blank paths verbatim and refuses malformed values" do
      assert AddonRequirements.devices(%{}) == {:ok, []}

      assert AddonRequirements.devices(%{"devices" => ["/dev/tpmrm0 ", ""]}) ==
               {:ok, ["/dev/tpmrm0 "]}

      for value <- [
            nil,
            "/dev/tpmrm0",
            ["dev/tpmrm0"],
            [%{"path" => "/dev/tpmrm0"}],
            ["/dev/tpmrm0", " ", "/dev/tpmrm0"]
          ] do
        assert AddonRequirements.devices(%{"devices" => value}) == :error, inspect(value)
      end
    end
  end

  describe "devices_within?/2" do
    test "allows the approved devices or fewer and refuses any other device" do
      approved = %{"devices" => ["/dev/tpmrm0", "/run/pcscd/pcscd.comm"]}

      assert AddonRequirements.devices_within?(approved, approved)
      assert AddonRequirements.devices_within?(%{"devices" => ["/dev/tpmrm0"]}, approved)
      assert AddonRequirements.devices_within?(%{}, approved)
      assert AddonRequirements.devices_within?(%{}, nil)

      refute AddonRequirements.devices_within?(%{"devices" => ["/dev/tpmrm0"]}, %{})
      refute AddonRequirements.devices_within?(%{"devices" => ["/dev/tpmrm0"]}, nil)

      refute AddonRequirements.devices_within?(
               %{"devices" => ["/dev/tpmrm0", "/dev/ttyS0"]},
               approved
             )

      refute AddonRequirements.devices_within?(%{"devices" => "/dev/tpmrm0"}, approved)
      refute AddonRequirements.devices_within?(%{}, %{"devices" => nil})
    end
  end

  describe "mark_in_place_device_review/3" do
    @tpm %{"devices" => ["/dev/tpmrm0"]}
    @source %{"bundle_digest" => "sha256:" <> String.duplicate("a", 64)}

    test "a rebuild declaring a device its approved predecessor did not is flagged" do
      marked =
        AddonRequirements.mark_in_place_device_review(@source, @tpm, %{
          status: :approved,
          requires: %{}
        })

      assert AddonRequirements.device_review_required?(marked)
      assert marked["bundle_digest"] == @source["bundle_digest"]
    end

    test "a rebuild within its approved predecessor's devices is not flagged" do
      marked =
        AddonRequirements.mark_in_place_device_review(@source, @tpm, %{
          status: :approved,
          requires: @tpm
        })

      refute AddonRequirements.device_review_required?(marked)
      assert marked == @source
    end

    test "a flag on an unapproved predecessor carries to its rebuild" do
      replaced = %{
        status: :staged,
        requires: @tpm,
        source_metadata: %{"device_review_required" => true}
      }

      assert AddonRequirements.device_review_required?(
               AddonRequirements.mark_in_place_device_review(@source, @tpm, replaced)
             )
    end

    test "an explicitly approved flagged predecessor does not flag an unchanged rebuild" do
      replaced = %{
        status: :approved,
        requires: @tpm,
        source_metadata: %{"device_review_required" => true}
      }

      refute AddonRequirements.device_review_required?(
               AddonRequirements.mark_in_place_device_review(@source, @tpm, replaced)
             )
    end

    test "metadata without the flag does not require review" do
      refute AddonRequirements.device_review_required?(%{})
      refute AddonRequirements.device_review_required?(nil)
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

    for requires <- [%{"devices" => nil}, %{"agent_capabilities" => nil}] do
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
