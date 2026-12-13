defmodule ServiceRadar.Edge.AgentConfigAddonPrecedenceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Edge.AgentConfigGenerator
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonPackage

  test "manual assignments win over profile assignments" do
    manual = assignment(source: :manual, updated_at: ~U[2026-07-01 00:00:00.000000Z])

    profile =
      assignment(
        source: :profile,
        profile_name: "Broad profile",
        priority: 10,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    capture_log(fn ->
      assert [^manual] =
               AgentConfigGenerator.select_effective_addon_assignments([profile, manual])
    end)
  end

  test "lower profile priority wins regardless of recency" do
    high_priority =
      assignment(
        source: :profile,
        profile_name: "Targeted override",
        priority: 10,
        updated_at: ~U[2026-07-01 00:00:00.000000Z]
      )

    low_priority =
      assignment(
        source: :profile,
        profile_name: "Broad default",
        priority: 100,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    capture_log(fn ->
      assert [^high_priority] =
               AgentConfigGenerator.select_effective_addon_assignments([
                 low_priority,
                 high_priority
               ])
    end)
  end

  test "equal-priority duplicates resolve deterministically to the most recently updated" do
    older =
      assignment(
        source: :profile,
        profile_name: "Anomaly A",
        priority: 100,
        updated_at: ~U[2026-07-01 00:00:00.000000Z]
      )

    newer =
      assignment(
        source: :profile,
        profile_name: "Anomaly B",
        priority: 100,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    capture_log(fn ->
      assert [^newer] = AgentConfigGenerator.select_effective_addon_assignments([older, newer])
      assert [^newer] = AgentConfigGenerator.select_effective_addon_assignments([newer, older])
    end)
  end

  test "shadowed profile assignments warn once, then drop to debug" do
    older =
      assignment(
        source: :profile,
        profile_name: "Anomaly A",
        priority: 100,
        updated_at: ~U[2026-07-01 00:00:00.000000Z]
      )

    newer =
      assignment(
        source: :profile,
        profile_name: "Anomaly B",
        priority: 100,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    first_render =
      capture_log([level: :warning], fn ->
        AgentConfigGenerator.select_effective_addon_assignments([older, newer])
      end)

    assert first_render =~ "Duplicate enabled add-on assignments for anomaly"
    assert first_render =~ ~s|profile "Anomaly A" (assignment #{older.id})|
    assert first_render =~ ~s|is shadowed by profile "Anomaly B" (assignment #{newer.id})|

    # The generator runs on every agent poll; a persistent duplicate must not
    # repeat the warning on every render.
    second_render =
      capture_log([level: :warning], fn ->
        AgentConfigGenerator.select_effective_addon_assignments([older, newer])
      end)

    refute second_render =~ "Duplicate enabled add-on assignments"

    # A different shadowing pair still gets its own first warning.
    other = assignment(source: :profile, profile_name: "Anomaly C", priority: 100)

    other_pair =
      capture_log([level: :warning], fn ->
        AgentConfigGenerator.select_effective_addon_assignments([older, other])
      end)

    assert other_pair =~ "Duplicate enabled add-on assignments for anomaly"
  end

  test "distinct add-ons do not warn or shadow each other" do
    anomaly = assignment(source: :profile, profile_name: "Anomaly", priority: 100)

    netprobe =
      assignment(
        source: :profile,
        profile_name: "Netprobe",
        priority: 100,
        addon_id: "netprobe"
      )

    log =
      capture_log(fn ->
        effective = AgentConfigGenerator.select_effective_addon_assignments([anomaly, netprobe])

        assert Enum.sort_by(effective, & &1.addon_id) == [anomaly, netprobe]
      end)

    refute log =~ "Duplicate enabled add-on assignments"
  end

  test "a systemd assignment a pre-1.2.47 agent cannot install does not shadow a compatible profile assignment" do
    direct_systemd =
      assignment_with_package(
        source: :manual,
        addon_id: "netprobe",
        version: "0.3.0",
        supervision: :systemd_service,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    profile_sidecar =
      assignment_with_package(
        source: :profile,
        profile_name: "Fleet default",
        priority: 100,
        addon_id: "netprobe",
        version: "0.2.0",
        supervision: :agent_sidecar,
        updated_at: ~U[2026-07-01 00:00:00.000000Z]
      )

    for agent_version <- ["1.2.46", nil] do
      profile = %{
        os: "linux",
        arch: "amd64",
        version: agent_version,
        capabilities: ["addon.native.host"]
      }

      capture_log(fn ->
        assert [%{addon_id: "netprobe", version: "0.2.0"}] =
                 AgentConfigGenerator.compile_deliverable_addon_assignments(
                   [direct_systemd, profile_sidecar],
                   profile
                 )
      end)
    end

    capture_log(fn ->
      assert [%{addon_id: "netprobe", version: "0.3.0"}] =
               AgentConfigGenerator.compile_deliverable_addon_assignments(
                 [direct_systemd, profile_sidecar],
                 %{os: "linux", arch: "amd64", version: "1.2.47", capabilities: []}
               )
    end)
  end

  test "an incompatible higher-precedence assignment does not shadow a compatible assignment" do
    incompatible_high =
      assignment_with_package(
        source: :profile,
        profile_name: "Future agent override",
        priority: 10,
        addon_id: "anomaly",
        version: "0.4.0",
        supervision: :agent_sidecar,
        base_agent: ">= 2.0.0",
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    compatible_low =
      assignment_with_package(
        source: :profile,
        profile_name: "Fleet default",
        priority: 100,
        addon_id: "anomaly",
        version: "0.3.18",
        supervision: :agent_sidecar,
        base_agent: ">= 1.2.0",
        updated_at: ~U[2026-07-01 00:00:00.000000Z]
      )

    profile = %{
      os: "linux",
      arch: "amd64",
      version: "1.5.0",
      capabilities: ["addon.native.host"]
    }

    capture_log(fn ->
      assert [%{addon_id: "anomaly", version: "0.3.18"}] =
               AgentConfigGenerator.compile_deliverable_addon_assignments(
                 [incompatible_high, compatible_low],
                 profile
               )
    end)
  end

  test "manifest-declared devices reach the agent's assignment" do
    declared =
      assignment_with_package(
        source: :manual,
        addon_id: "ref-device",
        version: "1.0.0",
        supervision: :systemd_service,
        devices: ["/dev/tpmrm0", " ", "/run/pcscd/pcscd.comm"],
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    without_devices = %{os: "linux", arch: "amd64", version: "1.5.0", capabilities: []}

    capture_log(fn ->
      assert [] =
               AgentConfigGenerator.compile_deliverable_addon_assignments(
                 [declared],
                 without_devices
               )
    end)

    profile = %{without_devices | capabilities: ["addon_devices"]}

    assert [%{addon_id: "ref-device"} = compiled] =
             AgentConfigGenerator.compile_deliverable_addon_assignments([declared], profile)

    response =
      AgentConfigGenerator.to_proto_response(%{
        config_version: "v-test",
        config_timestamp: 1_700_000_000,
        heartbeat_interval_sec: 30,
        config_poll_interval_sec: 300,
        checks: [],
        plugins: [],
        plugin_engine_limits: %{},
        config_json: <<>>,
        sysmon_config: nil,
        snmp_config: nil,
        visibility_config: nil,
        addons: [compiled]
      })

    assert [%Monitoring.AddonAssignmentConfig{devices: ["/dev/tpmrm0", "/run/pcscd/pcscd.comm"]}] =
             response.addons
  end

  test "a malformed stored host requirement withholds only its own assignment" do
    profile = %{os: "linux", arch: "amd64", version: "1.5.0", capabilities: ["addon_devices"]}

    healthy =
      assignment_with_package(
        source: :manual,
        addon_id: "ref-plain",
        version: "1.0.0",
        supervision: :systemd_service,
        updated_at: ~U[2026-07-10 00:00:00.000000Z]
      )

    malformed_requirements =
      Enum.map(
        ["/dev/tpmrm0", nil, ["dev/tpmrm0"], [%{"path" => "/dev/tpmrm0"}]],
        &[devices: &1]
      ) ++ [[agent_capabilities: "addon_devices"], [agent_capabilities: nil]]

    for requirement <- malformed_requirements do
      malformed =
        assignment_with_package(
          [
            source: :manual,
            addon_id: "ref-device",
            version: "1.0.0",
            supervision: :agent_sidecar,
            updated_at: ~U[2026-07-10 00:00:00.000000Z]
          ] ++ requirement
        )

      capture_log(fn ->
        assert [%{addon_id: "ref-plain"}] =
                 AgentConfigGenerator.compile_deliverable_addon_assignments(
                   [malformed, healthy],
                   profile
                 )
      end)
    end
  end

  test "a package's manifest stands in for an empty approval, except for record relay and returns" do
    profile = %{os: "linux", arch: "amd64", version: "1.5.0", capabilities: []}

    unapproved =
      assignment_with_package(
        source: :manual,
        addon_id: "ref-addon",
        version: "1.4.0",
        supervision: :agent_sidecar,
        capabilities: ["record-relay:v1", "otlp-relay:v1", "record-return:v1"]
      )

    approved =
      assignment_with_package(
        source: :manual,
        addon_id: "ref-addon",
        version: "1.4.0",
        supervision: :agent_sidecar,
        capabilities: ["record-relay:v1", "otlp-relay:v1"],
        approved_capabilities: ["record-relay:v1"]
      )

    capture_log(fn ->
      assert [%{capabilities: ["otlp-relay:v1"]}] =
               AgentConfigGenerator.compile_deliverable_addon_assignments([unapproved], profile)

      assert [%{capabilities: ["record-relay:v1"]}] =
               AgentConfigGenerator.compile_deliverable_addon_assignments([approved], profile)
    end)
  end

  defp assignment_with_package(opts) do
    addon_id = Keyword.fetch!(opts, :addon_id)
    version = Keyword.fetch!(opts, :version)
    supervision = Keyword.fetch!(opts, :supervision)

    requires =
      case Keyword.get(opts, :base_agent) do
        nil -> %{"platforms" => ["linux"]}
        base_agent -> %{"platforms" => ["linux"], "base_agent" => base_agent}
      end

    requires =
      case Keyword.fetch(opts, :devices) do
        :error -> requires
        {:ok, devices} -> Map.put(requires, "devices", devices)
      end

    requires =
      case Keyword.fetch(opts, :agent_capabilities) do
        :error -> requires
        {:ok, capabilities} -> Map.put(requires, "agent_capabilities", capabilities)
      end

    pkg = %AddonPackage{
      id: Ecto.UUID.generate(),
      addon_id: addon_id,
      name: addon_id,
      version: version,
      status: :approved,
      delivery: :pushed_artifact,
      supervision: supervision,
      requires: requires,
      artifacts: %{
        "linux/amd64" => %{
          "object_key" => "native-addons/#{addon_id}/#{version}/linux/amd64/addon.tar.gz",
          "sha256" => String.duplicate("a", 64),
          "signature" => "sig-#{version}"
        }
      },
      config_schema: %{},
      resources: %{},
      capabilities: Keyword.get(opts, :capabilities, []),
      approved_capabilities: Keyword.get(opts, :approved_capabilities, [])
    }

    base = assignment(opts)
    %{base | addon_package_id: pkg.id, addon_package: pkg}
  end

  defp assignment(opts) do
    source = Keyword.fetch!(opts, :source)

    profile_metadata =
      case Keyword.get(opts, :profile_name) do
        nil ->
          %{}

        name ->
          %{
            "profile_name" => name,
            "profile_id" => Ecto.UUID.generate(),
            "priority" => Keyword.get(opts, :priority, 100)
          }
      end

    %AddonAssignment{
      id: Ecto.UUID.generate(),
      agent_uid: "agent-1",
      addon_id: Keyword.get(opts, :addon_id, "anomaly"),
      source: source,
      enabled: true,
      profile_metadata: profile_metadata,
      updated_at: Keyword.get(opts, :updated_at, ~U[2026-07-05 00:00:00.000000Z]),
      inserted_at: ~U[2026-06-01 00:00:00.000000Z]
    }
  end
end
