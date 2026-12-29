defmodule ServiceRadar.AgentConfig.Compilers.SNMPCompilerTargetLimitTest do
  @moduledoc false

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SNMPCompilerFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compilers.SNMPCompiler
  alias ServiceRadar.Edge.PipelineSetting
  alias ServiceRadar.SNMPProfiles.SNMPOIDConfig
  alias ServiceRadar.SNMPProfiles.SNMPTarget

  require Ash.Query

  describe "target limit per profile" do
    @tag :integration
    setup do
      ServiceRadar.TestSupport.start_core!()
      actor = SystemActor.system(:test)
      unique = System.unique_integer([:positive])
      agent_id = "agent-limit-#{unique}"

      PipelineSetting
      |> Ash.Changeset.for_create(
        :upsert,
        %{scope: :agent, scope_key: agent_id, snmp_max_targets: 3},
        actor: actor
      )
      |> Ash.create!()

      handler = "snmp-target-limit-#{unique}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:serviceradar, :snmp, :target_limit_exceeded],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:target_limit_exceeded, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, actor: actor, agent_id: agent_id, gateway_id: "gw-limit-#{unique}"}
    end

    @tag :integration
    test "a profile at the limit is saved and compiled, and one over it is refused at save", %{
      actor: actor,
      agent_id: agent_id,
      gateway_id: gateway_id
    } do
      for _index <- 1..3, do: create_gateway_device(actor, gateway_id)

      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})
      assert {:ok, config} = SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
      assert length(config["targets"]) == 3
      refute_received {:target_limit_exceeded, _measurements, _metadata}

      create_gateway_device(actor, gateway_id)
      over = %{name: "Over #{gateway_id}", agent_ids: [agent_id]}

      assert {:error, error} =
               gateway_id |> gateway_profile_changeset(actor, over) |> Ash.create(actor: actor)

      message = Exception.message(error)
      assert message =~ ~s(SNMP profile "Over #{gateway_id}")
      assert message =~ "more than 3 targets for agent #{agent_id}"
      assert message =~ "counted 4"
      assert message =~ "Narrow the target query or split the profile across agents"

      # A disabled profile is not judged, so one over the limit can be parked.
      assert {:ok, _disabled} =
               gateway_id
               |> gateway_profile_changeset(actor, Map.put(over, :enabled, false))
               |> Ash.create(actor: actor)
    end

    @tag :integration
    test "a profile that grows past the limit compiles to no targets and other profiles still compile",
         %{actor: actor, agent_id: agent_id, gateway_id: gateway_id} do
      for _index <- 1..3, do: create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})

      other_gateway = "other-#{gateway_id}"
      for _index <- 1..2, do: create_gateway_device(actor, other_gateway)
      other = create_gateway_profile(other_gateway, actor, %{agent_ids: [agent_id]})

      create_gateway_device(actor, gateway_id)
      profile_id = profile.id

      assert {:ok, refused} = SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)
      assert refused["targets"] == []
      assert refused["enabled"] == false
      assert refused["profile_id"] == profile_id

      assert_received {:target_limit_exceeded, %{count: 1, targets: 4, limit: 3},
                       %{profile_id: ^profile_id, agent_id: ^agent_id}}

      assert {:ok, other_config} = SNMPCompiler.compile_profile(other, actor, agent_id: agent_id)
      assert length(other_config["targets"]) == 2

      # Move the profile to an agent using the default limit.
      wide_agent = "wide-#{agent_id}"

      reassigned =
        profile
        |> Ash.Changeset.for_update(:update, %{agent_ids: [wide_agent]}, actor: actor)
        |> Ash.update!(actor: actor)

      assert {:ok, wide} = SNMPCompiler.compile_profile(reassigned, actor, agent_id: wide_agent)

      assert length(wide["targets"]) == 4
    end

    @tag :integration
    test "explicit targets count toward the limit only while they have a counter", %{
      actor: actor,
      agent_id: agent_id,
      gateway_id: gateway_id
    } do
      for _index <- 1..2, do: create_gateway_device(actor, gateway_id)
      profile = create_gateway_profile(gateway_id, actor, %{agent_ids: [agent_id]})

      [first, second] =
        for index <- 1..2 do
          host = ServiceRadar.TestSupport.unique_device_ip()
          name = "Explicit #{index} #{gateway_id}"
          explicit_target(profile, name, host, %{community: "public"}, actor)
        end

      compiled_ids = fn ->
        assert {:ok, %{"targets" => targets}} =
                 SNMPCompiler.compile_profile(profile, actor, agent_id: agent_id)

        Enum.map(targets, & &1["id"])
      end

      save = fn ->
        profile |> Ash.Changeset.for_update(:update, %{retries: 2}) |> Ash.update(actor: actor)
      end

      assert compiled_ids.() == []
      assert_received {:target_limit_exceeded, %{targets: 4, limit: 3}, _metadata}
      assert {:error, _over_limit} = save.()

      for {disabled, polled} <- [{first, second}, {second, first}] do
        SNMPOIDConfig
        |> Ash.Query.filter(snmp_target_id == ^disabled.id)
        |> Ash.read!(actor: actor)
        |> Enum.each(&Ash.destroy!(&1, actor: actor))

        if !Enum.any?(Ash.load!(polled, :oid_configs, actor: actor).oid_configs),
          do: poll_uptime(polled, actor)

        ids = compiled_ids.()
        assert length(ids) == 3
        assert polled.id in ids
        refute disabled.id in ids
        assert {:ok, _saved} = save.()
        assert Ash.get!(SNMPTarget, disabled.id, actor: actor).name == disabled.name
      end

      refute_received {:target_limit_exceeded, _measurements, _metadata}
    end
  end
end
