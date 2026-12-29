defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  describe "module structure" do
    test "module is loaded and defined" do
      assert Code.ensure_loaded?(SNMPCompiler)
    end

    test "implements Compiler behaviour" do
      behaviours = SNMPCompiler.__info__(:attributes)[:behaviour] || []
      assert ServiceRadar.AgentConfig.Compiler in behaviours
    end

    test "config_type returns :snmp" do
      assert SNMPCompiler.config_type() == :snmp
    end

    test "source_resources returns expected modules" do
      resources = SNMPCompiler.source_resources()
      assert SNMPProfile in resources
      assert SNMPTarget in resources
      assert SNMPOIDConfig in resources
    end
  end

  describe "disabled_config/0" do
    test "returns disabled config structure" do
      config = SNMPCompiler.disabled_config()

      assert config["enabled"] == false
      assert config["profile_id"] == nil
      assert config["profile_name"] == nil
      assert config["targets"] == []
    end
  end

  describe "shared_oids_document/1 (#6031)" do
    test "deduplicates repeated per-target OID lists into sorted oid_sets and rehydrates exactly" do
      shared_oids = [
        %{
          "oid" => ".1.3.6.1.2.1.1.3.0",
          "name" => "sysUpTime",
          "data_type" => "timeticks",
          "scale" => 1.0,
          "delta" => false
        },
        %{
          "oid" => ".1.3.6.1.2.1.31.1.1.1.6",
          "name" => "ifHCInOctets",
          "data_type" => "counter",
          "scale" => 1.0,
          "delta" => true,
          "mode" => "walk",
          "max_rows" => 120,
          "walk_timeout_seconds" => 15
        }
      ]

      other_oids = [
        %{
          "oid" => ".1.3.6.1.2.1.1.5.0",
          "name" => "sysName",
          "data_type" => "string",
          "scale" => 1.0,
          "delta" => false
        }
      ]

      legacy_base = %{
        "enabled" => true,
        "profile_id" => "prof-snmp-1",
        "profile_name" => "Core SNMP",
        "targets" => [
          %{
            "id" => "sr:dev-0001",
            "name" => "switch-01",
            "host" => "192.0.2.10",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => shared_oids
          },
          %{
            "id" => "sr:dev-0002",
            "name" => "switch-02",
            "host" => "192.0.2.11",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => shared_oids
          },
          %{
            "id" => "sr:dev-0003",
            "name" => "router-01",
            "host" => "192.0.2.12",
            "port" => 161,
            "version" => "v2c",
            "community" => "public",
            "poll_interval_seconds" => 60,
            "timeout_seconds" => 5,
            "retries" => 3,
            "oids" => other_oids
          }
        ]
      }

      legacy = Map.put(legacy_base, "config_hash", SNMPCompiler.config_hash(legacy_base))
      shared = SNMPCompiler.shared_oids_document(legacy)

      assert shared["format"] == "shared-oids/v1"
      assert length(shared["oid_sets"]) == 2

      assert Enum.map(shared["oid_sets"], & &1["key"]) ==
               Enum.sort(Enum.map(shared["oid_sets"], & &1["key"]))

      assert shared["config_hash"] == SNMPCompiler.config_hash(shared)
      assert shared["config_hash"] != legacy["config_hash"]

      for target <- shared["targets"] do
        refute Map.has_key?(target, "oids")
        assert String.starts_with?(target["oid_set"], "oids-")
      end

      [t1, t2, t3] = shared["targets"]
      assert t1["oid_set"] == t2["oid_set"]
      assert t1["oid_set"] != t3["oid_set"]

      # Rehydrate shared targets and verify exact equality with legacy targets.
      sets_by_key = Map.new(shared["oid_sets"], &{&1["key"], &1["oids"]})

      rehydrated_targets =
        Enum.map(shared["targets"], fn target ->
          oids = Map.fetch!(sets_by_key, target["oid_set"])
          target |> Map.delete("oid_set") |> Map.put("oids", oids)
        end)

      assert rehydrated_targets == legacy["targets"]
    end
  end

  describe "validate/1" do
    test "valid disabled config passes validation" do
      config = SNMPCompiler.disabled_config()
      assert :ok = SNMPCompiler.validate(config)
    end

    test "valid enabled config passes validation" do
      config = %{
        "enabled" => true,
        "targets" => []
      }

      assert :ok = SNMPCompiler.validate(config)
    end

    test "config missing enabled key fails" do
      config = %{"targets" => []}
      assert {:error, "Config missing 'enabled' key"} = SNMPCompiler.validate(config)
    end

    test "enabled config missing targets key fails" do
      config = %{"enabled" => true}
      assert {:error, "Config missing 'targets' key"} = SNMPCompiler.validate(config)
    end
  end

  describe "duplicate_polling_warning/3" do
    test "surfaces unsharded overlap when agent_id is omitted and stays quiet when sharded" do
      profile = %{id: "profile-1", name: "Default SNMP", agent_ids: ["agent-a", "agent-b"]}
      config = %{"targets" => [%{"id" => "sr:router-1"}, %{"id" => "sr:router-2"}]}

      warning = SNMPCompiler.duplicate_polling_warning(profile, config)
      assert warning.profile_id == "profile-1"
      assert warning.agent_scope == :pinned_agents
      assert warning.agent_uids == ["agent-a", "agent-b"]
      assert warning.target_count == 2
      refute Map.has_key?(warning, :target_uids)

      assert nil == SNMPCompiler.duplicate_polling_warning(profile, config, agent_id: "agent-a")
    end

    test "does not infer duplicate polling from an all-agent profile alone" do
      assert nil ==
               SNMPCompiler.duplicate_polling_warning(
                 %{id: "profile-all", agent_ids: []},
                 %{"targets" => [%{"id" => "sr:router-1"}]}
               )
    end

    test "does not warn for a single assigned agent" do
      assert nil ==
               SNMPCompiler.duplicate_polling_warning(
                 %{agent_ids: ["agent-a"]},
                 %{"targets" => [%{"id" => "sr:router-1"}]}
               )
    end
  end

  describe "target_owner_agent/3" do
    test "prefers affinity agent when eligible and falls back to HRW otherwise" do
      pool = ["agent-a", "agent-b", "agent-c"]

      assert "agent-b" == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-b", pool)

      fallback_with_outside =
        SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-outside", pool)

      fallback_without = SNMPCompiler.target_owner_agent("uid:sr:rtr-1", nil, pool)

      assert fallback_with_outside in pool
      assert fallback_with_outside == fallback_without
    end

    test "partitions deterministically independent of pool ordering and handles empty/single pools" do
      assert nil == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-a", nil)
      assert nil == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", "agent-a", [])
      assert "agent-only" == SNMPCompiler.target_owner_agent("uid:sr:rtr-1", nil, ["agent-only"])

      forward = ["agent-a", "agent-b", "agent-c"]
      reversed = Enum.reverse(forward)

      for i <- 1..20 do
        key = "uid:sr:switch-#{i}"

        assert SNMPCompiler.target_owner_agent(key, nil, forward) ==
                 SNMPCompiler.target_owner_agent(key, nil, reversed)
      end
    end
  end

  describe "sanitize_target_names/1" do
    # The agent admits only [A-Za-z0-9_-]. Device names in this fleet are
    # FQDNs, so without this every ClearPass node compiled to an invalid target
    # - and because ValidateForAgent used to reject the whole config on the
    # first bad target, one such device disabled SNMP for every other profile
    # on that agent.
    test "replaces characters the agent rejects" do
      [target] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "clearpass.example.test"}
        ])

      assert target["name"] == "clearpass_example_test"
    end

    test "accepts a name that is already valid, unchanged" do
      [target] =
        SNMPCompiler.sanitize_target_names([%{"id" => "sr:device:1", "name" => "edge-wlc_01"}])

      assert target["name"] == "edge-wlc_01"
    end

    # The fallback triggers on a name with no alphanumeric character, not only
    # on an empty one: "..." scrubs to "___", which the agent accepts but which
    # identifies nothing, and every such device scrubs to the same string.
    test "falls back to the id, then to a literal, when the name says nothing" do
      [from_id, from_literal] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "..."},
          %{"id" => nil, "name" => nil}
        ])

      assert from_id["name"] == "sr_device_1"
      assert from_literal["name"] == "target"
    end

    # Sanitizing is many-to-one: `node.one` and `node_one` both become
    # `node_one`. The agent keys collectors, aggregators, and status by target
    # name, so a collision silently drops one device's polling rather than
    # erroring. (`node-one` would NOT collide - hyphens are already valid.)
    test "disambiguates names that collide only after sanitizing" do
      [first, second] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "node.one"},
          %{"id" => "sr:device:2", "name" => "node_one"}
        ])

      assert first["name"] == "node_one"
      assert second["name"] != first["name"]
      assert String.starts_with?(second["name"], "node_one_")
    end

    test "leaves a name that only looks like a collision alone" do
      names =
        [
          %{"id" => "sr:device:1", "name" => "node.one"},
          %{"id" => "sr:device:2", "name" => "node-one"}
        ]
        |> SNMPCompiler.sanitize_target_names()
        |> Enum.map(& &1["name"])

      assert names == ["node_one", "node-one"]
    end

    # A positional suffix would shift whenever the device set changed, renaming
    # a target that did not change. The suffix is derived from the device uid so
    # it is stable across compiles.
    test "the disambiguating suffix is stable and derived from the device" do
      targets = [
        %{"id" => "sr:device:1", "name" => "node.one"},
        %{"id" => "sr:device:2", "name" => "node_one"}
      ]

      assert SNMPCompiler.sanitize_target_names(targets) ==
               SNMPCompiler.sanitize_target_names(targets)

      [_first, second] = SNMPCompiler.sanitize_target_names(targets)

      [_first_again, second_again] =
        SNMPCompiler.sanitize_target_names(targets)

      assert second["name"] == second_again["name"]

      [_unrelated, _first_with_extra, second_with_extra] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:0", "name" => "other-node"} | targets
        ])

      assert second["name"] == second_with_extra["name"]

      [_first_three, extra_collision, second_after_collision] =
        SNMPCompiler.sanitize_target_names([
          %{"id" => "sr:device:1", "name" => "node.one"},
          %{"id" => "sr:device:3", "name" => "node:one"},
          %{"id" => "sr:device:2", "name" => "node_one"}
        ])

      assert second["name"] == second_after_collision["name"]
      assert extra_collision["name"] != second["name"]
    end

    test "never exceeds the length the agent accepts" do
      long = String.duplicate("a.", 200)

      [target] =
        SNMPCompiler.sanitize_target_names([%{"id" => "sr:device:1", "name" => long}])

      assert String.length(target["name"]) <= 128
    end

    test "keeps a long name under the cap after disambiguating" do
      long = String.duplicate("a.", 200)

      names =
        [
          %{"id" => "sr:device:1", "name" => long},
          %{"id" => "sr:device:2", "name" => long}
        ]
        |> SNMPCompiler.sanitize_target_names()
        |> Enum.map(& &1["name"])

      assert Enum.all?(names, &(String.length(&1) <= 128))
      assert length(Enum.uniq(names)) == 2
    end
  end
end
