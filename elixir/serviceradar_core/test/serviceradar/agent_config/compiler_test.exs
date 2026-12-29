defmodule ServiceRadar.AgentConfig.CompilerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compiler
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile

  test "content_hash is stable across map key ordering" do
    config_a = %{
      "enabled" => true,
      "targets" => [
        %{
          "host" => "192.168.1.1",
          "oids" => [
            %{"oid" => ".1.3.6.1.2.1.1.3.0", "name" => "sysUpTime"},
            %{"oid" => ".1.3.6.1.2.1.1.5.0", "name" => "sysName"}
          ]
        }
      ]
    }

    config_b = %{
      "targets" => [
        %{
          "oids" => [
            %{"name" => "sysUpTime", "oid" => ".1.3.6.1.2.1.1.3.0"},
            %{"name" => "sysName", "oid" => ".1.3.6.1.2.1.1.5.0"}
          ],
          "host" => "192.168.1.1"
        }
      ],
      "enabled" => true
    }

    assert Compiler.content_hash(config_a) == Compiler.content_hash(config_b)
  end

  test "content_hash preserves list ordering semantics" do
    config_a = %{"targets" => [%{"host" => "192.168.1.1"}, %{"host" => "192.168.1.2"}]}
    config_b = %{"targets" => [%{"host" => "192.168.1.2"}, %{"host" => "192.168.1.1"}]}

    refute Compiler.content_hash(config_a) == Compiler.content_hash(config_b)
  end

  test "SNMPCompiler returns :repo_unavailable without error logs when Repo is not started" do
    actor = SystemActor.system(:test)

    profile = %SNMPProfile{
      id: "00000000-0000-0000-0000-000000000001",
      name: "Synthetic Profile",
      enabled: true,
      is_default: true,
      target_query: "in:devices",
      oid_template_ids: []
    }

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :repo_unavailable} =
                 SNMPCompiler.compile("default", "agent-01", actor: actor)

        assert {:error, :repo_unavailable} =
                 SNMPCompiler.compile_profile(profile, actor,
                   agent_id: "agent-01",
                   partition: "default"
                 )

        assert {:error, :repo_unavailable} =
                 SNMPCompiler.reduce_target_pages("in:devices", actor, [], &collect_page/2)

        assert {:error, :repo_unavailable} =
                 SNMPCompiler.load_template_oids(
                   ["00000000-0000-0000-0000-000000000002"],
                   actor
                 )

        assert nil == SNMPCompiler.resolve_profile("sr:device:01", "agent-01", actor)
        assert :all_online == SNMPCompiler.affected_agents_for_device("sr:device:01")
      end)

    refute log =~ "SNMPCompiler"
    refute log =~ "SNMP ownership lookup failed"
  end

  test "an SNMP OID compiles once, and conflicting definitions of it are refused" do
    dotted = ".1.3.6.1.2.1.2.2.1.14.7"
    bare = "1.3.6.1.2.1.2.2.1.14.7"
    errors = %{"oid" => dotted, "name" => "ifInErrors", "data_type" => "counter", "scale" => 1}

    row = %SNMPOIDConfig{oid: bare, name: "ifInErrors", data_type: :counter, scale: 1.0}
    unused = Map.merge(errors, %{"oid" => bare, "mode" => "get", "max_rows" => 5})

    for same <- [%{errors | "oid" => bare}, row, unused] do
      assert {:ok, [%{"oid" => ^dotted, "name" => "ifInErrors"}]} =
               SNMPCompiler.compile_oids([same, errors])
    end

    for change <- [
          %{"name" => "Uplink errors"},
          %{"data_type" => "gauge"},
          %{"scale" => 8},
          %{"delta" => true},
          %{"mode" => "walk"}
        ],
        oid <- [bare, dotted] do
      other = errors |> Map.merge(change) |> Map.put("oid", oid)
      assert {:error, {^dotted, names}} = SNMPCompiler.compile_oids([errors, other])
      assert Enum.sort(names) == Enum.sort(Enum.uniq(["ifInErrors", other["name"]]))
    end

    walk = Map.merge(errors, %{"mode" => "walk", "max_rows" => 5})
    assert {:error, _} = SNMPCompiler.compile_oids([walk, %{walk | "max_rows" => 6}])
  end

  test "built-in SNMP templates that share an OID can be attached together" do
    assert {:ok, [_ | _]} =
             BuiltinTemplates.all() |> Enum.flat_map(& &1.oids) |> SNMPCompiler.compile_oids()
  end

  test "Synology profiles compile bounded table walks and keep storage capacity as a level" do
    templates = BuiltinTemplates.for_vendor("synology")
    assert [_ | _] = templates
    assert templates == Enum.filter(BuiltinTemplates.seeded(), &(&1.vendor == "Synology"))
    assert Enum.all?(templates, &(&1 in BuiltinTemplates.all_templates()))
    refute Enum.any?(templates, &(&1.id in BuiltinTemplates.default_profile_template_ids()))

    assert {:ok, oids} = templates |> Enum.flat_map(& &1.oids) |> SNMPCompiler.compile_oids()
    by_oid = Map.new(oids, &{&1["oid"], &1})
    assert Enum.uniq_by(oids, & &1["name"]) == oids

    for %{"mode" => "walk"} = oid <- oids do
      assert oid["max_rows"] in 1..1024
      assert oid["walk_timeout_seconds"] in 1..30
    end

    # SYNOLOGY-RAID-MIB uses Counter64 for free space, which can move in either direction.
    assert %{"data_type" => "gauge", "mode" => "walk", "delta" => false} =
             by_oid[".1.3.6.1.4.1.6574.3.1.1.4"]

    assert %{"data_type" => "counter", "mode" => "walk"} = by_oid[".1.3.6.1.4.1.6574.101.1.1.12"]

    assert %{"name" => "synoDiskName", "data_type" => "string", "mode" => "walk"} =
             by_oid[".1.3.6.1.4.1.6574.2.1.1.12"]

    refute Map.has_key?(by_oid, ".1.3.6.1.4.1.6574.2.1.1.2")
    assert %{"mode" => "walk", "data_type" => "gauge"} = by_oid[".1.3.6.1.4.1.6574.2.1.1.6"]
    assert %{"data_type" => "gauge"} = cpu = by_oid[".1.3.6.1.4.1.6574.1.7.1.0"]
    refute Map.has_key?(cpu, "mode")
  end

  defp collect_page(page, devices), do: {:cont, devices ++ page}
end
