defmodule ServiceRadar.CompositeChecks.Validation.OrchestratorTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.CompositeChecks.CompositeCheck
  alias ServiceRadar.CompositeChecks.CompositeCheckInput
  alias ServiceRadar.CompositeChecks.CompositeCheckRule
  alias ServiceRadar.CompositeChecks.DeviceCompositeCheckResult
  alias ServiceRadar.CompositeChecks.RuleGenerator
  alias ServiceRadar.CompositeChecks.Validation.Orchestrator
  alias ServiceRadar.CompositeChecks.ValidationRun
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Repo
  alias ServiceRadar.Scans.ScanPolicySettings
  alias ServiceRadar.Scans.ScanResult
  alias ServiceRadar.Scans.ScanRun
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepProfile
  alias ServiceRadar.TestSupport

  require Ash.Query

  # A connected agent that accepts every command it is sent.
  defmodule ConnectedAgent do
    @moduledoc false
    use GenServer

    def start_link(agent_id), do: GenServer.start_link(__MODULE__, agent_id)

    @impl true
    def init(agent_id) do
      TestSupport.register_agent_control_session!(agent_id, "default",
        capabilities: ["scan.run_adhoc"]
      )

      {:ok, agent_id}
    end

    @impl true
    def handle_call({:send_command, command, _context}, _from, agent_id) do
      {:reply, {:ok, command.command_id}, agent_id}
    end
  end

  defp actor, do: SystemActor.system(:validation_orchestrator_test)

  defp unique_ip do
    n = System.unique_integer([:positive])
    "10.#{rem(n, 250) + 1}.#{rem(div(n, 250), 250) + 1}.#{rem(div(n, 62_500), 253) + 1}"
  end

  defp create_device!(ip) do
    Device
    |> Ash.Changeset.for_create(
      :create,
      %{
        uid: "sr:" <> Ecto.UUID.generate(),
        hostname: "orch-#{System.unique_integer([:positive])}",
        ip: ip
      },
      actor: actor()
    )
    |> Ash.create!()
  end

  # An address that resolves to the device and is not its inventory address.
  defp register_secondary_ip!(device, ip) do
    DeviceIdentifier
    |> Ash.Changeset.for_create(:register, %{
      device_id: device.uid,
      identifier_type: :ip,
      identifier_value: ip,
      partition: "default",
      source: "test"
    })
    |> Ash.create!(actor: actor())
  end

  defp enabled_check!(agent_a, agent_b, opts \\ []) do
    {:ok, check} =
      CompositeCheck
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Isolation #{System.unique_integer([:positive])}",
          scope_query: "in:devices"
        },
        actor: actor()
      )
      |> Ash.create()

    {:ok, alma} =
      CompositeCheckInput
      |> Ash.Changeset.for_create(
        :create,
        %{
          check_id: check.id,
          key: "alma",
          label: "alma",
          position: 0,
          kind: :vantage_point,
          expected: "available",
          config: %{"agent_id" => agent_a, "max_age_seconds" => 5400}
        },
        actor: actor()
      )
      |> Ash.create()

    {:ok, k8s} =
      CompositeCheckInput
      |> Ash.Changeset.for_create(
        :create,
        %{
          check_id: check.id,
          key: "k8s",
          label: "k8s",
          position: 1,
          kind: :vantage_point,
          expected: "blocked",
          config: %{"agent_id" => agent_b, "max_age_seconds" => 5400}
        },
        actor: actor()
      )
      |> Ash.create()

    inputs =
      if Keyword.get(opts, :with_fact, false) do
        {:ok, fact} =
          CompositeCheckInput
          |> Ash.Changeset.for_create(
            :create,
            %{
              check_id: check.id,
              key: "acl_enforced",
              label: "acl_enforced",
              position: 2,
              kind: :device_metadata,
              config: %{"path" => "acl_enforced", "value_type" => "boolean"}
            },
            actor: actor()
          )
          |> Ash.create()

        [alma, k8s, fact]
      else
        [alma, k8s]
      end

    for attrs <- RuleGenerator.generate(inputs) do
      CompositeCheckRule
      |> Ash.Changeset.for_create(:create, Map.put(attrs, :check_id, check.id), actor: actor())
      |> Ash.create!()
    end

    {:ok, enabled} =
      check
      |> Ash.Changeset.for_update(:enable, %{acknowledge_coverage_gap: true}, actor: actor())
      |> Ash.update()

    enabled
  end

  # SweepGroup validates agent_ids against registered agents, so a group's
  # scanners have to exist before the group does.
  defp register_agent!(uid) do
    case Agent.get_by_uid(uid, actor: actor()) do
      {:ok, _agent} ->
        :ok

      {:error, _reason} ->
        Agent
        |> Ash.Changeset.for_create(:register, %{uid: uid}, actor: actor())
        |> Ash.create!()

        :ok
    end
  end

  @every_device %{target_query: "in:devices"}

  defp covering_groups!(
         agent_a,
         agent_b,
         agent_b_targets \\ @every_device,
         agent_a_targets \\ @every_device
       ) do
    profile =
      SweepProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "farm-scan-#{System.unique_integer([:positive])}",
          ports: [22, 80, 443, 8080],
          sweep_modes: ["icmp", "tcp", "arp"]
        },
        actor: actor()
      )
      |> Ash.create!()

    for {agent_id, targets} <- [{agent_a, agent_a_targets}, {agent_b, agent_b_targets}] do
      register_agent!(agent_id)

      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(targets, %{
          name: "g-#{agent_id}-#{System.unique_integer([:positive])}",
          partition: "default",
          interval: "1h",
          agent_id: agent_id,
          profile_id: profile.id
        }),
        actor: actor()
      )
      |> Ash.create!()
    end

    profile
  end

  test "start resolves IP to uid without dispatching probes" do
    ip = unique_ip()
    device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_b = "k8s-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    assert {:ok, run} =
             Orchestrator.start(%{"check" => check.slug, "ip" => ip, "partition" => "default"},
               actor: actor(),
               enqueue?: false
             )

    assert run.status == :pending
    assert [%{device_uid: uid, ip: ^ip}] = run.devices
    assert uid == device.uid
  end

  test "start rejects an unknown check" do
    ip = unique_ip()
    _ = create_device!(ip)

    assert {:error, :check_not_found} =
             Orchestrator.start(%{"check" => "no-such-check", "ip" => ip},
               actor: actor(),
               enqueue?: false
             )
  end

  test "advance dispatches compiled profile settings and never calls run_now" do
    ip = unique_ip()
    _device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_b = "k8s-#{System.unique_integer([:positive])}"
    profile = covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip},
        actor: actor(),
        enqueue?: false
      )

    test = self()

    dispatcher = fn agent_id, targets, opts ->
      send(test, {:dispatch, agent_id, targets, opts})

      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent_id,
            modes: opts[:modes],
            ports: opts[:ports] || [],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      {:ok, _} =
        ScanRun.update_status(scan, %{status: :completed, finished_at: DateTime.utc_now()},
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)

    dispatches =
      for _ <- 1..2 do
        assert_receive {:dispatch, agent_id, targets, opts}, 1_000
        {agent_id, targets, opts}
      end

    agents = dispatches |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    assert agents == Enum.sort([agent_a, agent_b])

    Enum.each(dispatches, fn {_agent, targets, opts} ->
      assert targets == [ip]
      assert :icmp in opts[:modes]
      assert :tcp in opts[:modes]
      assert opts[:ports] == profile.ports
    end)

    refute_received {:dispatch, _, _, _}
  end

  test "a scan policy restricted to inventory still lets a run probe its devices" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    ip = unique_ip()
    _device = create_device!(ip)
    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip}, actor: actor(), enqueue?: false)

    # Neither agent is connected, so each command is recorded and not delivered.
    assert {:ok, :failed} = Orchestrator.advance(run.id, actor: actor())

    commands =
      AgentCommand
      |> Ash.Query.filter(agent_id in ^[agent_a, agent_b] and command_type == "scan.run_adhoc")
      |> Ash.read!(actor: actor())

    assert MapSet.new(commands, & &1.agent_id) == MapSet.new([agent_a, agent_b])
    assert Enum.all?(commands, &(&1.payload["targets"] == [ip]))
  end

  test "a probe that cannot be dispatched ends its scan run as failed" do
    _device = create_device!("192.0.2.71")
    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => "192.0.2.71"},
        actor: actor(),
        enqueue?: false
      )

    # Neither agent has a control session.
    assert {:ok, :failed} = Orchestrator.advance(run.id, actor: actor())

    for agent_id <- [agent_a, agent_b] do
      assert [%{status: :failed, error: error}] = ScanRun.by_agent!(agent_id, actor: actor())
      assert error == ~s({:agent_offline, "#{agent_id}"})
    end

    {:ok, %{devices: [device]} = failed} = ValidationRun.get_by_id(run.id, actor: actor())

    assert failed.error |> String.split("; ") |> Enum.sort() ==
             Enum.sort([~s({:agent_offline, "#{agent_a}"}), ~s({:agent_offline, "#{agent_b}"})])

    for agent_id <- [agent_a, agent_b] do
      assert device.coverage[agent_id]["state"] == "not_dispatched"
      assert device.coverage[agent_id]["reason"] == ~s({:agent_offline, "#{agent_id}"})
    end
  end

  test "a probe refused by an inventory-restricted scan policy leaves no scan run behind" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    device = create_device!(unique_ip())
    secondary_ip = unique_ip()
    register_secondary_ip!(device, secondary_ip)

    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => secondary_ip},
        actor: actor(),
        enqueue?: false
      )

    assert {:ok, :failed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, run} = ValidationRun.get_by_id(run.id, actor: actor())
    assert run.error == "targets_not_in_inventory; targets_not_in_inventory"
    refute run.error =~ secondary_ip
    assert [%{ip: ^secondary_ip, coverage: coverage}] = run.devices

    for agent_id <- [agent_a, agent_b] do
      assert coverage[agent_id]["reason"] == "targets_not_in_inventory"
    end

    assert ScanRun.by_agent!(agent_a, actor: actor()) == []
    assert ScanRun.by_agent!(agent_b, actor: actor()) == []

    assert AgentCommand
           |> Ash.Query.filter(agent_id in ^[agent_a, agent_b])
           |> Ash.read!(actor: actor()) == []
  end

  test "a finished run names the agent whose probe was refused and why" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    _shared = create_device!("192.0.2.72")
    "192.0.2.74" |> create_device!() |> register_secondary_ip!("198.51.100.74")

    refused_agent = "agent-witness-#{System.unique_integer([:positive])}"
    connected_agent = "agent-isolation-#{System.unique_integer([:positive])}"

    # The refused agent covers both devices, so its batch holds the address that is not in
    # inventory. The connected agent covers the first device only.
    covering_groups!(refused_agent, connected_agent, %{static_targets: ["192.0.2.72"]})
    check = enabled_check!(refused_agent, connected_agent)

    {:ok, run} =
      Orchestrator.start(
        %{
          "check" => check.slug,
          "devices" => [%{"ip" => "192.0.2.72"}, %{"ip" => "198.51.100.74"}]
        },
        actor: actor(),
        enqueue?: false
      )

    start_supervised!({ConnectedAgent, connected_agent})
    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor())

    assert ScanRun.by_agent!(refused_agent, actor: actor()) == []
    assert [scan] = ScanRun.by_agent!(connected_agent, actor: actor())

    {:ok, _} =
      ScanRun.update_status(
        scan,
        %{status: :completed, hosts_up: 1, finished_at: DateTime.utc_now()},
        actor: actor()
      )

    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, completed} = ValidationRun.get_by_id(run.id, actor: actor())
    devices = Map.new(completed.devices, &{&1.ip, &1})

    for ip <- ["192.0.2.72", "198.51.100.74"] do
      device = devices[ip]
      assert device.verdict == "not_probed"
      assert device.coverage[refused_agent]["state"] == "not_dispatched"
      assert device.coverage[refused_agent]["reason"] == "targets_not_in_inventory"
      assert device.inputs["alma"]["covered"] == true
      assert device.inputs["alma"]["probed"] == false
      assert device.inputs["alma"]["reason"] == "targets_not_in_inventory"
    end

    shared = devices["192.0.2.72"]
    assert shared.coverage[connected_agent]["state"] == "observed"
    assert shared.inputs["k8s"]["probed"] == true
    assert shared.inputs["k8s"]["reason"] == nil
  end

  # Rolled back with the test's sandbox transaction.
  defp refuse_run_status!(run_id, status) do
    name = "test_refuse_#{status}_#{System.unique_integer([:positive])}"

    Repo.query!("""
    ALTER TABLE platform.validation_runs ADD CONSTRAINT #{name}
    CHECK (id <> '#{run_id}'::uuid OR status <> '#{status}')
    """)

    name
  end

  defp allow_run_status!(name) do
    Repo.query!("ALTER TABLE platform.validation_runs DROP CONSTRAINT #{name}")
  end

  test "a refused run whose transition fails records nothing and fails on the next step" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    device = create_device!("192.0.2.93")
    register_secondary_ip!(device, "198.51.100.93")

    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => "198.51.100.93"},
        actor: actor(),
        enqueue?: false
      )

    constraint = refuse_run_status!(run.id, "failed")
    assert {:error, _} = Orchestrator.advance(run.id, actor: actor())

    {:ok, unchanged} = ValidationRun.get_by_id(run.id, actor: actor())
    assert unchanged.status == :pending
    assert unchanged.error == nil
    assert [%{coverage: coverage}] = unchanged.devices

    for agent_id <- [agent_a, agent_b] do
      assert coverage[agent_id]["state"] == "pending"
      refute Map.has_key?(coverage[agent_id], "reason")
    end

    allow_run_status!(constraint)
    assert {:ok, :failed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, failed} = ValidationRun.get_by_id(run.id, actor: actor())
    assert failed.status == :failed
    assert failed.error == "targets_not_in_inventory; targets_not_in_inventory"
    assert [%{coverage: coverage}] = failed.devices

    for agent_id <- [agent_a, agent_b] do
      assert coverage[agent_id]["state"] == "not_dispatched"
      assert coverage[agent_id]["reason"] == "targets_not_in_inventory"
    end
  end

  test "a mixed run whose transition fails records nothing and probes on the next step" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    _shared = create_device!("192.0.2.94")
    "192.0.2.95" |> create_device!() |> register_secondary_ip!("198.51.100.95")

    refused_agent = "agent-witness-#{System.unique_integer([:positive])}"
    connected_agent = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(refused_agent, connected_agent, %{static_targets: ["192.0.2.94"]})
    check = enabled_check!(refused_agent, connected_agent)

    {:ok, run} =
      Orchestrator.start(
        %{
          "check" => check.slug,
          "devices" => [%{"ip" => "192.0.2.94"}, %{"ip" => "198.51.100.95"}]
        },
        actor: actor(),
        enqueue?: false
      )

    start_supervised!({ConnectedAgent, connected_agent})

    constraint = refuse_run_status!(run.id, "probing")
    assert {:error, _} = Orchestrator.advance(run.id, actor: actor())

    {:ok, unchanged} = ValidationRun.get_by_id(run.id, actor: actor())
    assert unchanged.status == :pending
    assert unchanged.scan_run_ids in [nil, []]

    for device <- unchanged.devices, {_agent, meta} <- device.coverage do
      assert meta["state"] in ["pending", "uncovered"]
      refute Map.has_key?(meta, "scan_id")
      refute Map.has_key?(meta, "reason")
    end

    assert [%{status: :running} = first_scan] =
             ScanRun.by_agent!(connected_agent, actor: actor())

    allow_run_status!(constraint)
    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor())

    {:ok, probing} = ValidationRun.get_by_id(run.id, actor: actor())
    devices = Map.new(probing.devices, &{&1.ip, &1})
    shared = devices["192.0.2.94"]
    scan_id = shared.coverage[connected_agent]["scan_id"]

    assert probing.status == :probing
    assert probing.scan_run_ids == [scan_id]
    assert scan_id != first_scan.id
    assert {:ok, %{agent_id: ^connected_agent}} = ScanRun.get(scan_id, actor: actor())

    assert {:ok, %{status: :running, scan_command_id: command_id}} =
             ScanRun.get(first_scan.id, actor: actor())

    assert command_id == first_scan.scan_command_id

    for ip <- ["192.0.2.94", "198.51.100.95"] do
      assert devices[ip].coverage[refused_agent]["state"] == "not_dispatched"
      assert devices[ip].coverage[refused_agent]["reason"] == "targets_not_in_inventory"
    end
  end

  test "an unprobed address is not_probed even when another address of its device passed" do
    primary = create_device!("192.0.2.91")
    register_secondary_ip!(primary, "198.51.100.91")
    register_secondary_ip!(primary, "198.51.100.92")

    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"

    covering_groups!(
      agent_a,
      agent_b,
      %{static_targets: ["192.0.2.91"]},
      %{static_targets: ["192.0.2.91"]}
    )

    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(
        %{
          "check" => check.slug,
          "devices" => [
            %{"ip" => "198.51.100.91"},
            %{"ip" => "192.0.2.91"},
            %{"ip" => "198.51.100.92"}
          ]
        },
        actor: actor(),
        enqueue?: false
      )

    dispatcher = fn agent_id, targets, opts ->
      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent_id,
            modes: opts[:modes],
            ports: opts[:ports] || [],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      hosts_up = if agent_id == agent_a, do: 1, else: 0

      {:ok, _} =
        ScanRun.update_status(
          scan,
          %{status: :completed, hosts_up: hosts_up, finished_at: DateTime.utc_now()},
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)
    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, completed} = ValidationRun.get_by_id(run.id, actor: actor())
    devices = Map.new(completed.devices, &{&1.ip, &1})

    passed = devices["192.0.2.91"]
    assert passed.verdict == "isolated_verified"
    assert passed.verdict_status == :healthy
    assert passed.inputs["alma"]["probed"] == true
    assert passed.inputs["alma"]["value"] == "available"
    assert passed.inputs["k8s"]["probed"] == true
    assert passed.inputs["k8s"]["value"] == "blocked"

    for ip <- ["198.51.100.91", "198.51.100.92"] do
      unprobed = devices[ip]
      assert unprobed.verdict == "not_probed"
      assert unprobed.verdict_status == :unknown

      for key <- ["alma", "k8s"] do
        assert unprobed.inputs[key]["covered"] == false
        assert unprobed.inputs[key]["probed"] == false
        assert unprobed.inputs[key]["reason"] == "uncovered"
      end
    end
  end

  test "each submitted address of one device keeps its own probe inputs" do
    ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor())

    "192.0.2.81" |> create_device!() |> register_secondary_ip!("198.51.100.81")

    refused_agent = "agent-witness-#{System.unique_integer([:positive])}"
    connected_agent = "agent-isolation-#{System.unique_integer([:positive])}"

    # The refused agent covers only the secondary address, which is not in inventory; the
    # connected agent covers only the primary address.
    covering_groups!(
      refused_agent,
      connected_agent,
      %{static_targets: ["192.0.2.81"]},
      %{static_targets: ["198.51.100.81"]}
    )

    check = enabled_check!(refused_agent, connected_agent)

    {:ok, run} =
      Orchestrator.start(
        %{
          "check" => check.slug,
          "devices" => [%{"ip" => "192.0.2.81"}, %{"ip" => "198.51.100.81"}]
        },
        actor: actor(),
        enqueue?: false
      )

    start_supervised!({ConnectedAgent, connected_agent})
    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor())

    assert ScanRun.by_agent!(refused_agent, actor: actor()) == []
    assert [scan] = ScanRun.by_agent!(connected_agent, actor: actor())
    assert scan.targets == ["192.0.2.81"]

    {:ok, _} =
      ScanRun.update_status(
        scan,
        %{status: :completed, hosts_up: 1, finished_at: DateTime.utc_now()},
        actor: actor()
      )

    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, completed} = ValidationRun.get_by_id(run.id, actor: actor())
    devices = Map.new(completed.devices, &{&1.ip, &1})

    primary = devices["192.0.2.81"]
    assert primary.inputs["alma"]["covered"] == false
    assert primary.inputs["alma"]["probed"] == false
    assert primary.inputs["alma"]["reason"] == "uncovered"
    assert primary.inputs["k8s"]["covered"] == true
    assert primary.inputs["k8s"]["probed"] == true
    assert primary.inputs["k8s"]["value"] == "available"
    assert primary.inputs["k8s"]["reason"] == nil

    secondary = devices["198.51.100.81"]
    assert secondary.inputs["alma"]["covered"] == true
    assert secondary.inputs["alma"]["probed"] == false
    assert secondary.inputs["alma"]["reason"] == "targets_not_in_inventory"
    assert secondary.inputs["k8s"]["covered"] == false
    assert secondary.inputs["k8s"]["probed"] == false
    assert secondary.inputs["k8s"]["reason"] == "uncovered"
  end

  test "uncovered vantages cannot pass using fresh background availability" do
    ip = unique_ip()
    device = create_device!(ip)
    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    check = enabled_check!(agent_a, agent_b)

    for {agent, available?} <- [{agent_a, true}, {agent_b, false}] do
      DeviceAgentAvailability
      |> Ash.Changeset.for_create(
        :create,
        %{
          device_uid: device.uid,
          agent_id: agent,
          is_available: available?,
          checked_at: DateTime.utc_now()
        },
        actor: actor()
      )
      |> Ash.create!()
    end

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip}, actor: actor(), enqueue?: false)

    caller = self()

    dispatcher = fn _, _, _ ->
      send(caller, :unexpected_probe)
      {:error, :unexpected_probe}
    end

    assert {:ok, :completed} =
             Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)

    refute_received :unexpected_probe
    {:ok, completed} = ValidationRun.get_by_id(run.id, actor: actor())
    assert [%{verdict: "not_probed", verdict_status: :unknown} = result] = completed.devices
    assert result.inputs["alma"]["covered"] == false
    assert result.inputs["alma"]["probed"] == false
    assert result.inputs["alma"]["reason"] == "uncovered"
    assert result.inputs["k8s"]["observed_at"] == nil

    assert {:error, _} =
             DeviceCompositeCheckResult.get_by_device_check(device.uid, check.id, actor: actor())
  end

  test "a vantage with no covering group is not probed" do
    ip = unique_ip()
    _device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_narrow = "narrow-#{System.unique_integer([:positive])}"

    profile =
      SweepProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "farm-scan-#{System.unique_integer([:positive])}",
          ports: [22, 80, 443, 8080],
          sweep_modes: ["icmp", "tcp"]
        },
        actor: actor()
      )
      |> Ash.create!()

    register_agent!(agent_a)
    register_agent!(agent_narrow)

    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "g-#{agent_a}",
        partition: "default",
        interval: "1h",
        agent_id: agent_a,
        static_targets: ["10.0.0.0/8"],
        profile_id: profile.id
      },
      actor: actor()
    )
    |> Ash.create!()

    SweepGroup
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "g-#{agent_narrow}",
        partition: "default",
        interval: "1h",
        agent_id: agent_narrow,
        target_query: "in:devices ip:172.16.0.0/12",
        profile_id: profile.id
      },
      actor: actor()
    )
    |> Ash.create!()

    check = enabled_check!(agent_a, agent_narrow)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip},
        actor: actor(),
        enqueue?: false
      )

    test = self()

    dispatcher = fn agent_id, targets, opts ->
      send(test, {:dispatch, agent_id, targets, opts})

      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent_id,
            modes: opts[:modes],
            ports: opts[:ports] || [],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)
    assert_receive {:dispatch, ^agent_a, [^ip], _opts}, 1_000
    refute_received {:dispatch, ^agent_narrow, _, _}

    {:ok, run} = ValidationRun.get_by_id(run.id, actor: actor())
    [device] = run.devices
    assert device.coverage[agent_narrow]["state"] == "uncovered"

    DeviceAgentAvailability
    |> Ash.Changeset.for_create(
      :create,
      %{
        device_uid: device.device_uid,
        agent_id: agent_narrow,
        is_available: false,
        checked_at: DateTime.utc_now()
      },
      actor: actor()
    )
    |> Ash.create!()

    {:ok, scan} = ScanRun.get(device.coverage[agent_a]["scan_id"], actor: actor())

    {:ok, _} =
      ScanRun.update_status(
        scan,
        %{status: :completed, hosts_up: 1, finished_at: DateTime.utc_now()},
        actor: actor()
      )

    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())
    {:ok, run} = ValidationRun.get_by_id(run.id, actor: actor())
    assert [%{verdict: "not_probed", verdict_status: :unknown} = result] = run.devices
    assert result.inputs["alma"]["covered"] == true
    assert result.inputs["alma"]["probed"] == true
    assert result.inputs["k8s"]["covered"] == false
    assert result.inputs["k8s"]["probed"] == false
  end

  test "deadline does not invent a passing official result" do
    ip = unique_ip()
    device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_b = "k8s-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    past =
      DateTime.utc_now()
      |> DateTime.shift(second: -1)
      |> DateTime.truncate(:microsecond)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip},
        actor: actor(),
        enqueue?: false,
        deadline_at: past
      )

    assert {:ok, :timed_out} = Orchestrator.advance(run.id, actor: actor())

    {:ok, timed} = ValidationRun.get_by_id(run.id, actor: actor())
    assert timed.status == :timed_out
    assert [%{verdict: "inconclusive", error: "timed_out"}] = timed.devices

    assert {:error, _} =
             DeviceCompositeCheckResult.get_by_device_check(device.uid, check.id, actor: actor())
  end

  test "create facts commit before probes and evaluation reads the new fact" do
    ip = unique_ip()
    device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_b = "k8s-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b, with_fact: true)

    device
    |> Ash.Changeset.for_update(:write_facts, %{facts: %{"acl_enforced" => false}},
      actor: actor()
    )
    |> Ash.update!()

    {:ok, run} =
      Orchestrator.start(
        %{"check" => check.slug, "ip" => ip, "facts" => %{"acl_enforced" => true}},
        actor: actor(),
        enqueue?: false
      )

    dispatcher = fn agent_id, targets, opts ->
      {:ok, written} = Device.get_by_uid(device.uid, false, actor: actor())
      assert written.metadata["acl_enforced"] == true
      assert written.metadata["__fact_provenance"]["acl_enforced"]["updated_at"]

      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent_id,
            modes: opts[:modes],
            ports: opts[:ports] || [],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      available? = agent_id == agent_a

      {:ok, _} =
        ScanResult.create(
          %{
            id: Ecto.UUID.generate(),
            time: DateTime.utc_now(),
            scan_run_id: scan.id,
            agent_id: agent_id,
            target_ip: ip,
            mode: "icmp",
            available: available?
          },
          actor: actor()
        )

      {:ok, _} =
        ScanRun.update_status(scan, %{status: :completed, finished_at: DateTime.utc_now()},
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)
    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, alma} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_a, actor: actor())

    {:ok, k8s} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_b, actor: actor())

    assert alma.is_available
    refute k8s.is_available

    {:ok, result} =
      DeviceCompositeCheckResult.get_by_device_check(device.uid, check.id, actor: actor())

    assert result.verdict == "isolated_verified"
    assert result.inputs["acl_enforced"]["value"] == "true"
    assert result.inputs["alma"]["probed"] == true
    assert result.inputs["k8s"]["probed"] == true
  end

  test "completed scans without result rows fall back to hosts_up" do
    ip = unique_ip()
    device = create_device!(ip)
    agent_a = "agent-alma-#{System.unique_integer([:positive])}"
    agent_b = "k8s-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip},
        actor: actor(),
        enqueue?: false
      )

    dispatcher = fn agent_id, targets, opts ->
      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent_id,
            modes: opts[:modes],
            ports: opts[:ports] || [],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      hosts_up = if agent_id == agent_a, do: 1, else: 0

      {:ok, _} =
        ScanRun.update_status(
          scan,
          %{status: :completed, finished_at: DateTime.utc_now(), hosts_up: hosts_up},
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)
    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())

    {:ok, alma} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_a, actor: actor())

    {:ok, k8s} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_b, actor: actor())

    assert alma.is_available
    refute k8s.is_available
  end

  test "failed scans cannot supply a blocked isolation witness" do
    ip = unique_ip()
    create_device!(ip)
    agent_a = "agent-witness-#{System.unique_integer([:positive])}"
    agent_b = "agent-isolation-#{System.unique_integer([:positive])}"
    covering_groups!(agent_a, agent_b)
    check = enabled_check!(agent_a, agent_b)

    {:ok, run} =
      Orchestrator.start(%{"check" => check.slug, "ip" => ip}, actor: actor(), enqueue?: false)

    dispatcher = fn agent, targets, opts ->
      {:ok, scan} =
        ScanRun.create(
          %{
            agent_id: agent,
            modes: opts[:modes],
            ports: opts[:ports],
            targets: targets,
            target_count: length(targets)
          },
          actor: actor()
        )

      status = if agent == agent_a, do: :completed, else: :failed

      {:ok, _} =
        ScanRun.update_status(
          scan,
          %{
            status: status,
            hosts_up: if(agent == agent_a, do: 1, else: 0),
            finished_at: DateTime.utc_now()
          },
          actor: actor()
        )

      {:ok, scan.id}
    end

    assert {:ok, :continue} = Orchestrator.advance(run.id, actor: actor(), dispatcher: dispatcher)
    assert {:ok, :completed} = Orchestrator.advance(run.id, actor: actor())
    {:ok, completed} = ValidationRun.get_by_id(run.id, actor: actor())
    assert [%{verdict: "not_probed", verdict_status: :unknown} = result] = completed.devices
    assert result.inputs["alma"]["probed"] == true
    assert result.inputs["k8s"]["covered"] == true
    assert result.inputs["k8s"]["probed"] == false
    assert result.inputs["k8s"]["reason"] == "scan_failed"
  end

  test "inline facts notify after commit and rolled-back facts notify nothing" do
    ip = unique_ip()
    device = create_device!(ip)
    ip2 = unique_ip()
    second = create_device!(ip2)

    check =
      enabled_check!(
        "agent-witness-#{System.unique_integer([:positive])}",
        "agent-isolation-#{System.unique_integer([:positive])}"
      )

    :ok = DevicePubSub.subscribe()

    # Positive control: the canonical bus delivers a direct fact write.
    device
    |> Ash.Changeset.for_update(:write_facts, %{facts: %{"acl_enforced" => false}},
      actor: actor()
    )
    |> Ash.update!()

    assert_receive {:device_updated, control_uid, control_record}, 1_000
    assert control_uid == device.uid
    assert control_record.metadata["acl_enforced"] == false

    # Facts committed by Orchestrator.start notify on the same bus.
    assert {:ok, _run} =
             Orchestrator.start(
               %{"check" => check.slug, "ip" => ip, "facts" => %{"acl_enforced" => true}},
               actor: actor(),
               enqueue?: false
             )

    assert_receive {:device_updated, committed_uid, committed_record}, 1_000
    assert committed_uid == device.uid
    assert committed_record.metadata["acl_enforced"] == true

    # An invalid batch rolls back, so neither target notifies.
    assert {:error, _} =
             Orchestrator.start(
               %{
                 "check" => check.slug,
                 "devices" => [
                   %{"ip" => ip, "facts" => %{"acl_enforced" => false}},
                   %{"ip" => ip2, "facts" => %{"acl_enforced" => %{"invalid" => true}}}
                 ]
               },
               actor: actor(),
               enqueue?: false
             )

    refute_receive {:device_updated, _, _}, 200

    {:ok, rolled_back} = Device.get_by_uid(device.uid, false, actor: actor())
    assert rolled_back.metadata["acl_enforced"] == true
    {:ok, untouched} = Device.get_by_uid(second.uid, false, actor: actor())
    refute Map.has_key?(untouched.metadata || %{}, "acl_enforced")
  end

  test "an invalid target fact rolls back every fact write and creates no run" do
    ip = unique_ip()
    device = create_device!(ip)
    ip2 = unique_ip()
    second = create_device!(ip2)

    check =
      enabled_check!(
        "agent-witness-#{System.unique_integer([:positive])}",
        "agent-isolation-#{System.unique_integer([:positive])}"
      )

    {:ok, before} = ValidationRun.list_recent(actor: actor())

    assert {:error, _} =
             Orchestrator.start(
               %{
                 "check" => check.slug,
                 "devices" => [
                   %{"ip" => ip, "facts" => %{"acl_enforced" => true}},
                   %{"ip" => ip2, "facts" => %{"acl_enforced" => %{"invalid" => true}}}
                 ]
               },
               actor: actor(),
               enqueue?: false
             )

    {:ok, unchanged} = Device.get_by_uid(device.uid, false, actor: actor())
    {:ok, unchanged_second} = Device.get_by_uid(second.uid, false, actor: actor())
    refute Map.has_key?(unchanged.metadata || %{}, "acl_enforced")
    refute Map.has_key?(unchanged_second.metadata || %{}, "acl_enforced")
    {:ok, after_runs} = ValidationRun.list_recent(actor: actor())
    assert Enum.map(after_runs, & &1.id) == Enum.map(before, & &1.id)
  end
end
