defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerAgentPoolTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.SNMPCompilerDedupFixtures
  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPProfile
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  defmodule ControlSession do
    @moduledoc false
    use GenServer, restart: :temporary

    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:push_config, _response}, _from, state), do: {:reply, :ok, state}
  end

  describe "compile/3 multi-agent deduplication" do
    @tag :integration
    setup do
      setup_dedup()
    end

    @tag :integration
    test "partitions pinned multi-agent targets, honors device affinity, and dedups explicit+query hosts",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-dedup-a-#{unique}"
      agent_b = "agent-dedup-b-#{unique}"
      tag_val = "dedup-pinned-#{unique}"

      devices =
        for i <- 1..8 do
          affinity =
            case i do
              1 -> agent_b
              2 -> agent_a
              3 -> "agent-outside-#{unique}"
              _ -> nil
            end

          {:ok, device} =
            Device
            |> Ash.Changeset.for_create(
              :create,
              %{
                uid: "sr:dedup-#{unique}-#{i}",
                hostname: "dedup-#{unique}-#{i}.example.com",
                ip: "192.0.2.#{i}",
                partition: partition,
                agent_id: affinity,
                tags: %{"dedup_group" => tag_val},
                created_time: DateTime.utc_now(),
                modified_time: DateTime.utc_now()
              },
              actor: actor
            )
            |> Ash.create(actor: actor)

          device
        end

      {:ok, profile} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Dedup Pinned #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            agent_ids: [agent_a, agent_b],
            target_query: ~s(in:devices tags.dedup_group:"#{tag_val}"),
            oid_template_ids: [template.id],
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      # Explicit SNMPTarget sharing host with device 1 (which has affinity to agent_b).
      [affinity_b_device, affinity_a_device | _rest] = devices

      {:ok, explicit_target} =
        SNMPTarget
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ExplicitOverlap#{unique}",
            host: affinity_b_device.ip,
            snmp_profile_id: profile.id,
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _oid} =
        SNMPOIDConfig
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ifInOctets",
            oid: ".1.3.6.1.2.1.2.2.1.10.1",
            snmp_target_id: explicit_target.id
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _} = set_profile_as_default(profile, actor)

      log =
        capture_log(fn ->
          {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
          {:ok, config_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)

          hosts_a = MapSet.new(config_a["targets"], & &1["host"])
          hosts_b = MapSet.new(config_b["targets"], & &1["host"])
          all_hosts = MapSet.new(devices, & &1.ip)

          # Exact disjoint partition: every host polled once, zero overlap.
          assert MapSet.disjoint?(hosts_a, hosts_b)
          assert MapSet.union(hosts_a, hosts_b) == all_hosts

          # Device affinity keeps reachability, including explicit+query overlap.
          assert MapSet.member?(hosts_b, affinity_b_device.ip)
          refute MapSet.member?(hosts_a, affinity_b_device.ip)
          assert MapSet.member?(hosts_a, affinity_a_device.ip)
          refute MapSet.member?(hosts_b, affinity_a_device.ip)

          # Explicit target won on agent_b (primary in merge_targets).
          overlap_target = Enum.find(config_b["targets"], &(&1["host"] == affinity_b_device.ip))
          assert overlap_target["id"] == explicit_target.id
        end)

      refute log =~ "SNMP profile assigns the same targets to multiple agents"
    end

    @tag :integration
    test "fails over pinned pool when a peer is offline, includes requesting agent, and shards unpinned online agents",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-live-a-#{unique}"
      agent_b = "agent-live-b-#{unique}"
      tag_val = "dedup-live-#{unique}"

      devices =
        for i <- 1..10 do
          affinity =
            case i do
              1 -> agent_b
              2 -> agent_a
              _ -> nil
            end

          {:ok, device} =
            Device
            |> Ash.Changeset.for_create(
              :create,
              %{
                uid: "sr:dedup-live-#{unique}-#{i}",
                hostname: "dedup-live-#{unique}-#{i}.example.com",
                ip: "198.51.100.#{i}",
                agent_id: affinity,
                tags: %{"dedup_live" => tag_val},
                created_time: DateTime.utc_now(),
                modified_time: DateTime.utc_now()
              },
              actor: actor
            )
            |> Ash.create(actor: actor)

          device
        end

      all_hosts = MapSet.new(devices, & &1.ip)

      {:ok, pinned} =
        SNMPProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Dedup Failover #{unique}",
            poll_interval: 60,
            timeout: 5,
            retries: 3,
            enabled: true,
            agent_ids: [agent_a, agent_b],
            target_query: ~s(in:devices tags.dedup_live:"#{tag_val}"),
            oid_template_ids: [template.id],
            version: :v2c,
            community: "public"
          },
          actor: actor
        )
        |> Ash.create(actor: actor)

      {:ok, _} = set_profile_as_default(pinned, actor)

      # Only agent_a is online: agent_a takes over all targets (failover).
      session_a = register_online_agent_session!(partition, agent_a)
      {:ok, failover_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
      assert MapSet.new(failover_a["targets"], & &1["host"]) == all_hosts

      # agent_b requests config before its session finishes registering: pool still includes both.
      {:ok, stale_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)
      stale_b_hosts = MapSet.new(stale_b["targets"], & &1["host"])
      assert MapSet.member?(stale_b_hosts, "198.51.100.1")
      refute MapSet.member?(stale_b_hosts, "198.51.100.2")

      # Unpin profile and bring agent_b online: both online agents split targets with zero overlap.
      {:ok, _} =
        pinned
        |> Ash.Changeset.for_update(:update, %{agent_ids: []}, actor: actor)
        |> Ash.update(actor: actor)

      _session_b = register_online_agent_session!(partition, agent_b)
      {:ok, unpinned_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)

      # A config push between compiles must not remove the peer from the online pool.
      assert :ok = GenServer.call(session_a, {:push_config, %Monitoring.AgentConfigResponse{}})
      assert [{^session_a, _}] = ProcessRegistry.lookup_agent_control(partition, agent_a)

      {:ok, unpinned_b} = SNMPCompiler.compile(partition, agent_b, actor: actor)

      hosts_a = MapSet.new(unpinned_a["targets"], & &1["host"])
      hosts_b = MapSet.new(unpinned_b["targets"], & &1["host"])
      assert MapSet.disjoint?(hosts_a, hosts_b)
      assert MapSet.union(hosts_a, hosts_b) == all_hosts
    end

    @tag :integration
    test "an agent resolving a higher-priority profile never claims default-profile targets",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-prio-a-#{unique}"
      agent_b = "agent-prio-b-#{unique}"
      tag_val = "dedup-prio-#{unique}"

      {:ok, host_b} =
        create_dedup_device(actor, %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "prio-host-b-#{unique}.example.com",
          ip: "203.0.113.200",
          tags: %{"prio_host" => tag_val}
        })

      devices =
        for i <- 1..4 do
          {:ok, device} =
            create_dedup_device(actor, %{
              uid: "sr:prio-#{unique}-#{i}",
              hostname: "prio-#{unique}-#{i}.example.com",
              ip: "203.0.113.#{i}",
              agent_id: if(i == 1, do: agent_b),
              tags: %{"prio_group" => tag_val}
            })

          device
        end

      {:ok, _agent_b_record} =
        ServiceRadar.Infrastructure.Agent
        |> Ash.Changeset.for_create(:register_connected, %{
          uid: agent_b,
          name: agent_b,
          version: "1.0.0",
          type_id: 4,
          type: "Performance",
          capabilities: ["snmp"],
          device_uid: host_b.uid
        })
        |> Ash.create(actor: actor)

      {:ok, default_profile} =
        create_dedup_profile(actor, %{
          name: "Prio Default #{unique}",
          target_query: ~s(in:devices tags.prio_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(default_profile, actor)

      {:ok, high_profile} =
        create_dedup_profile(actor, %{
          name: "Prio High #{unique}",
          priority: 100,
          target_query: ~s(in:devices tags.prio_host:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      _session_a = register_online_agent_session!(partition, agent_a)
      _session_b = register_online_agent_session!(partition, agent_b)

      assert {:ok, %{id: high_id}} =
               SNMPCompiler.fetch_profile(host_b.uid, agent_b, actor)

      assert high_id == high_profile.id

      {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)

      assert config_a["profile_id"] == default_profile.id
      assert MapSet.new(config_a["targets"], & &1["host"]) == MapSet.new(devices, & &1.ip)
    end

    @tag :integration
    test "an online agent without the snmp capability never owns targets",
         %{actor: actor, unique: unique, partition: partition, template: template} do
      agent_a = "agent-cap-a-#{unique}"
      agent_c = "agent-cap-c-#{unique}"
      tag_val = "dedup-cap-#{unique}"

      {:ok, device} =
        create_dedup_device(actor, %{
          uid: "sr:cap-#{unique}",
          hostname: "cap-#{unique}.example.com",
          ip: "198.51.100.90",
          agent_id: agent_c,
          tags: %{"cap_group" => tag_val}
        })

      {:ok, profile} =
        create_dedup_profile(actor, %{
          name: "Cap Default #{unique}",
          target_query: ~s(in:devices tags.cap_group:"#{tag_val}"),
          oid_template_ids: [template.id]
        })

      {:ok, _} = set_profile_as_default(profile, actor)

      _session_a = register_online_agent_session!(partition, agent_a)
      _session_c = register_online_agent_session!(partition, agent_c, ["sysmon"])

      {:ok, config_a} = SNMPCompiler.compile(partition, agent_a, actor: actor)
      {:ok, config_c} = SNMPCompiler.compile(partition, agent_c, actor: actor)

      assert Enum.map(config_a["targets"], & &1["host"]) == [device.ip]
      assert config_c["targets"] == []

      {:ok, _} =
        profile
        |> Ash.Changeset.for_update(
          :update,
          %{agent_ids: ["agent-cap-offline-#{unique}", agent_c]},
          actor: actor
        )
        |> Ash.update(actor: actor)

      {:ok, pinned_c} = SNMPCompiler.compile(partition, agent_c, actor: actor)

      assert pinned_c["targets"] == []
    end
  end

  defp register_online_agent_session!(partition, agent_id, capabilities \\ ["snmp"]) do
    name =
      ProcessRegistry.via({:agent_control, partition, agent_id, node()}, %{
        agent_id: agent_id,
        partition_id: partition,
        gateway_node: node(),
        capabilities: capabilities,
        connected_at: DateTime.utc_now(),
        test_owner: self()
      })

    registered_pid =
      start_supervised!({ControlSession, name},
        id: {:snmp_dedup_via_session, partition, agent_id}
      )

    _ = :sys.get_state(ProcessRegistry.registry_name())
    registered_pid
  end
end
