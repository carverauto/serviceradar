defmodule ServiceRadar.Edge.AgentCommandBusRegistryTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.AgentCommands.PubSub, as: AgentCommandPubSub
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.ProcessRegistry

  @moduletag :db_free

  defmodule Session do
    @moduledoc false
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, nil, name: opts[:name])

    @impl true
    def init(state), do: {:ok, state}
  end

  setup do
    {:ok, _apps} = Application.ensure_all_started(:horde)
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ServiceRadar.PubSub) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    if !Process.whereis(ProcessRegistry.registry_name()) do
      Enum.each(ProcessRegistry.child_specs(), fn child_spec -> start_supervised!(child_spec) end)
    end

    :ok
  end

  test "selected sweep dispatch uses exactly each canonical agent session partition" do
    first = "selected-a-#{System.unique_integer([:positive])}"
    second = "selected-b-#{System.unique_integer([:positive])}"
    outsider = "outside-selection-#{System.unique_integer([:positive])}"

    start_session(first, "farm01", :gateway@farm, :first, ["sweep"])
    start_session(second, "tonka01", :gateway@tonka, :second, ["sweep"])
    start_session(outsider, "devices", :gateway@devices, :outsider, ["sweep"])

    assert eventually(fn -> canonical_session_visible?(first, "farm01") end)
    assert eventually(fn -> canonical_session_visible?(second, "tonka01") end)

    group = sweep_group([second, first], partition: "devices", agent_id: nil)
    first_command_id = "command-#{first}"
    second_command_id = "command-#{second}"

    assert {:ok,
            %{
              commands: [
                %{agent_id: ^first, command_id: ^first_command_id},
                %{agent_id: ^second, command_id: ^second_command_id}
              ],
              failures: []
            }} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    assert_receive {:dispatch, ^first, "sweep.run_group", %{sweep_group_id: "group-1"},
                    first_opts}

    assert first_opts[:required_partition] == "farm01"
    assert first_opts[:required_gateway_node] == :gateway@farm
    assert first_opts[:required_capability] == "sweep"

    assert_receive {:dispatch, ^second, "sweep.run_group", %{sweep_group_id: "group-1"},
                    second_opts}

    assert second_opts[:required_partition] == "tonka01"
    assert second_opts[:required_gateway_node] == :gateway@tonka
    assert second_opts[:required_capability] == "sweep"

    refute_received {:dispatch, ^outsider, _, _, _}
  end

  test "run-now carries one dispatch generation through started, member, and finished events" do
    agent_id = "generated-dispatch-#{System.unique_integer([:positive])}"
    start_session(agent_id, "devices", :gateway@generated, :generated, ["sweep"])
    assert eventually(fn -> canonical_session_visible?(agent_id, "devices") end)
    :ok = AgentCommandPubSub.subscribe()

    group = sweep_group([agent_id], partition: "devices", agent_id: nil)

    assert {:ok, %{commands: [%{agent_id: ^agent_id}], failures: []}} =
             run_sweep_group(group,
               dispatch_fun: recording_dispatch(self()),
               sweep_dispatch_id: "dispatch-0001",
               sweep_dispatch_generation_allocator: fn -> {:ok, "1001"} end
             )

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :started,
                      sweep_group_id: "group-1",
                      sweep_dispatch_id: "dispatch-0001",
                      sweep_dispatch_generation: "1001",
                      commands: [],
                      failures: []
                    }}

    assert_receive {:dispatch, ^agent_id, "sweep.run_group", _, dispatch_opts}

    assert dispatch_opts[:context].sweep_dispatch_id == "dispatch-0001"

    assert dispatch_opts[:context].sweep_dispatch_generation == "1001"

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :finished,
                      sweep_group_id: "group-1",
                      sweep_dispatch_id: "dispatch-0001",
                      sweep_dispatch_generation: "1001",
                      commands: [%{agent_id: ^agent_id}],
                      failures: []
                    }}
  end

  test "shared decimal allocations order dispatches independently of caller node clocks" do
    agent_id = "shared-generation-#{System.unique_integer([:positive])}"

    start_session(agent_id, "devices", :gateway@shared_generation, :shared_generation, ["sweep"])

    assert eventually(fn -> canonical_session_visible?(agent_id, "devices") end)
    :ok = AgentCommandPubSub.subscribe()

    group = sweep_group([agent_id], partition: "devices", agent_id: nil)
    allocations = start_supervised!({Agent, fn -> ["9", "10"] end})

    allocator = fn ->
      Agent.get_and_update(allocations, fn [generation | remaining] ->
        {{:ok, generation}, remaining}
      end)
    end

    assert {:ok, _first_result} =
             run_sweep_group(group,
               dispatch_fun: recording_dispatch(self()),
               sweep_dispatch_generation_allocator: allocator
             )

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :started,
                      sweep_dispatch_id: first_id,
                      sweep_dispatch_generation: first_generation
                    }}

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :finished,
                      sweep_dispatch_id: ^first_id,
                      sweep_dispatch_generation: ^first_generation
                    }}

    assert {:ok, _second_result} =
             run_sweep_group(group,
               dispatch_fun: recording_dispatch(self()),
               sweep_dispatch_generation_allocator: allocator
             )

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :started,
                      sweep_dispatch_id: second_id,
                      sweep_dispatch_generation: second_generation
                    }}

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :finished,
                      sweep_dispatch_id: ^second_id,
                      sweep_dispatch_generation: ^second_generation
                    }}

    assert first_id != second_id
    assert first_generation == "9"
    assert second_generation == "10"
    assert Agent.get(allocations, & &1) == []
  end

  test "generation allocation failure sends nothing and fails before publishing" do
    agent_id = "allocation-failure-#{System.unique_integer([:positive])}"

    start_session(agent_id, "devices", :gateway@allocation_failure, :allocation_failure, ["sweep"])

    assert eventually(fn -> canonical_session_visible?(agent_id, "devices") end)
    :ok = AgentCommandPubSub.subscribe()

    result =
      run_sweep_group(
        sweep_group([agent_id], partition: "devices", agent_id: nil),
        dispatch_fun: recording_dispatch(self()),
        sweep_dispatch_generation_allocator: fn -> {:error, :database_unavailable} end
      )

    assert result == {:error, :sweep_dispatch_generation_unavailable}
    refute_received {:dispatch, ^agent_id, _, _, _}
    refute_received {:sweep_dispatch, _data}
  end

  test "selected sweep dispatch preserves successes and explicit member failures" do
    online = "selected-online-#{System.unique_integer([:positive])}"
    offline = "selected-offline-#{System.unique_integer([:positive])}"
    incapable = "selected-incapable-#{System.unique_integer([:positive])}"

    start_session(online, "scanner-a", :gateway@a, :online, ["sweep"])
    start_session(incapable, "scanner-b", :gateway@b, :incapable, ["icmp"])

    assert eventually(fn -> canonical_session_visible?(online, "scanner-a") end)
    assert eventually(fn -> canonical_session_visible?(incapable, "scanner-b") end)

    group = sweep_group([online, offline, incapable], partition: "devices", agent_id: nil)

    assert {:ok, %{commands: [%{agent_id: ^online}], failures: failures}} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    assert Enum.sort_by(failures, & &1.agent_id) ==
             Enum.sort_by(
               [
                 %{agent_id: offline, reason: {:agent_offline, offline}},
                 %{
                   agent_id: incapable,
                   reason: {:agent_capability_missing, incapable, "sweep"}
                 }
               ],
               & &1.agent_id
             )

    assert_receive {:dispatch, ^online, _, _, _}
    refute_received {:dispatch, ^offline, _, _, _}
    refute_received {:dispatch, ^incapable, _, _, _}
  end

  test "selected sweep dispatch fails closed for two canonical partitions before capability filtering" do
    agent_id = "ambiguous-selected-#{System.unique_integer([:positive])}"

    start_session(agent_id, "farm01", :gateway@farm, :ambiguous_farm, ["sweep"])
    start_session(agent_id, "tonka01", :gateway@tonka, :ambiguous_tonka, ["icmp"])

    assert eventually(fn -> canonical_session_visible?(agent_id, "farm01") end)
    assert eventually(fn -> canonical_session_visible?(agent_id, "tonka01") end)

    group = sweep_group([agent_id], partition: "farm01", agent_id: nil)

    assert {:error, {:agent_partition_ambiguous, ^agent_id}} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    refute_received {:dispatch, ^agent_id, _, _, _}
  end

  test "selected sweep authority ignores legacy-only sessions and does not make a canonical session ambiguous" do
    canonical = "canonical-selected-#{System.unique_integer([:positive])}"
    legacy_only = "legacy-selected-#{System.unique_integer([:positive])}"

    start_session(canonical, "farm01", :gateway@farm, :canonical, ["sweep"])
    start_legacy_session(canonical, "tonka01", :gateway@legacy, :legacy_shadow, ["sweep"])
    start_legacy_session(legacy_only, "devices", :gateway@legacy, :legacy_only, ["sweep"])

    assert eventually(fn -> canonical_session_visible?(canonical, "farm01") end)

    group = sweep_group([canonical, legacy_only], partition: "devices", agent_id: nil)

    assert {:ok,
            %{
              commands: [%{agent_id: ^canonical}],
              failures: [%{agent_id: ^legacy_only, reason: {:agent_offline, ^legacy_only}}]
            }} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    assert_receive {:dispatch, ^canonical, _, _, opts}
    assert opts[:required_partition] == "farm01"
    refute_received {:dispatch, ^legacy_only, _, _, _}
  end

  test "all selected failures publish a zero-success envelope before returning an error" do
    offline = "all-failed-#{System.unique_integer([:positive])}"
    :ok = AgentCommandPubSub.subscribe()

    group = sweep_group([offline], partition: "devices", agent_id: nil)

    assert {:error, {:agent_offline, ^offline}} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :started,
                      sweep_group_id: "group-1",
                      commands: [],
                      failures: []
                    }}

    assert_receive {:sweep_dispatch,
                    %{
                      phase: :finished,
                      sweep_group_id: "group-1",
                      commands: [],
                      failures: [%{agent_id: ^offline, reason: {:agent_offline, ^offline}}],
                      error: {:agent_offline, ^offline}
                    }}
  end

  test "all-agents sweep enumeration stays partition-scoped and returns structured commands" do
    first = "all-a-#{System.unique_integer([:positive])}"
    second = "all-b-#{System.unique_integer([:positive])}"
    wrong_partition = "all-other-#{System.unique_integer([:positive])}"
    wrong_capability = "all-incapable-#{System.unique_integer([:positive])}"

    start_session(first, "devices", :gateway@devices, :all_first, ["sweep"])
    start_session(second, "devices", :gateway@devices, :all_second, ["sweep"])
    start_session(wrong_partition, "other", :gateway@other, :all_other, ["sweep"])
    start_session(wrong_capability, "devices", :gateway@devices, :all_incapable, ["icmp"])

    group = sweep_group([], partition: "devices", agent_id: "stale-scalar-must-be-ignored")

    assert {:ok, %{commands: commands, failures: []}} =
             run_sweep_group(group, dispatch_fun: recording_dispatch(self()))

    assert Enum.map(commands, & &1.agent_id) == Enum.sort([first, second])
    assert_receive {:dispatch, ^first, _, _, _}
    assert_receive {:dispatch, ^second, _, _, _}
    refute_received {:dispatch, ^wrong_partition, _, _, _}
    refute_received {:dispatch, ^wrong_capability, _, _, _}
  end

  test "large selected fanout enumerates canonical live sessions exactly once" do
    agent_ids =
      for index <- 1..24 do
        agent_id = "enumerated-agent-#{String.pad_leading(Integer.to_string(index), 2, "0")}"
        start_session(agent_id, "devices", :gateway@enumeration, {:enumeration, index}, ["sweep"])
        agent_id
      end

    assert eventually(fn ->
             Enum.all?(agent_ids, &canonical_session_visible?(&1, "devices"))
           end)

    counter = start_supervised!({Agent, fn -> 0 end})

    reader = fn type ->
      Agent.update(counter, &(&1 + 1))
      ProcessRegistry.select_by_type(type)
    end

    group = sweep_group(Enum.reverse(agent_ids), partition: "devices", agent_id: nil)

    assert {:ok, %{commands: commands, failures: []}} =
             run_sweep_group(group,
               local_registry_reader: reader,
               registry_present?: true,
               dispatch_fun: recording_dispatch(self())
             )

    assert Agent.get(counter, & &1) == 1
    assert Enum.map(commands, & &1.agent_id) == agent_ids
  end

  test "fanout overlaps sends without exceeding its explicit concurrency cap" do
    agent_ids =
      for index <- 1..4 do
        agent_id = "concurrent-agent-#{index}"
        start_session(agent_id, "devices", :gateway@concurrent, {:concurrent, index}, ["sweep"])
        agent_id
      end

    parent = self()

    dispatch_fun = fn agent_id, _command_type, _payload, _opts ->
      send(parent, {:fanout_started, agent_id, self()})

      receive do
        :release_fanout -> {:ok, "command-#{agent_id}"}
      after
        2_000 -> {:error, :test_release_timeout}
      end
    end

    group = sweep_group(agent_ids, partition: "devices", agent_id: nil)

    run =
      Task.async(fn ->
        run_sweep_group(group,
          dispatch_fun: dispatch_fun,
          sweep_dispatch_max_concurrency: 2
        )
      end)

    first_wave = receive_started_fanout(2)
    assert first_wave |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.take(agent_ids, 2)
    refute_receive {:fanout_started, _, _}, 75

    {_first_agent, first_pid} = hd(first_wave)
    send(first_pid, :release_fanout)

    assert_receive {:fanout_started, third_agent, third_pid}
    assert third_agent == Enum.at(agent_ids, 2)
    refute_receive {:fanout_started, _, _}, 75

    {_second_agent, second_pid} = List.last(first_wave)
    send(second_pid, :release_fanout)

    assert_receive {:fanout_started, fourth_agent, fourth_pid}
    assert fourth_agent == Enum.at(agent_ids, 3)

    send(third_pid, :release_fanout)
    send(fourth_pid, :release_fanout)

    assert {:ok, %{commands: commands, failures: []}} = Task.await(run, 2_000)
    assert Enum.map(commands, & &1.agent_id) == agent_ids
  end

  test "fanout clamps an oversized concurrency override to the production cap" do
    agent_ids =
      for index <- 1..10 do
        agent_id = "clamped-agent-#{String.pad_leading(Integer.to_string(index), 2, "0")}"
        start_session(agent_id, "devices", :gateway@clamped, {:clamped, index}, ["sweep"])
        agent_id
      end

    parent = self()

    dispatch_fun = fn agent_id, _command_type, _payload, _opts ->
      send(parent, {:fanout_started, agent_id, self()})

      receive do
        :release_fanout -> {:ok, "command-#{agent_id}"}
      after
        7_000 -> {:error, :test_release_timeout}
      end
    end

    run =
      Task.async(fn ->
        run_sweep_group(
          sweep_group(agent_ids, partition: "devices", agent_id: nil),
          dispatch_fun: dispatch_fun,
          sweep_dispatch_max_concurrency: 99
        )
      end)

    first_wave = receive_started_fanout(8)

    assert first_wave |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
             agent_ids |> Enum.take(8) |> Enum.sort()

    refute_receive {:fanout_started, _, _}, 75
    Enum.each(first_wave, fn {_agent_id, pid} -> send(pid, :release_fanout) end)

    second_wave = receive_started_fanout(2)
    assert second_wave |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.drop(agent_ids, 8)
    Enum.each(second_wave, fn {_agent_id, pid} -> send(pid, :release_fanout) end)

    assert {:ok, %{commands: commands, failures: []}} = Task.await(run, 2_000)
    assert Enum.map(commands, & &1.agent_id) == agent_ids
  end

  test "completed side-effecting dispatch beyond the former outer timeout keeps its command id" do
    agent_id = "slow-complete-agent-#{System.unique_integer([:positive])}"
    start_session(agent_id, "devices", :gateway@slow_complete, :slow_complete, ["sweep"])

    dispatch_fun = fn ^agent_id, _command_type, _payload, _opts ->
      Process.sleep(5_600)
      {:ok, "slow-command-id"}
    end

    assert {:ok,
            %{
              commands: [%{agent_id: ^agent_id, command_id: "slow-command-id"}],
              failures: []
            }} =
             run_sweep_group(
               sweep_group([agent_id], partition: "devices", agent_id: nil),
               dispatch_fun: dispatch_fun
             )
  end

  test "member errors and task exits are ordered failures and do not abort other agents" do
    agent_ids = ["failure-a-success", "failure-b-error", "failure-c-exit", "failure-d-success"]

    Enum.with_index(agent_ids, fn agent_id, index ->
      start_session(agent_id, "devices", :gateway@failure, {:failure, index}, ["sweep"])
    end)

    dispatch_fun = fn
      "failure-b-error", _command_type, _payload, _opts ->
        {:error, :control_session_timeout}

      "failure-c-exit", _command_type, _payload, _opts ->
        exit(:synthetic_dispatch_exit)

      agent_id, _command_type, _payload, _opts ->
        {:ok, "command-#{agent_id}"}
    end

    group = sweep_group(agent_ids, partition: "devices", agent_id: nil)

    assert {:ok,
            %{
              commands: [
                %{agent_id: "failure-a-success", command_id: "command-failure-a-success"},
                %{agent_id: "failure-d-success", command_id: "command-failure-d-success"}
              ],
              failures: [
                %{agent_id: "failure-b-error", reason: :control_session_timeout},
                %{
                  agent_id: "failure-c-exit",
                  reason: {:dispatch_task_exit, :synthetic_dispatch_exit}
                }
              ]
            }} =
             run_sweep_group(group,
               dispatch_fun: dispatch_fun,
               sweep_dispatch_max_concurrency: 4
             )
  end

  test "exact partition lookup selects the matching principal and agent-only lookup is ambiguous" do
    agent_id = "shared-agent-#{System.unique_integer([:positive])}"
    gateway_node = :gateway@shared

    farm_pid = start_session(agent_id, "farm01", gateway_node, :farm)
    tonka_pid = start_session(agent_id, "tonka01", gateway_node, :tonka)

    assert eventually(fn ->
             match?(
               {:ok, %{control_session_pid: ^farm_pid, partition_id: "farm01"}},
               AgentCommandBus.resolve_control_session_evidence(
                 "farm01",
                 agent_id,
                 gateway_node
               )
             )
           end)

    assert {:ok, %{control_session_pid: ^tonka_pid, partition_id: "tonka01"}} =
             AgentCommandBus.resolve_control_session_evidence(
               "tonka01",
               agent_id,
               gateway_node
             )

    assert {:error, {:agent_partition_ambiguous, ^agent_id}} =
             AgentCommandBus.resolve_control_session_evidence(agent_id)
  end

  test "legacy agent-only keys are observable but cannot authorize control evidence" do
    agent_id = "legacy-agent-#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {Session,
         name:
           ProcessRegistry.via(
             {:agent_control, agent_id, node()},
             control_metadata(agent_id, "default", node())
           )},
        id: {:legacy_session, agent_id}
      )

    assert eventually(fn ->
             Enum.any?(ProcessRegistry.list_agent_controls(agent_id), fn
               {^pid, _metadata} -> true
               _entry -> false
             end)
           end)

    assert [] == ProcessRegistry.lookup_agent_control("default", agent_id)

    assert {:error, {:agent_offline, ^agent_id}} =
             AgentCommandBus.resolve_control_session_evidence(agent_id)
  end

  test "online enumeration preserves canonical mapper session evidence" do
    agent_id = "mapper-agent-#{System.unique_integer([:positive])}"
    gateway_node = :gateway@mapper
    pid = start_session(agent_id, "default", gateway_node, :mapper, ["mapper", "icmp"])

    assert eventually(fn ->
             Enum.any?(AgentCommandBus.list_online_agents(), fn session ->
               session.agent_id == agent_id and session.partition_id == "default" and
                 session.pid == pid and session.capabilities == ["mapper", "icmp"] and
                 session.canonical_principal?
             end)
           end)
  end

  test "all-agents listing returns every online sweep agent in the partition" do
    alma = "agent-alma-#{System.unique_integer([:positive])}"
    k8s = "k8s-agent-#{System.unique_integer([:positive])}"
    other = "other-partition-#{System.unique_integer([:positive])}"
    gateway_node = :gateway@sweep

    start_session(alma, "default", gateway_node, :alma, ["sweep", "icmp"])
    start_session(k8s, "default", gateway_node, :k8s, ["sweep", "icmp"])
    start_session(other, "lab", gateway_node, :lab, ["sweep", "icmp"])

    assert eventually(fn ->
             ids =
               "default"
               |> AgentCommandBus.list_online_agents_for_assignment("sweep")
               |> Enum.map(& &1.agent_id)
               |> Enum.sort()

             ids == Enum.sort([alma, k8s])
           end)
  end

  test "unassigned selection uses remote registry entries when no local registry is present" do
    agent_id = "remote-mapper-#{System.unique_integer([:positive])}"
    gateway_node = :serviceradar_agent_gateway@remote

    metadata = %{
      agent_id: agent_id,
      partition_id: "default",
      gateway_node: gateway_node,
      capabilities: ["mapper"]
    }

    entry =
      {{:agent_control, "default", agent_id, gateway_node}, self(), metadata}

    test_pid = self()

    remote_reader = fn function, args ->
      send(test_pid, {:registry_rpc, function, args})
      [entry, entry]
    end

    assert {:ok, ^agent_id, pid, ^metadata} =
             AgentCommandBus.pick_online_agent("default", "mapper",
               registry_present?: false,
               local_registry_reader: fn _type -> flunk("local registry should not be read") end,
               registry_rpc: remote_reader
             )

    assert pid == self()
    assert_received {:registry_rpc, :select_by_type, [:agent_control]}
  end

  test "unassigned selection takes the first live agent with the partition and capability" do
    live = self()
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _reason}

    entries =
      for {agent_id, partition, capability, pid} <- [
            {"agent-5", "site-a", "mapper", live},
            {"agent-4", "site-a", "mapper", live},
            {"agent-3", "site-a", "mapper", dead},
            {"agent-2", "site-a", "sweep", live},
            {"agent-1", "site-b", "mapper", live}
          ] do
        metadata = control_metadata(agent_id, partition, :gateway@example, [capability])
        {{:agent_control, partition, agent_id, :gateway@example}, pid, metadata}
      end

    opts = [registry_present?: true, local_registry_reader: fn :agent_control -> entries end]

    assert {:ok, "agent-4", ^live, _} =
             AgentCommandBus.pick_online_agent("site-a", "mapper", opts)

    assert {:error, :agent_offline} = AgentCommandBus.pick_online_agent("site-c", "mapper", opts)
  end

  test "a registry that does not answer is not an offline agent" do
    for {answer, unassigned, assigned} <- [
          {[], :agent_offline, {:agent_offline, "agent-1"}},
          {:unavailable, :registry_unavailable, :registry_unavailable}
        ] do
      opts = [registry_present?: false, registry_rpc: fn _function, _args -> answer end]

      assert {:error, ^unassigned} = AgentCommandBus.pick_online_agent("site-a", "mapper", opts)

      assert {:error, ^assigned} =
               AgentCommandBus.lookup_online_agent("site-a", "agent-1", "mapper", opts)

      assert AgentCommandBus.list_online_agents_for_assignment("site-a", "mapper", opts) == []
    end

    no_hosts = [registry_present?: false]

    assert {:error, :registry_unavailable} =
             AgentCommandBus.pick_online_agent("site-a", "mapper", no_hosts)

    assert {:error, :registry_unavailable} =
             AgentCommandBus.lookup_online_agent("site-a", "agent-1", "mapper", no_hosts)
  end

  test "a named agent is found only in its partition and with the capability" do
    agent_id = "assigned-mapper-#{System.unique_integer([:positive])}"
    pid = start_session(agent_id, "site-a", :gateway@example, :assigned, ["mapper"])
    assert eventually(fn -> canonical_session_visible?(agent_id, "site-a") end)

    assert {:ok, ^agent_id, ^pid, %{partition_id: "site-a"}} =
             AgentCommandBus.lookup_online_agent("site-a", agent_id, "mapper")

    assert {:error, {:agent_capability_missing, ^agent_id, "sweep"}} =
             AgentCommandBus.lookup_online_agent("site-a", agent_id, "sweep")

    assert {:error, {:agent_offline, ^agent_id}} =
             AgentCommandBus.lookup_online_agent("site-b", agent_id, "mapper")
  end

  test "registry node discovery includes every core and gateway but excludes web nodes" do
    nodes = [
      :serviceradar_web_ng@web,
      :serviceradar_core@core_b,
      :serviceradar_agent_gateway@gateway_a,
      :serviceradar_core@core_a,
      :unrelated@other
    ]

    assert ProcessRegistry.registry_nodes(nodes) == [
             :serviceradar_agent_gateway@gateway_a,
             :serviceradar_core@core_a,
             :serviceradar_core@core_b
           ]
  end

  describe "cancel_sweep_execution/2" do
    test "sends sweep.cancel_group to exactly the execution's agent session" do
      agent_id = "cancel-target-#{System.unique_integer([:positive])}"
      bystander = "cancel-bystander-#{System.unique_integer([:positive])}"
      capabilities = ["sweep", "sweep_cancel"]

      start_session(agent_id, "scanners-a", :gateway@scanners_a, :cancel_target, capabilities)
      start_session(bystander, "scanners-a", :gateway@scanners_a, :cancel_bystander, capabilities)

      assert eventually(fn -> canonical_session_visible?(agent_id, "scanners-a") end)
      assert eventually(fn -> canonical_session_visible?(bystander, "scanners-a") end)

      execution = sweep_execution(agent_id)
      payload = %{sweep_group_id: execution.sweep_group_id, execution_id: execution.id}
      command_id = "command-#{agent_id}"

      assert {:ok, ^command_id} =
               AgentCommandBus.cancel_sweep_execution(execution,
                 dispatch_fun: recording_dispatch(self())
               )

      assert_receive {:dispatch, ^agent_id, "sweep.cancel_group", ^payload, opts}
      assert opts[:required_partition] == "scanners-a"
      assert opts[:required_gateway_node] == :gateway@scanners_a
      assert opts[:required_capability] == "sweep_cancel"
      assert opts[:context][:sweep_execution_id] == execution.id

      # Run-now status tracking keys member events on `sweep_group_id`, which the
      # command context is merged into; a stop request must not count as one.
      refute Map.has_key?(opts[:context], :sweep_group_id)

      refute_received {:dispatch, ^bystander, _, _, _}
    end

    test "does not send the stop to an agent that lacks the sweep_cancel capability" do
      agent_id = "cancel-older-#{System.unique_integer([:positive])}"

      start_session(agent_id, "scanners-b", :gateway@scanners_b, :cancel_older, ["sweep"])
      assert eventually(fn -> canonical_session_visible?(agent_id, "scanners-b") end)

      assert {:error, {:agent_capability_missing, ^agent_id, "sweep_cancel"}} =
               AgentCommandBus.cancel_sweep_execution(sweep_execution(agent_id),
                 dispatch_fun: recording_dispatch(self())
               )

      refute_received {:dispatch, _, _, _, _}
    end

    test "reports an agent with no control session as offline without dispatching" do
      agent_id = "cancel-offline-#{System.unique_integer([:positive])}"

      assert {:error, {:agent_offline, ^agent_id}} =
               AgentCommandBus.cancel_sweep_execution(sweep_execution(agent_id),
                 dispatch_fun: recording_dispatch(self())
               )

      refute_received {:dispatch, _, _, _, _}
    end

    test "refuses an execution that has no recorded agent" do
      assert {:error, :invalid_agent_id} =
               AgentCommandBus.cancel_sweep_execution(sweep_execution(nil),
                 dispatch_fun: recording_dispatch(self())
               )

      refute_received {:dispatch, _, _, _, _}
    end
  end

  describe "dispatch_netperf_run/3 authority_epoch validation" do
    test "rejects <= 0, non-integer, out-of-range, and malformed authority_epoch overrides" do
      actor = ServiceRadar.Actors.SystemActor.system(:netperf_epoch_unit_test)

      for bad_epoch <- [
            0,
            -1,
            "0",
            "-2",
            "abc",
            "3foo",
            1.5,
            true,
            %{},
            0xFFFF_FFFF_FFFF_FFFF + 1
          ] do
        assert {:error, :invalid_authority_epoch} =
                 AgentCommandBus.dispatch_netperf_run(
                   "agent-spoke-1",
                   %{
                     responder_agent_id: "agent-hub-1",
                     target_address: "198.51.100.1",
                     authority_epoch: bad_epoch
                   },
                   actor: actor
                 )
      end
    end
  end

  defp sweep_execution(agent_id) do
    %{id: Ecto.UUID.generate(), sweep_group_id: Ecto.UUID.generate(), agent_id: agent_id}
  end

  defp start_session(agent_id, partition_id, gateway_node, marker, capabilities \\ ["test"]) do
    start_supervised!(
      {Session,
       name:
         ProcessRegistry.via(
           {:agent_control, partition_id, agent_id, gateway_node},
           control_metadata(agent_id, partition_id, gateway_node, capabilities)
         )},
      id: {:control_session, marker, agent_id}
    )
  end

  defp start_legacy_session(agent_id, partition_id, gateway_node, marker, capabilities) do
    start_supervised!(
      {Session,
       name:
         ProcessRegistry.via(
           {:agent_control, agent_id, gateway_node},
           control_metadata(agent_id, partition_id, gateway_node, capabilities)
         )},
      id: {:legacy_control_session, marker, agent_id}
    )
  end

  defp sweep_group(agent_ids, opts) do
    %{
      id: "group-1",
      partition: Keyword.fetch!(opts, :partition),
      agent_ids: agent_ids,
      agent_id: Keyword.get(opts, :agent_id)
    }
  end

  defp run_sweep_group(group, opts) do
    opts =
      Keyword.put_new(
        opts,
        :sweep_dispatch_generation_allocator,
        fn -> {:ok, "1000"} end
      )

    AgentCommandBus.run_sweep_group(group, opts)
  end

  defp recording_dispatch(test_pid) do
    fn agent_id, command_type, payload, opts ->
      send(test_pid, {:dispatch, agent_id, command_type, payload, opts})
      {:ok, "command-#{agent_id}"}
    end
  end

  defp receive_started_fanout(count) do
    for _index <- 1..count do
      assert_receive {:fanout_started, agent_id, pid}, 1_000
      {agent_id, pid}
    end
  end

  defp canonical_session_visible?(agent_id, partition_id) do
    AgentCommandBus.lookup_control_session_entries(partition_id, agent_id) != []
  end

  defp control_metadata(agent_id, partition_id, gateway_node, capabilities \\ ["test"]) do
    %{
      agent_id: agent_id,
      partition_id: partition_id,
      gateway_node: gateway_node,
      capabilities: capabilities
    }
  end

  defp eventually(fun, attempts \\ 40)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
